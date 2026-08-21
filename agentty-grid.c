/* agentty-grid.c — decode agentty's BINARY GRID frames into buffer ops.
 *
 * With AGENTTY_HOST=emacs (and grid mode on), agentty emits maya's grid
 * protocol instead of ANSI: structured cell diffs wrapped in APC frames
 *
 *     ESC _ G <binary> ESC \
 *
 * INLINE grid mode (what the dock uses) emits the WHOLE content as one growing
 * surface with ABSOLUTE row addressing — no cursor motion, no scroll frames:
 *
 *     Resize(cols, rows)   the surface is `rows' lines tall (content height)
 *     Full / Diff          runs { row, col, len, style } re-state those rows
 *
 * So the conversion to an Emacs buffer is direct and needs no terminal model:
 * row R of a frame is buffer line R; a run overwrites columns [col, col+len)
 * of that line.  The buffer grows as `rows' grows and Emacs shows the tail —
 * exactly like ansi-term's scrollback, but fed by clean structured diffs.
 *
 * agentty-grid--feed(H, bytes) returns a vector of OPS the host replays:
 *
 *     ["resize" ROWS COLS]            the surface is now ROWS x COLS
 *     ["clear"]                       wipe the surface
 *     [ROW COL "text" [fg bg attrs]]  overwrite line ROW cols [COL,COL+len)
 *
 * FACE = [fg bg attrs] or nil.  fg/bg: 0..15 basic, 16..255 xterm index, or
 * "#rrggbb".  attrs bitmask matches the host's face builder.
 */

#define _DEFAULT_SOURCE
#include <emacs-module.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

int plugin_is_GPL_compatible;

#define MAX_STYLES 4096
enum { A_BOLD=1, A_DIM=2, A_ITALIC=4, A_UNDERLINE=8, A_STRIKE=16, A_INVERSE=32,
       A_CONCEAL=64 };

typedef struct { uint8_t kind, a, b, c; } GColor;      /* kind 0/1/2/3 */
typedef struct { GColor fg, bg; uint16_t attrs; uint8_t valid; } Style;

typedef struct {
    Style styles[MAX_STYLES];         /* interned per session (ids persist) */
    unsigned char *acc; size_t acc_len, acc_cap;   /* split-frame accumulator */

    emacs_env  *e;
    emacs_value *ops; size_t ops_len, ops_cap;
} Term;

#define MAX_TERMS 16
static Term *g_terms[MAX_TERMS];
static emacs_value Qnil;

/* ----------------------------------------------------------------- ops ---- */

static void op_push(Term *t, emacs_value v) {
    if (t->ops_len >= t->ops_cap) {
        t->ops_cap = t->ops_cap ? t->ops_cap * 2 : 128;
        t->ops = realloc(t->ops, t->ops_cap * sizeof(emacs_value));
    }
    t->ops[t->ops_len++] = v;
}

static emacs_value color_lisp(emacs_env *e, GColor c) {
    switch (c.kind) {
        case 1: return e->make_integer(e, c.a);            /* Named16  */
        case 2: return e->make_integer(e, c.a);            /* Indexed256 (0..255) */
        case 3: { char h[8]; snprintf(h,sizeof h,"#%02x%02x%02x",c.a,c.b,c.c);
                  return e->make_string(e, h, 7); }        /* Rgb */
        default: return Qnil;                              /* Default */
    }
}

static emacs_value face_lisp(Term *t, uint16_t sid) {
    emacs_env *e = t->e;
    if (sid >= MAX_STYLES || !t->styles[sid].valid) return Qnil;
    Style *s = &t->styles[sid];
    if (s->fg.kind == 0 && s->bg.kind == 0 && s->attrs == 0) return Qnil;
    emacs_value v[3] = { color_lisp(e, s->fg), color_lisp(e, s->bg),
                         e->make_integer(e, s->attrs) };
    return e->funcall(e, e->intern(e, "vector"), 3, v);
}

/* --------------------------------------------------------- frame decoding -- */

typedef struct { const unsigned char *p, *end; int ok; } Rd;
static uint8_t  rd8 (Rd *r){ if(r->p>=r->end){r->ok=0;return 0;} return *r->p++; }
static uint16_t rd16(Rd *r){ uint16_t a=rd8(r), b=rd8(r); return (uint16_t)(a|(b<<8)); }

static GColor rdcolor(Rd *r) {
    GColor c = {0,0,0,0};
    c.kind = rd8(r);
    if (c.kind == 1 || c.kind == 2) c.a = rd8(r);
    else if (c.kind == 3) { c.a = rd8(r); c.b = rd8(r); c.c = rd8(r); }
    return c;
}

static void apply_frame(Term *t, const unsigned char *buf, size_t len) {
    emacs_env *e = t->e;
    Rd r = { buf, buf + len, 1 };
    if (len < 10) return;
    rd8(&r);                       /* ver */
    uint8_t type  = rd8(&r);
    uint8_t flags = rd8(&r);
    rd8(&r);                       /* reserved */
    uint16_t cols = rd16(&r);
    uint16_t rows = rd16(&r);
    int16_t  base = (int16_t)rd16(&r);
    (void)cols;

    if (type == 5 || type == 3) return;             /* Bell/Cursor: n/a inline */

    if (type == 6) {                                   /* Commit: freeze top N live
                                                          rows into history.  The
                                                          count rides the rows
                                                          header field; any runs in
                                                          the frame are redundant
                                                          re-states (the text is
                                                          already in the buffer) —
                                                          marker-bump only. */
        emacs_value v[2] = { e->make_string(e, "commit", 6), e->make_integer(e, rows) };
        op_push(t, e->funcall(e, e->intern(e, "vector"), 2, v));
        return;
    }

    if (type == 2) {                                   /* Resize */
        emacs_value v[3] = { e->make_string(e, "resize", 6),
                             e->make_integer(e, rows),
                             e->make_integer(e, cols) };
        op_push(t, e->funcall(e, e->intern(e, "vector"), 3, v));
        return;
    }
    if (type == 4) {                                   /* Clear */
        emacs_value s = e->make_string(e, "clear", 5);
        op_push(t, e->funcall(e, e->intern(e, "vector"), 1, &s));
        return;
    }

    if (flags & 1) {                                   /* style table */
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

    /* cell runs: n × { row, col, len(codepoints), style, utf8 } */
    uint16_t nruns = rd16(&r);
    /* scratch text buffer, grown as needed */
    static char *text = NULL; static size_t text_cap = 0;
    for (int k = 0; k < nruns && r.ok; ++k) {
        uint16_t row = rd16(&r);
        uint16_t col = rd16(&r);
        uint16_t rl  = rd16(&r);
        uint16_t sid = rd16(&r);
        int y = base + row;                            /* base is viewport anchor */

        size_t need = (size_t)rl * 4 + 8;
        if (need > text_cap) { text_cap = need; text = realloc(text, text_cap); }
        size_t tp = 0;
        for (int i = 0; i < rl && r.ok; ++i) {
            unsigned char lead = rd8(&r);
            int nb = (lead < 0x80) ? 1 : (lead < 0xE0) ? 2 : (lead < 0xF0) ? 3 : 4;
            text[tp++] = (char)lead;
            for (int b = 1; b < nb && r.ok; ++b) text[tp++] = (char)rd8(&r);
        }
        if (y < 0) continue;
        emacs_value patch[4] = {
            e->make_integer(e, y),
            e->make_integer(e, col),
            e->make_string(e, text, (ptrdiff_t)tp),
            face_lisp(t, sid)
        };
        op_push(t, e->funcall(e, e->intern(e, "vector"), 4, patch));
    }
}

/* Scan the accumulator for complete APC frames (ESC _ G ... ESC \). */
static void drain(Term *t) {
    size_t i = 0, consumed = 0;
    while (i + 3 <= t->acc_len) {
        if (!(t->acc[i]==0x1b && t->acc[i+1]=='_' && t->acc[i+2]=='G')) { ++i; continue; }
        size_t j = i + 3, stop = 0;
        while (j + 1 < t->acc_len) {
            if (t->acc[j]==0x1b && t->acc[j+1]=='\\') { stop = j; break; }
            ++j;
        }
        if (!stop) break;                              /* partial frame */
        apply_frame(t, t->acc + i + 3, stop - (i + 3));
        i = stop + 2; consumed = i;
    }
    if (consumed) { memmove(t->acc, t->acc + consumed, t->acc_len - consumed);
                    t->acc_len -= consumed; }
}

/* --------------------------------------------------------------- exports -- */

static intmax_t as_int(emacs_env *e, emacs_value v) { return e->extract_integer(e, v); }
static Term *term_of(emacs_env *e, emacs_value v) {
    int h = (int)as_int(e, v);
    return (h >= 0 && h < MAX_TERMS) ? g_terms[h] : NULL;
}

static emacs_value F_new(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)a; (void)d;
    for (int h = 0; h < MAX_TERMS; ++h) {
        if (g_terms[h]) continue;
        g_terms[h] = calloc(1, sizeof(Term));
        return e->make_integer(e, h);
    }
    return Qnil;
}

static emacs_value F_free(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    int h = (int)as_int(e, a[0]);
    if (h < 0 || h >= MAX_TERMS || !g_terms[h]) return Qnil;
    Term *t = g_terms[h];
    free(t->acc); free(t->ops); free(t);
    g_terms[h] = NULL;
    return e->intern(e, "t");
}

/* (agentty-grid--feed H STRING) -> vector of ops (see file header). */
static emacs_value F_feed(emacs_env *e, ptrdiff_t n, emacs_value *a, void *d) {
    (void)n; (void)d;
    Term *t = term_of(e, a[0]);
    if (!t) return Qnil;
    ptrdiff_t len = 0;
    if (!e->copy_string_contents(e, a[1], NULL, &len)) return Qnil;
    size_t nb = len > 0 ? (size_t)(len - 1) : 0;
    if (nb) {
        if (t->acc_len + nb > t->acc_cap) {
            size_t cap = t->acc_cap ? t->acc_cap : 16384;
            while (cap < t->acc_len + nb) cap *= 2;
            t->acc = realloc(t->acc, cap); t->acc_cap = cap;
        }
        e->copy_string_contents(e, a[1], (char *)t->acc + t->acc_len, &len);
        t->acc_len += nb;
    }
    t->e = e; t->ops_len = 0;
    drain(t);
    return e->funcall(e, e->intern(e, "vector"), (ptrdiff_t)t->ops_len, t->ops);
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

    bind(e, "agentty-grid--new",  0, 0, F_new,  "Create a grid decoder; returns a handle.");
    bind(e, "agentty-grid--free", 1, 1, F_free, "Destroy a decoder (H).");
    bind(e, "agentty-grid--feed", 2, 2, F_feed, "Feed bytes (H STRING) -> vector of buffer ops.");

    emacs_value feat = e->intern(e, "agentty-grid-module");
    e->funcall(e, e->intern(e, "provide"), 1, &feat);
    return 0;
}
