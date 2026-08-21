/* agentty-grid.c — a terminal core for agentty-mode, built like ansi-term
 * but speaking agentty's BINARY GRID frames instead of ANSI.
 *
 * The model is a plain terminal:
 *
 *   scrollback ring (SCROLLBACK_MAX rows, oldest evicted)
 *   ┌──────────────────────────────┐
 *   │ row  0 .. scroll_len-1       │  immutable history
 *   ├──────────────────────────────┤
 *   │ screen: rows × cols          │  live, redrawn by frames
 *   └──────────────────────────────┘
 *
 * The host does exactly what ansi-term does: scrollback is append-only text,
 * and the screen (the last `rows` lines) is re-rendered whole on each repaint.
 * The screen is small, so rewriting it is cheap; there is no per-row diffing,
 * no marker juggling, no scroll bookkeeping.  When frame content overflows the
 * screen, the excess top rows are pushed into scrollback once and stay there.
 *
 * COLUMN MODEL (matches maya's build_row_runs):
 *   run.col = column of the first cell; run.len = codepoint count.  agentty's
 *   UI is single-width, so column index and character index coincide.
 */

#define _DEFAULT_SOURCE
#include <emacs-module.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

int plugin_is_GPL_compatible;

#define SCROLLBACK_MAX 10000
#define MAX_STYLES     4096

/* ----------------------------------------------------------------- model -- */

typedef struct { uint32_t ch; uint16_t style; } Cell;

typedef struct { uint8_t kind; uint8_t a, b, c; } GColor;

typedef struct { GColor fg, bg; uint16_t attrs; uint8_t valid; } Style;

/* One in-place cell overwrite the host must mirror into the buffer.  y is the
 * SCREEN row (0..rows-1); it is a screen coordinate, not a scrollback index. */
typedef struct { int y, x, len, style; } Dmg;

typedef struct {
    int   cols, rows;          /* screen geometry */
    Cell *screen;              /* rows*cols */

    Cell *ring;                /* SCROLLBACK_MAX * cols, circular */
    int   ring_start;          /* index of the oldest row */
    int   scroll_len;          /* rows currently held (<= SCROLLBACK_MAX) */
    int   evicted;             /* rows dropped off the front (ring full) */

    Style styles[MAX_STYLES];

    unsigned char *acc;        /* undecoded byte accumulator */
    size_t acc_len, acc_cap;

    /* damage accumulated since the host last drained it (drain() cleared) */
    Dmg  *dmg; int dmg_len, dmg_cap;
    int   scrolled;            /* screen rows pushed to scrollback this batch */
    int   full_redraw;         /* geometry/clear happened: repaint everything */
    int   dirty;               /* a frame changed something since last render */
} Term;

#define MAX_TERMS 16
static Term *g_terms[MAX_TERMS];

static emacs_value Qnil, Qt;

/* ------------------------------------------------------------- utilities -- */

static Cell *ring_row(Term *t, int i) {
    int slot = (t->ring_start + i) % SCROLLBACK_MAX;
    return t->ring + (size_t)slot * t->cols;
}

static void ring_push(Term *t, const Cell *row) {
    int slot;
    if (t->scroll_len < SCROLLBACK_MAX) {
        slot = (t->ring_start + t->scroll_len) % SCROLLBACK_MAX;
        t->scroll_len++;
    } else {
        slot = t->ring_start;
        t->ring_start = (t->ring_start + 1) % SCROLLBACK_MAX;
        t->evicted++;
    }
    memcpy(t->ring + (size_t)slot * t->cols, row, (size_t)t->cols * sizeof(Cell));
}

static void dmg_push(Term *t, int y, int x, int len, int style) {
    if (t->dmg_len >= t->dmg_cap) {
        t->dmg_cap = t->dmg_cap ? t->dmg_cap * 2 : 256;
        t->dmg = realloc(t->dmg, (size_t)t->dmg_cap * sizeof(Dmg));
    }
    Dmg d = { y, x, len, style };
    t->dmg[t->dmg_len++] = d;
}

static void screen_alloc(Term *t, int cols, int rows) {
    if (cols < 1) cols = 1;
    if (rows < 1) rows = 1;
    if (t->cols != cols) {           /* width change invalidates history */
        free(t->ring);
        t->ring = calloc((size_t)SCROLLBACK_MAX * cols, sizeof(Cell));
        t->ring_start = t->scroll_len = 0;
    }
    free(t->screen);
    t->screen = calloc((size_t)cols * rows, sizeof(Cell));
    for (int i = 0; i < cols * rows; ++i) t->screen[i].ch = ' ';
    t->cols = cols;
    t->rows = rows;
    t->full_redraw = 1;
    t->dirty = 1;
}

/* --------------------------------------------------------- frame decoding -- */

typedef struct { const unsigned char *p, *end; int ok; } Rd;

static uint8_t  rd8 (Rd *r){ if(r->p>=r->end){r->ok=0;return 0;} return *r->p++; }
static uint16_t rd16(Rd *r){ uint16_t a=rd8(r); uint16_t b=rd8(r); return (uint16_t)(a|(b<<8)); }

static GColor rdcolor(Rd *r) {
    GColor c = {0,0,0,0};
    c.kind = rd8(r);
    if (c.kind == 1 || c.kind == 2) c.a = rd8(r);
    else if (c.kind == 3) { c.a = rd8(r); c.b = rd8(r); c.c = rd8(r); }
    return c;
}

/* Push the screen's top `n` rows into scrollback and shift the screen up. */
static void scroll_up(Term *t, int n) {
    if (n <= 0) return;
    if (n > t->rows) n = t->rows;
    for (int i = 0; i < n; ++i) ring_push(t, t->screen + (size_t)i * t->cols);
    int keep = t->rows - n;
    if (keep > 0)
        memmove(t->screen, t->screen + (size_t)n * t->cols,
                (size_t)keep * t->cols * sizeof(Cell));
    for (int i = keep * t->cols; i < t->rows * t->cols; ++i) {
        t->screen[i].ch = ' '; t->screen[i].style = 0;
    }
    t->scrolled += n;
    t->full_redraw = 1;   /* the whole screen shifted; host redraws it */
    t->dirty = 1;
}

static void apply_frame(Term *t, const unsigned char *buf, size_t len) {
    Rd r = { buf, buf + len, 1 };
    if (len < 10) return;
    rd8(&r);                       /* ver */
    uint8_t type  = rd8(&r);
    uint8_t flags = rd8(&r);
    rd8(&r);                       /* reserved */
    uint16_t cols = rd16(&r);
    uint16_t rows = rd16(&r);
    int16_t  base = (int16_t)rd16(&r);

    if (type == 5 || type == 6) return;           /* Bell / Commit: ignored */

    /* Resize establishes geometry.  Diff/Full carry the CANVAS height in the
     * header, not the screen height, so they must not resize. */
    if (!t->screen || (type == 2 && cols >= 1 && rows >= 1))
        screen_alloc(t, cols ? cols : 80, rows ? rows : 24);
    if (type == 2) return;

    if (type == 4) {                               /* Clear */
        for (int i = 0; i < t->rows * t->cols; ++i) {
            t->screen[i].ch = ' '; t->screen[i].style = 0;
        }
        t->full_redraw = 1;
        t->dirty = 1;
        return;
    }

    if (flags & 1) {                               /* style table */
        uint16_t n = rd16(&r);
        for (int k = 0; k < n && r.ok; ++k) {
            uint16_t id = rd16(&r);
            GColor fg = rdcolor(&r), bg = rdcolor(&r);
            uint16_t attrs = rd16(&r);
            if (id < MAX_STYLES) {
                t->styles[id].fg = fg; t->styles[id].bg = bg;
                t->styles[id].attrs = attrs; t->styles[id].valid = 1;
            }
        }
    }

    uint16_t nruns = rd16(&r);
    for (int k = 0; k < nruns && r.ok; ++k) {
        uint16_t row  = rd16(&r);
        uint16_t col  = rd16(&r);
        uint16_t rlen = rd16(&r);
        uint16_t sty  = rd16(&r);
        int y = base + row;
        if (y >= t->rows) { scroll_up(t, y - t->rows + 1); y = t->rows - 1; }
        int x = col, x0 = col;
        for (int i = 0; i < rlen && r.ok; ++i) {
            uint32_t cp; unsigned char lead = rd8(&r);
            int nb = (lead < 0x80) ? 1 : (lead < 0xE0) ? 2 : (lead < 0xF0) ? 3 : 4;
            if (nb == 1) cp = lead;
            else { cp = lead & (0xFF >> (nb + 1));
                   for (int b = 1; b < nb; ++b) cp = (cp << 6) | (rd8(&r) & 0x3F); }
            if (y >= 0 && y < t->rows && x >= 0 && x < t->cols) {
                Cell *c = &t->screen[(size_t)y * t->cols + x];
                c->ch = cp ? cp : ' ';
                c->style = sty;
            }
            ++x;
        }
        /* Record the overwritten span so the host can patch exactly these
         * cells in place — this is ansi-term's overwrite, decoded. */
        if (y >= 0 && y < t->rows && x > x0) {
            if (x0 < 0) x0 = 0;
            if (x > t->cols) x = t->cols;
            if (x > x0) dmg_push(t, y, x0, x - x0, sty);
        }
    }
    t->dirty = 1;
}

/* Scan the accumulator for complete APC frames (ESC _ G ... ESC \). */
static void drain(Term *t) {
    t->dmg_len = 0;            /* damage is per-drain; host consumes it after */
    t->scrolled = 0;
    size_t i = 0, consumed = 0;
    while (i + 3 <= t->acc_len) {
        if (!(t->acc[i] == 0x1b && t->acc[i+1] == '_' && t->acc[i+2] == 'G')) { ++i; continue; }
        size_t j = i + 3, stop = 0;
        while (j + 1 < t->acc_len) {
            if (t->acc[j] == 0x1b && t->acc[j+1] == '\\') { stop = j; break; }
            ++j;
        }
        if (!stop) break;                          /* partial frame */
        apply_frame(t, t->acc + i + 3, stop - (i + 3));
        i = stop + 2;
        consumed = i;
    }
    if (consumed) {
        memmove(t->acc, t->acc + consumed, t->acc_len - consumed);
        t->acc_len -= consumed;
    }
}

/* --------------------------------------------------------------- exports -- */

static intmax_t as_int(emacs_env *e, emacs_value v) { return e->extract_integer(e, v); }

static Term *term_of(emacs_env *e, emacs_value v) {
    int h = (int)as_int(e, v);
    return (h >= 0 && h < MAX_TERMS) ? g_terms[h] : NULL;
}

static emacs_value F_new(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    int cols = (int)as_int(e, a[0]), rows = (int)as_int(e, a[1]);
    for (int h = 0; h < MAX_TERMS; ++h) {
        if (g_terms[h]) continue;
        Term *t = calloc(1, sizeof(Term));
        t->cols = 0;
        screen_alloc(t, cols, rows);
        g_terms[h] = t;
        return e->make_integer(e, h);
    }
    return Qnil;
}

static emacs_value F_free(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    int h = (int)as_int(e, a[0]);
    if (h < 0 || h >= MAX_TERMS || !g_terms[h]) return Qnil;
    Term *t = g_terms[h];
    free(t->screen); free(t->ring); free(t->acc); free(t->dmg); free(t);
    g_terms[h] = NULL;
    return Qt;
}

static emacs_value F_feed(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    if (!t) return Qnil;
    ptrdiff_t len = 0;
    if (!e->copy_string_contents(e, a[1], NULL, &len)) return Qnil;
    size_t nb = len > 0 ? (size_t)(len - 1) : 0;
    if (nb) {
        if (t->acc_len + nb > t->acc_cap) {
            size_t cap = t->acc_cap ? t->acc_cap : 8192;
            while (cap < t->acc_len + nb) cap *= 2;
            t->acc = realloc(t->acc, cap); t->acc_cap = cap;
        }
        e->copy_string_contents(e, a[1], (char *)t->acc + t->acc_len, &len);
        t->acc_len += nb;
    }
    drain(t);
    return t->dirty ? Qt : Qnil;
}

static emacs_value F_resize(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    if (!t) return Qnil;
    screen_alloc(t, (int)as_int(e, a[1]), (int)as_int(e, a[2]));
    return Qt;
}

/* (agentty-grid--scroll-len H) -> rows currently in the scrollback ring. */
static emacs_value F_scroll_len(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    return e->make_integer(e, t ? t->scroll_len : 0);
}

/* (agentty-grid--screen-rows H) -> the screen height. */
static emacs_value F_screen_rows(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    return e->make_integer(e, t ? t->rows : 0);
}

/* (agentty-grid--evicted H) -> rows dropped off the FRONT of the ring. */
static emacs_value F_evicted(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    return e->make_integer(e, t ? t->evicted : 0);
}

/* Row `i` of the whole terminal: scrollback first, then the screen. */
static const Cell *row_at(Term *t, int i) {
    if (i < 0) return NULL;
    if (i < t->scroll_len) return ring_row(t, i);
    i -= t->scroll_len;
    if (i >= t->rows) return NULL;
    return t->screen + (size_t)i * t->cols;
}

static emacs_value color_lisp(emacs_env *e, GColor c) {
    switch (c.kind) {
        case 1: return e->make_integer(e, c.a);
        case 2: return e->make_integer(e, 256 + c.a);
        case 3: { char hex[8];
                  snprintf(hex, sizeof hex, "#%02x%02x%02x", c.a, c.b, c.c);
                  return e->make_string(e, hex, (ptrdiff_t)strlen(hex)); }
        default: return Qnil;
    }
}

/* Render one row's cells [0,width) into UTF-8 at text+*tp and push face spans
 * (offsets relative to `base_off`).  Returns the character count emitted. */
static int emit_row(emacs_env *e, Term *t, const Cell *row, int width,
                    char *text, size_t *tp, int base_off,
                    emacs_value *spans, size_t *ns, size_t span_cap) {
    int char_pos = base_off, x = 0;
    while (x < width) {
        uint16_t st = row ? row[x].style : 0;
        int beg = char_pos, rx = x;
        while (rx < width && (row ? row[rx].style : 0) == st) {
            uint32_t cp = (row && row[rx].ch) ? row[rx].ch : ' ';
            if (cp < 0x80) text[(*tp)++] = (char)cp;
            else if (cp < 0x800) { text[(*tp)++]=(char)(0xC0|(cp>>6)); text[(*tp)++]=(char)(0x80|(cp&0x3F)); }
            else if (cp < 0x10000){ text[(*tp)++]=(char)(0xE0|(cp>>12)); text[(*tp)++]=(char)(0x80|((cp>>6)&0x3F)); text[(*tp)++]=(char)(0x80|(cp&0x3F)); }
            else { text[(*tp)++]=(char)(0xF0|(cp>>18)); text[(*tp)++]=(char)(0x80|((cp>>12)&0x3F)); text[(*tp)++]=(char)(0x80|((cp>>6)&0x3F)); text[(*tp)++]=(char)(0x80|(cp&0x3F)); }
            ++char_pos; ++rx;
        }
        if (st && st < MAX_STYLES && t->styles[st].valid && *ns < span_cap) {
            Style *s = &t->styles[st];
            spans[*ns*5+0] = e->make_integer(e, beg);
            spans[*ns*5+1] = e->make_integer(e, char_pos);
            spans[*ns*5+2] = color_lisp(e, s->fg);
            spans[*ns*5+3] = color_lisp(e, s->bg);
            spans[*ns*5+4] = e->make_integer(e, s->attrs);
            ++*ns;
        }
        x = rx;
    }
    return char_pos - base_off;
}

static int row_width(Term *t, const Cell *row) {
    int last = -1;
    if (row) for (int x = 0; x < t->cols; ++x)
        if ((row[x].ch && row[x].ch != ' ') || row[x].style) last = x;
    return last + 1;
}

/* (agentty-grid--render H TOP HEIGHT) -> [TEXT SPANS]
 *
 * TEXT  = rows [TOP, TOP+HEIGHT) joined by \n (trailing spaces trimmed).
 * SPANS = flat vector [beg end fg bg attrs ...] in TEXT character offsets.
 * Used for the initial paint, scrollback appends, and full redraws. */
static emacs_value F_render(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    if (!t) return Qnil;
    int top = (int)as_int(e, a[1]);
    int h   = (int)as_int(e, a[2]);
    int total = t->scroll_len + t->rows;
    if (top < 0) top = 0;
    if (h < 1) h = 1;
    if (top + h > total) h = total - top;
    if (h < 1) return Qnil;

    size_t cap = (size_t)h * ((size_t)t->cols * 4 + 1) + 8;
    char *text = malloc(cap);
    size_t tp = 0; int char_pos = 0;
    size_t span_cap = (size_t)h * t->cols + 8;
    emacs_value *spans = malloc(span_cap * 5 * sizeof(emacs_value));
    size_t ns = 0;

    for (int i = 0; i < h; ++i) {
        const Cell *row = row_at(t, top + i);
        char_pos += emit_row(e, t, row, row_width(t, row),
                             text, &tp, char_pos, spans, &ns, span_cap);
        if (i + 1 < h) { text[tp++] = '\n'; ++char_pos; }
    }

    emacs_value etext = e->make_string(e, text, (ptrdiff_t)tp);
    free(text);
    emacs_value evspans = e->funcall(e, e->intern(e, "vector"),
                                     (ptrdiff_t)(ns * 5), spans);
    free(spans);
    emacs_value out[2] = { etext, evspans };
    return e->funcall(e, e->intern(e, "vector"), 2, out);
}

/* (agentty-grid--damage H) -> [FULL SCROLLED [y TEXT SPANS] ...]
 *
 * FULL     = t: the host should re-render the whole screen (geometry/clear/
 *            scroll happened); the per-row list is empty in that case.
 * SCROLLED = screen rows pushed into scrollback since the last drain.
 * Each remaining element patches SCREEN row y IN PLACE: TEXT is exactly
 * `cols` characters wide (space-padded), SPANS are face runs within it.
 * This is ansi-term's overwrite, one buffer line at a time. */
static emacs_value F_damage(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    if (!t) return Qnil;

    emacs_value full = t->full_redraw ? Qt : Qnil;
    emacs_value scrolled = e->make_integer(e, t->scrolled);

    /* collect distinct damaged screen rows (small: a few per frame) */
    int nrows = 0;
    int *rows = NULL;
    if (!t->full_redraw && t->dmg_len) {
        char *seen = calloc(t->rows, 1);
        rows = malloc((size_t)t->rows * sizeof(int));
        for (int i = 0; i < t->dmg_len; ++i) {
            int y = t->dmg[i].y;
            if (y >= 0 && y < t->rows && !seen[y]) { seen[y] = 1; rows[nrows++] = y; }
        }
        free(seen);
    }

    size_t nout = 2 + (size_t)nrows;
    emacs_value *out = malloc(nout * sizeof(emacs_value));
    out[0] = full; out[1] = scrolled;

    for (int k = 0; k < nrows; ++k) {
        int y = rows[k];
        const Cell *row = t->screen + (size_t)y * t->cols;
        size_t cap = (size_t)t->cols * 4 + 8;
        char *text = malloc(cap); size_t tp = 0; size_t ns = 0;
        size_t span_cap = (size_t)t->cols + 4;
        emacs_value *spans = malloc(span_cap * 5 * sizeof(emacs_value));
        /* full width so the buffer line keeps its columns for overwrite */
        emit_row(e, t, row, t->cols, text, &tp, 0, spans, &ns, span_cap);
        emacs_value etext = e->make_string(e, text, (ptrdiff_t)tp);
        emacs_value evspans = e->funcall(e, e->intern(e, "vector"),
                                         (ptrdiff_t)(ns * 5), spans);
        free(text); free(spans);
        emacs_value tri[3] = { e->make_integer(e, y), etext, evspans };
        out[2 + k] = e->funcall(e, e->intern(e, "vector"), 3, tri);
    }
    free(rows);

    /* damage consumed */
    t->full_redraw = 0; t->scrolled = 0; t->dmg_len = 0; t->dirty = 0;

    emacs_value res = e->funcall(e, e->intern(e, "vector"), (ptrdiff_t)nout, out);
    free(out);
    return res;
}

/* ---------------------------------------------------------------- module -- */

static void bind(emacs_env *e, const char *name, ptrdiff_t lo, ptrdiff_t hi,
                 emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *),
                 const char *doc) {
    emacs_value args[2] = { e->intern(e, name),
                            e->make_function(e, lo, hi, fn, doc, NULL) };
    e->funcall(e, e->intern(e, "defalias"), 2, args);
}

int emacs_module_init(struct emacs_runtime *rt) {
    emacs_env *e = rt->get_environment(rt);
    Qnil = e->make_global_ref(e, e->intern(e, "nil"));
    Qt   = e->make_global_ref(e, e->intern(e, "t"));

    bind(e, "agentty-grid--new",        2, 2, F_new,        "Create a terminal (COLS ROWS).");
    bind(e, "agentty-grid--free",       1, 1, F_free,       "Destroy a terminal.");
    bind(e, "agentty-grid--feed",       2, 2, F_feed,       "Feed bytes; non-nil if the display changed.");
    bind(e, "agentty-grid--resize",     3, 3, F_resize,     "Resize (COLS ROWS).");
    bind(e, "agentty-grid--scroll-len",  1, 1, F_scroll_len,  "Rows in the scrollback ring.");
    bind(e, "agentty-grid--screen-rows", 1, 1, F_screen_rows, "Screen height in rows.");
    bind(e, "agentty-grid--evicted",     1, 1, F_evicted,     "Rows dropped off the ring front.");
    bind(e, "agentty-grid--render",     3, 3, F_render,     "Render [TOP,TOP+HEIGHT) -> [TEXT SPANS].");
    bind(e, "agentty-grid--damage",     1, 1, F_damage,     "Damage since last drain -> [FULL SCROLLED [y TEXT SPANS]...].");

    emacs_value feat = e->intern(e, "agentty-grid-module");
    e->funcall(e, e->intern(e, "provide"), 1, &feat);
    return 0;
}
