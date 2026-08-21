/* agentty-grid.c — a FAST ANSI decoder for agentty-mode.
 *
 * agentty's inline (AGENTTY_EMACS_GRID=0) output is a small, well-behaved
 * subset of ANSI — the same stream that renders perfectly in ansi-term:
 *
 *     SGR      ESC [ … m        colors / attributes
 *     CUF      ESC [ n C        cursor forward n (used as padding)
 *     CUU      ESC [ n A        cursor up n     (rewrite the just-drawn block)
 *     CUD      ESC [ n B        cursor down n
 *     EL       ESC [ n K        erase in line (0/1/2)
 *     CR       \r               column 0
 *     LF       \n               next line (buffer grows)
 *     private  ESC [ ? … h/l    sync / cursor / paste — ignored
 *     OSC      ESC ] … BEL/ST   title, and our own 5379 follow — host peeks
 *
 * There is NO absolute cursor addressing and NO scroll region: vertical motion
 * is only \n (append) and CUU (up, to redraw the current block in place).  So
 * we DON'T maintain a screen or scrollback at all — we let the Emacs buffer
 * grow and let Emacs do the scrolling.  This module only translates the byte
 * stream into a compact list of buffer OPS the host replays at its cursor:
 *
 *     ["text" FACE]   insert/overwrite TEXT with FACE (nil = default)
 *     ["cr"]          move to column 0 of the current line
 *     ["nl"]          move to next line (create it at eob)
 *     ["up" N]        move up N lines, same column
 *     ["down" N]      move down N lines, same column
 *     ["right" N]     move right N columns (overwriting with spaces at eol)
 *     ["el" MODE]     erase in line: 0=to-eol 1=to-bol 2=whole line
 *
 * FACE is [fg bg attrs] or nil.  Colors: 0..15 basic, 16..255 xterm-256 index
 * biased by 256, or "#rrggbb".  attrs bitmask matches the host.  The host owns
 * the cursor, the buffer and scrolling; we own only the parse.  All of the
 * work is here in C, so it is fast; the host stays a thin replayer.
 */

#define _DEFAULT_SOURCE
#include <emacs-module.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

int plugin_is_GPL_compatible;

/* ---- SGR attribute bits (must match the host's face builder) ------------- */
enum { A_BOLD=1, A_DIM=2, A_ITALIC=4, A_UNDERLINE=8, A_STRIKE=16, A_INVERSE=32 };

typedef struct {
    /* current pen */
    int  fg, bg;         /* -1 = default; 0..255 index; or packed rgb+0x1000000 */
    int  fg_rgb, bg_rgb; /* 24-bit colour when fg/bg == RGB sentinel */
    int  attrs;

    /* undecoded byte accumulator (an escape can split across chunks) */
    unsigned char *acc; size_t acc_len, acc_cap;

    /* op output being built for the current feed */
    emacs_env  *e;
    emacs_value *ops; size_t ops_len, ops_cap;

    /* text run being coalesced before it is flushed as one op */
    char  *run; size_t run_len, run_cap;
    int    run_fg, run_bg, run_fg_rgb, run_bg_rgb, run_attrs; /* pen at run start */
    int    have_run;
} Term;

#define RGB_SENTINEL 0x1000000
#define MAX_TERMS 16
static Term *g_terms[MAX_TERMS];
static emacs_value Qnil;

/* ----------------------------------------------------------------- ops ---- */

static void op_push(Term *t, emacs_value v) {
    if (t->ops_len >= t->ops_cap) {
        t->ops_cap = t->ops_cap ? t->ops_cap * 2 : 64;
        t->ops = realloc(t->ops, t->ops_cap * sizeof(emacs_value));
    }
    t->ops[t->ops_len++] = v;
}

static emacs_value face_value(Term *t, int fg, int bg, int fg_rgb, int bg_rgb, int attrs) {
    emacs_env *e = t->e;
    if (fg < 0 && bg < 0 && attrs == 0) return Qnil;
    emacs_value f, b;
    if (fg == RGB_SENTINEL) { char h[8]; snprintf(h,sizeof h,"#%06x",fg_rgb&0xffffff); f=e->make_string(e,h,7); }
    else if (fg >= 0)        f = e->make_integer(e, fg);
    else                     f = Qnil;
    if (bg == RGB_SENTINEL) { char h[8]; snprintf(h,sizeof h,"#%06x",bg_rgb&0xffffff); b=e->make_string(e,h,7); }
    else if (bg >= 0)        b = e->make_integer(e, bg);
    else                     b = Qnil;
    emacs_value v[3] = { f, b, e->make_integer(e, attrs) };
    return e->funcall(e, e->intern(e, "vector"), 3, v);
}

/* Flush the coalesced text run (if any) as one ["text" FACE] op. */
static void flush_run(Term *t) {
    if (!t->have_run || t->run_len == 0) { t->have_run = 0; t->run_len = 0; return; }
    emacs_env *e = t->e;
    emacs_value txt = e->make_string(e, t->run, (ptrdiff_t)t->run_len);
    emacs_value face = face_value(t, t->run_fg, t->run_bg,
                                  t->run_fg_rgb, t->run_bg_rgb, t->run_attrs);
    emacs_value pair[2] = { txt, face };
    op_push(t, e->funcall(e, e->intern(e, "vector"), 2, pair));
    t->run_len = 0; t->have_run = 0;
}

static void run_append(Term *t, const char *bytes, size_t n) {
    if (!t->have_run) {
        t->have_run = 1; t->run_len = 0;
        t->run_fg = t->fg; t->run_bg = t->bg;
        t->run_fg_rgb = t->fg_rgb; t->run_bg_rgb = t->bg_rgb;
        t->run_attrs = t->attrs;
    }
    if (t->run_len + n > t->run_cap) {
        size_t cap = t->run_cap ? t->run_cap : 256;
        while (cap < t->run_len + n) cap *= 2;
        t->run = realloc(t->run, cap); t->run_cap = cap;
    }
    memcpy(t->run + t->run_len, bytes, n); t->run_len += n;
}

static void op_sym(Term *t, const char *sym) {
    flush_run(t);
    emacs_env *e = t->e;
    emacs_value s = e->make_string(e, sym, (ptrdiff_t)strlen(sym));
    op_push(t, e->funcall(e, e->intern(e, "vector"), 1, &s));
}

static void op_sym_n(Term *t, const char *sym, int nparam) {
    flush_run(t);
    emacs_env *e = t->e;
    emacs_value v[2] = { e->make_string(e, sym, (ptrdiff_t)strlen(sym)),
                         e->make_integer(e, nparam) };
    op_push(t, e->funcall(e, e->intern(e, "vector"), 2, v));
}

/* ------------------------------------------------------------- SGR parse -- */

static const int ANSI16 = 16;

static void sgr(Term *t, const int *p, int np) {
    if (np == 0) { t->fg = t->bg = -1; t->attrs = 0; return; }
    for (int i = 0; i < np; ++i) {
        int c = p[i];
        switch (c) {
            case 0:  t->fg = t->bg = -1; t->attrs = 0; break;
            case 1:  t->attrs |= A_BOLD; break;
            case 2:  t->attrs |= A_DIM; break;
            case 3:  t->attrs |= A_ITALIC; break;
            case 4:  t->attrs |= A_UNDERLINE; break;
            case 7:  t->attrs |= A_INVERSE; break;
            case 9:  t->attrs |= A_STRIKE; break;
            case 21: case 22: t->attrs &= ~(A_BOLD|A_DIM); break;
            case 23: t->attrs &= ~A_ITALIC; break;
            case 24: t->attrs &= ~A_UNDERLINE; break;
            case 27: t->attrs &= ~A_INVERSE; break;
            case 29: t->attrs &= ~A_STRIKE; break;
            case 39: t->fg = -1; break;
            case 49: t->bg = -1; break;
            default:
                if (c >= 30 && c <= 37) t->fg = c - 30;
                else if (c >= 40 && c <= 47) t->bg = c - 40;
                else if (c >= 90 && c <= 97) t->fg = c - 90 + 8;
                else if (c >= 100 && c <= 107) t->bg = c - 100 + 8;
                else if (c == 38 || c == 48) {
                    int is_fg = (c == 38);
                    if (i + 1 < np && p[i+1] == 5 && i + 2 < np) {
                        int idx = p[i+2]; i += 2;
                        if (is_fg) t->fg = idx; else t->bg = idx;
                    } else if (i + 1 < np && p[i+1] == 2 && i + 4 < np) {
                        int rgb = (p[i+2]<<16)|(p[i+3]<<8)|p[i+4]; i += 4;
                        if (is_fg) { t->fg = RGB_SENTINEL; t->fg_rgb = rgb; }
                        else       { t->bg = RGB_SENTINEL; t->bg_rgb = rgb; }
                    }
                }
        }
    }
    (void)ANSI16;
}

/* Parse a CSI body (params + final byte) at acc[start..]; return bytes used,
 * or 0 if the sequence is incomplete (need more input). */
static size_t handle_csi(Term *t, const unsigned char *s, size_t len) {
    /* s points just after ESC[.  Optional '?'/'>' private prefix, digits and
     * ';' params, then a final byte in @..~ . */
    size_t i = 0;
    int priv = 0;
    if (i < len && (s[i]=='?'||s[i]=='>'||s[i]=='=')) { priv = s[i]; ++i; }
    int params[32]; int np = 0; int cur = 0; int have = 0;
    while (i < len) {
        unsigned char b = s[i];
        if (b >= '0' && b <= '9') { cur = cur*10 + (b-'0'); have = 1; ++i; }
        else if (b == ';') { if (np < 32) params[np++] = have?cur:0; cur=0; have=0; ++i; }
        else if (b >= 0x20 && b <= 0x2f) { ++i; }   /* intermediate */
        else break;
    }
    if (i >= len) return 0;                          /* no final byte yet */
    if (np < 32) { int last = have ? cur : (np == 0 ? -1 : 0); params[np++] = last; }
    unsigned char final = s[i++];

    if (priv) return i;                              /* ?25l, ?2026h, etc: ignore */

    int n0 = (np >= 1 && params[0] >= 0) ? params[0] : 0;
    switch (final) {
        case 'm': {
            int pp[32]; int c = 0;
            for (int k = 0; k < np; ++k) pp[c++] = params[k] < 0 ? 0 : params[k];
            sgr(t, pp, c);
            break;
        }
        case 'C': op_sym_n(t, "right", n0 > 0 ? n0 : 1); break;
        case 'A': op_sym_n(t, "up",    n0 > 0 ? n0 : 1); break;
        case 'B': op_sym_n(t, "down",  n0 > 0 ? n0 : 1); break;
        case 'D': op_sym_n(t, "left",  n0 > 0 ? n0 : 1); break;
        case 'K': op_sym_n(t, "el", (np>=1 && params[0]>0) ? params[0] : 0); break;
        case 'G': op_sym_n(t, "col", n0 > 0 ? n0 - 1 : 0); break;
        /* H/f (absolute) — agentty inline doesn't use these; ignore safely */
        default: break;
    }
    return i;
}

/* OSC: ESC ] … (BEL | ESC \).  We don't act on it here (the host peeks the raw
 * bytes for its private 5379 follow-along); just consume it. */
static size_t handle_osc(const unsigned char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        if (s[i] == 0x07) return i + 1;
        if (s[i] == 0x1b && i + 1 < len && s[i+1] == '\\') return i + 2;
        if (s[i] == 0x1b) return 0;                  /* maybe start of ST split */
        ++i;
    }
    return 0;                                         /* incomplete */
}

/* Consume one ESC-introduced sequence at acc[0..].  Return bytes used, or 0 if
 * incomplete (leave it in the accumulator for the next chunk). */
static size_t handle_escape(Term *t, const unsigned char *s, size_t len) {
    if (len < 2) return 0;
    switch (s[1]) {
        case '[': { size_t u = handle_csi(t, s + 2, len - 2); return u ? u + 2 : 0; }
        case ']': { size_t u = handle_osc(s + 2, len - 2); return u ? u + 2 : 0; }
        case 'P': case '_': case '^': {              /* DCS/APC/PM: skip to ST */
            size_t u = handle_osc(s + 2, len - 2); return u ? u + 2 : 0;
        }
        case '=': case '>': return 2;                /* keypad mode: ignore */
        case '(': case ')': return (len >= 3) ? 3 : 0; /* charset: ignore */
        default: return 2;                           /* ESC x: ignore one */
    }
}

static void feed_bytes(Term *t, const unsigned char *buf, size_t len) {
    /* append to accumulator */
    if (t->acc_len + len > t->acc_cap) {
        size_t cap = t->acc_cap ? t->acc_cap : 8192;
        while (cap < t->acc_len + len) cap *= 2;
        t->acc = realloc(t->acc, cap); t->acc_cap = cap;
    }
    memcpy(t->acc + t->acc_len, buf, len); t->acc_len += len;

    size_t i = 0;
    while (i < t->acc_len) {
        unsigned char b = t->acc[i];
        if (b == 0x1b) {
            size_t used = handle_escape(t, t->acc + i, t->acc_len - i);
            if (used == 0) break;                    /* incomplete: keep tail */
            i += used;
        } else if (b == '\r') { op_sym(t, "cr"); ++i; }
        else if (b == '\n')   { op_sym(t, "nl"); ++i; }
        else if (b == 0x07)   { ++i; }               /* bell */
        else if (b == '\t')   { run_append(t, "        ", 8); ++i; }
        else if (b < 0x20)    { ++i; }               /* other C0: drop */
        else {
            /* a run of printable UTF-8 up to the next control/ESC */
            size_t j = i;
            while (j < t->acc_len && t->acc[j] >= 0x20 && t->acc[j] != 0x7f) ++j;
            /* If the run reaches end-of-buffer it may stop mid-UTF-8; back off
             * to the last complete codepoint and keep the partial bytes in acc
             * for the next chunk, so we never emit a truncated character. */
            if (j == t->acc_len && j > i) {
                size_t k = j;
                while (k > i && (t->acc[k-1] & 0xC0) == 0x80) --k; /* skip cont. */
                if (k > i) {
                    unsigned char lead = t->acc[k-1];
                    int need = (lead < 0x80) ? 1 : (lead < 0xE0) ? 2
                             : (lead < 0xF0) ? 3 : 4;
                    if ((size_t)(j - (k-1)) < (size_t)need) j = k - 1; /* incomplete */
                }
            }
            if (j > i) { run_append(t, (const char *)t->acc + i, j - i); i = j; }
            else break;                              /* only a partial char: wait */
        }
    }
    flush_run(t);
    /* keep any unconsumed tail (a split escape) at the front */
    if (i > 0) { memmove(t->acc, t->acc + i, t->acc_len - i); t->acc_len -= i; }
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
        Term *t = calloc(1, sizeof(Term));
        t->fg = t->bg = -1;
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
    free(t->acc); free(t->ops); free(t->run); free(t);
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
    unsigned char *buf = NULL;
    if (nb) {
        buf = malloc(nb + 1);
        e->copy_string_contents(e, a[1], (char *)buf, &len);
    }

    t->e = e; t->ops_len = 0;
    if (nb) feed_bytes(t, buf, nb);
    free(buf);

    emacs_value vec = e->funcall(e, e->intern(e, "vector"),
                                 (ptrdiff_t)t->ops_len, t->ops);
    return vec;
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

    bind(e, "agentty-grid--new",  0, 0, F_new,  "Create an ANSI decoder; returns a handle.");
    bind(e, "agentty-grid--free", 1, 1, F_free, "Destroy a decoder (H).");
    bind(e, "agentty-grid--feed", 2, 2, F_feed, "Feed bytes (H STRING) -> vector of buffer ops.");

    emacs_value feat = e->intern(e, "agentty-grid-module");
    e->funcall(e, e->intern(e, "provide"), 1, &feat);
    return 0;
}
