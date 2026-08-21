/* agentty-grid.c — terminal core for agentty-mode, as an Emacs module.
 *
 * WHY C: the Elisp renderer had to walk every cell of every changed row in
 * Lisp, and that work happens inside the process filter — starving Emacs's
 * event loop, which is what made scrolling feel stuck.  Here the whole hot
 * path (frame decode, screen model, scrollback ring, viewport rendering) is C;
 * Lisp only inserts one prebuilt string and applies a handful of face spans.
 *
 * MODEL — a real terminal:
 *
 *   scrollback ring (SCROLLBACK_MAX rows, oldest evicted)
 *   ┌──────────────────────────────┐
 *   │ row  0 .. scroll_len-1       │  immutable history
 *   ├──────────────────────────────┤
 *   │ screen: rows × cols          │  live, redrawn by frames
 *   └──────────────────────────────┘
 *
 *   total_rows()  = scroll_len + rows
 *   viewport(top, height) -> one UTF-8 string + face spans
 *
 * agentty is INLINE: it emits more content than one screen and expects the
 * terminal to keep the overflow.  When a frame's content is taller than the
 * screen, the excess top rows are pushed into the ring exactly once.
 *
 * COLUMN MODEL (matches maya's build_row_runs, the wire's source of truth):
 *   run.col = COLUMN of the first cell; run.len = CODEPOINT count.
 *   A wide glyph is 1 codepoint over 2 columns; maya folds the trailing half
 *   out of the stream.  agentty's UI is all single-width, so column index and
 *   character index coincide — we assert that by advancing one cell per
 *   codepoint and never inserting filler.
 */

#define _DEFAULT_SOURCE
#include <emacs-module.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>

int plugin_is_GPL_compatible;

#define SCROLLBACK_MAX 10000
#define MAX_STYLES     4096

/* ----------------------------------------------------------------- model -- */

typedef struct {
    uint32_t ch;      /* codepoint (0 -> space) */
    uint16_t style;   /* style id */
} Cell;

typedef struct {
    uint8_t  kind;    /* 0 default, 1 named, 2 indexed, 3 rgb */
    uint8_t  a, b, c;
} GColor;

typedef struct {
    GColor   fg, bg;
    uint16_t attrs;
    uint8_t  valid;
} Style;

typedef struct {
    int   cols, rows;          /* screen geometry */
    Cell *screen;              /* rows*cols */

    Cell *ring;                /* SCROLLBACK_MAX * cols, circular */
    int   ring_start;          /* index of the oldest row */
    int   scroll_len;          /* rows currently held (<= SCROLLBACK_MAX) */
    int   evicted;             /* rows dropped off the front (ring full) */

    Style styles[MAX_STYLES];

    /* Per-screen-row damage.  The host rewrites only the rows that actually
     * changed: replacing the whole screen region every frame made redisplay
     * repaint all of it, which reads as a blink. */
    unsigned char *dirty_rows;   /* rows bytes */
    int   all_dirty;             /* force a full screen rewrite */
    int   scrolled;              /* rows scrolled off since the last drain */

    unsigned char *acc;        /* undecoded byte accumulator */
    size_t acc_len, acc_cap;

    int   dirty;               /* a frame changed something */
} Term;

/* one terminal per session handle */
#define MAX_TERMS 16
static Term *g_terms[MAX_TERMS];

static emacs_value Qnil, Qt;

/* ------------------------------------------------------------- utilities -- */

static Cell *ring_row(Term *t, int i) {           /* i in [0, scroll_len) */
    int slot = (t->ring_start + i) % SCROLLBACK_MAX;
    return t->ring + (size_t)slot * t->cols;
}

static void ring_push(Term *t, const Cell *row) {
    int slot;
    if (t->scroll_len < SCROLLBACK_MAX) {
        slot = (t->ring_start + t->scroll_len) % SCROLLBACK_MAX;
        t->scroll_len++;
    } else {                                       /* full: evict the oldest */
        slot = t->ring_start;
        t->ring_start = (t->ring_start + 1) % SCROLLBACK_MAX;
        t->evicted++;
    }
    memcpy(t->ring + (size_t)slot * t->cols, row, (size_t)t->cols * sizeof(Cell));
}

static void mark_row(Term *t, int y) {
    if (t->dirty_rows && y >= 0 && y < t->rows) t->dirty_rows[y] = 1;
    t->dirty = 1;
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
    free(t->dirty_rows);
    t->dirty_rows = calloc((size_t)rows, 1);
    t->cols = cols;
    t->rows = rows;
    t->dirty = 1;
    t->all_dirty = 1;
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
    /* A scroll SHIFTS content up; it does not rewrite it.  The rows that were
     * already correct in the host's buffer are still correct, just one row
     * higher, and the host handles that by moving its screen marker.  So shift
     * the damage set the same way and mark only the newly-exposed rows at the
     * bottom.  Setting all_dirty here forced a full-screen rewrite on every
     * scroll-off, which is what blinked when a row went into scrollback. */
    if (t->dirty_rows) {
        if (keep > 0) memmove(t->dirty_rows, t->dirty_rows + n, (size_t)keep);
        for (int y = keep; y < t->rows; ++y) t->dirty_rows[y] = 1;
    }
    t->dirty = 1;
    t->scrolled += n;          /* tell the host how far to move its marker */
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
     * header, which is not the screen height, so they must not resize. */
    if (!t->screen || (type == 2 && cols >= 1 && rows >= 1))
        screen_alloc(t, cols ? cols : 80, rows ? rows : 24);
    if (type == 2) return;

    if (type == 4) {                               /* Clear */
        for (int i = 0; i < t->rows * t->cols; ++i) {
            t->screen[i].ch = ' '; t->screen[i].style = 0;
        }
        t->dirty = 1;
        t->all_dirty = 1;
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

    /* Inline overflow: content taller than the screen scrolls off the top. */
    uint16_t nruns_peek = 0;
    { Rd probe = r; nruns_peek = rd16(&probe); (void)nruns_peek; }

    uint16_t nruns = rd16(&r);
    for (int k = 0; k < nruns && r.ok; ++k) {
        uint16_t row  = rd16(&r);
        uint16_t col  = rd16(&r);
        uint16_t rlen = rd16(&r);
        uint16_t sty  = rd16(&r);
        int y = base + row;
        /* A row beyond the screen means the content scrolled: push the
         * overflow into scrollback and re-target within the screen. */
        if (y >= t->rows) { scroll_up(t, y - t->rows + 1); y = t->rows - 1; }
        int x = col;
        for (int i = 0; i < rlen && r.ok; ++i) {
            uint32_t cp; unsigned char lead = rd8(&r);
            int nb = (lead < 0x80) ? 1 : (lead < 0xE0) ? 2 : (lead < 0xF0) ? 3 : 4;
            if (nb == 1) cp = lead;
            else { cp = lead & (0xFF >> (nb + 1));
                   for (int b = 1; b < nb; ++b) cp = (cp << 6) | (rd8(&r) & 0x3F); }
            if (y >= 0 && y < t->rows && x >= 0 && x < t->cols) {
                Cell *c = &t->screen[(size_t)y * t->cols + x];
                if (c->ch != (cp ? cp : ' ') || c->style != sty) {
                    c->ch = cp ? cp : ' ';
                    c->style = sty;
                    mark_row(t, y);     /* only rows that really changed */
                }
            }
            ++x;
        }
    }
}

/* Scan the accumulator for complete APC frames (ESC _ G ... ESC \). */
static void drain(Term *t) {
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
        t->cols = 0;                       /* force ring alloc */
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
    free(t->screen); free(t->ring); free(t->acc); free(t->dirty_rows); free(t);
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

static emacs_value F_total_rows(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    return e->make_integer(e, t ? t->scroll_len + t->rows : 0);
}

/* (agentty-grid--scroll-len H) -> rows currently in the scrollback ring.
 * The host uses this to APPEND newly scrolled-off rows instead of rebuilding
 * the whole buffer: scrollback is immutable, only the screen is redrawn. */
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

/* (agentty-grid--evicted H) -> rows dropped off the FRONT of the ring.
 * Non-zero once history exceeds SCROLLBACK_MAX; the host then knows its
 * buffer prefix is stale and must be rebuilt. */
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

/* (agentty-grid--take-scrolled H) -> rows scrolled off since the last call.
 * The host advances its screen marker by this many lines instead of
 * rewriting the screen: the rows are unchanged, only shifted. */
static emacs_value F_take_scrolled(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    if (!t) return e->make_integer(e, 0);
    int s = t->scrolled; t->scrolled = 0;
    return e->make_integer(e, s);
}

/* (agentty-grid--dirty-rows H) -> vector of screen row indices to redraw,
 * or t meaning "all of them".  Consumes the damage set. */
static emacs_value F_dirty_rows(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    if (!t) return Qnil;
    if (t->all_dirty) {
        t->all_dirty = 0;
        if (t->dirty_rows) memset(t->dirty_rows, 0, (size_t)t->rows);
        return Qt;
    }
    emacs_value *ys = malloc(sizeof(emacs_value) * (size_t)t->rows);
    int k = 0;
    for (int y = 0; y < t->rows; ++y)
        if (t->dirty_rows && t->dirty_rows[y]) ys[k++] = e->make_integer(e, y);
    if (t->dirty_rows) memset(t->dirty_rows, 0, (size_t)t->rows);
    emacs_value v = e->funcall(e, e->intern(e, "vector"), k, ys);
    free(ys);
    return v;
}

/* (agentty-grid--render H TOP HEIGHT) -> [TEXT SPANS]
 *
 * TEXT  = rows [TOP, TOP+HEIGHT) joined by \n, each exactly `cols` chars.
 * SPANS = flat vector [beg end fg bg attrs ...] in TEXT character offsets.
 *
 * Building the whole viewport in one pass here is the point: Lisp does a
 * single insert plus a few face applications, instead of walking cells. */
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
    size_t tp = 0;
    int char_pos = 0;

    /* spans: at most one per style change per row */
    size_t span_cap = (size_t)h * t->cols + 8;
    emacs_value *spans = malloc(span_cap * 5 * sizeof(emacs_value));
    size_t ns = 0;

    for (int i = 0; i < h; ++i) {
        const Cell *row = row_at(t, top + i);
        int x = 0;
        while (x < t->cols) {
            uint16_t st = row ? row[x].style : 0;
            int beg = char_pos, rx = x;
            while (rx < t->cols && (row ? row[rx].style : 0) == st) {
                uint32_t cp = row ? row[rx].ch : ' ';
                if (!cp) cp = ' ';
                if (cp < 0x80) text[tp++] = (char)cp;
                else if (cp < 0x800) { text[tp++]=(char)(0xC0|(cp>>6)); text[tp++]=(char)(0x80|(cp&0x3F)); }
                else if (cp < 0x10000){ text[tp++]=(char)(0xE0|(cp>>12)); text[tp++]=(char)(0x80|((cp>>6)&0x3F)); text[tp++]=(char)(0x80|(cp&0x3F)); }
                else { text[tp++]=(char)(0xF0|(cp>>18)); text[tp++]=(char)(0x80|((cp>>12)&0x3F)); text[tp++]=(char)(0x80|((cp>>6)&0x3F)); text[tp++]=(char)(0x80|(cp&0x3F)); }
                ++char_pos; ++rx;
            }
            if (st && st < MAX_STYLES && t->styles[st].valid && ns < span_cap) {
                Style *s = &t->styles[st];
                spans[ns*5+0] = e->make_integer(e, beg);
                spans[ns*5+1] = e->make_integer(e, char_pos);
                spans[ns*5+2] = color_lisp(e, s->fg);
                spans[ns*5+3] = color_lisp(e, s->bg);
                spans[ns*5+4] = e->make_integer(e, s->attrs);
                ++ns;
            }
            x = rx;
        }
        if (i + 1 < h) { text[tp++] = '\n'; ++char_pos; }
    }

    emacs_value etext = e->make_string(e, text, (ptrdiff_t)tp);
    free(text);
    emacs_value evspans = e->funcall(e, e->intern(e, "vector"),
                                     (ptrdiff_t)(ns * 5), spans);
    free(spans);
    t->dirty = 0;
    emacs_value out[2] = { etext, evspans };
    return e->funcall(e, e->intern(e, "vector"), 2, out);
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
    bind(e, "agentty-grid--total-rows", 1, 1, F_total_rows, "Scrollback + screen rows.");
    bind(e, "agentty-grid--scroll-len",  1, 1, F_scroll_len,  "Rows in the scrollback ring.");
    bind(e, "agentty-grid--screen-rows", 1, 1, F_screen_rows, "Screen height in rows.");
    bind(e, "agentty-grid--evicted",     1, 1, F_evicted,     "Rows dropped off the ring front.");
    bind(e, "agentty-grid--dirty-rows",  1, 1, F_dirty_rows,  "Damaged screen rows (vector), or t for all.");
    bind(e, "agentty-grid--take-scrolled",1, 1, F_take_scrolled,"Rows scrolled off since the last call.");
    bind(e, "agentty-grid--render",     3, 3, F_render,     "Render [TOP,TOP+HEIGHT) -> [TEXT SPANS].");

    emacs_value feat = e->intern(e, "agentty-grid-module");
    e->funcall(e, e->intern(e, "provide"), 1, &feat);
    return 0;
}
