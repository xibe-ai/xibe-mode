/* agentty-grid.c — decode agentty's BINARY GRID frames into buffer ops.
 *
 * SPDX-License-Identifier: Apache-2.0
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

/* Emacs refuses to load a module that does not export this symbol; it asserts
 * the module's license is GPL-compatible.  This module is Apache-2.0, which
 * the FSF lists as GPLv3-compatible (Apache-2.0 code may be combined into the
 * GPLv3 Emacs), so the assertion is legally correct. */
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
        size_t cap = t->ops_cap ? t->ops_cap * 2 : 128;
        emacs_value *no = realloc(t->ops, cap * sizeof(emacs_value));
        if (!no) return;                 /* OOM: drop op, keep old buffer intact */
        t->ops = no; t->ops_cap = cap;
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

/* Sanitize LEN bytes at S IN PLACE so they are valid UTF-8: any byte that is
 * not part of a well-formed sequence becomes '?'.  maya emits valid UTF-8, but
 * a wire desync or a truncated continuation must never reach `make_string' —
 * it signals `wrong-type-argument utf-8-string-p' and takes down the whole
 * filter chunk.  Returns the (unchanged) length; sanitization is byte-for-byte
 * so column widths are preserved. */
static size_t utf8_sanitize(char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        unsigned char c = (unsigned char)s[i];
        int nb = (c < 0x80) ? 1 : (c < 0xC2) ? 0            /* 0x80-0xC1: bad lead */
               : (c < 0xE0) ? 2 : (c < 0xF0) ? 3 : (c < 0xF5) ? 4 : 0;
        if (nb == 0) { s[i++] = '?'; continue; }            /* stray/overlong lead */
        if (nb == 1) { i++; continue; }                    /* ASCII */
        if (i + (size_t)nb > len) { s[i++] = '?'; continue; } /* truncated tail */
        int ok = 1;
        for (int b = 1; b < nb; ++b)
            if (((unsigned char)s[i+(size_t)b] & 0xC0) != 0x80) { ok = 0; break; }
        if (!ok) { s[i++] = '?'; continue; }               /* bad continuation */
        i += (size_t)nb;
    }
    return len;
}

/* Parse ONE APC grid-frame body (the bytes between ESC_G and ESC\).
 * BUF/LEN span from just after ESC_G to the end of the accumulator (NOT a
 * pre-scanned slice — the body is binary and may itself contain the bytes
 * 0x1b 0x5c, so it cannot be delimited by scanning for ESC\).  We parse the
 * frame STRUCTURALLY; the reader reports exactly how many bytes it consumed.
 *
 * Returns the number of body bytes consumed, or 0 if the frame is incomplete
 * (the chunk boundary split it) — in which case any ops emitted so far are
 * rolled back so the caller can re-feed the whole frame next chunk without
 * double-applying.  On success the caller must still step over the trailing
 * ESC\ terminator (2 bytes). */
static size_t apply_frame(Term *t, const unsigned char *buf, size_t len) {
    emacs_env *e = t->e;
    size_t ops_checkpoint = t->ops_len;   /* for rollback on a partial frame */
    Rd r = { buf, buf + len, 1 };
    if (len < 12) return 0;
    rd8(&r);                       /* ver */
    uint8_t type  = rd8(&r);
    uint8_t flags = rd8(&r);
    rd8(&r);                       /* reserved */
    uint16_t cols = rd16(&r);
    uint16_t rows = rd16(&r);
    int16_t  base = (int16_t)rd16(&r);
    (void)cols;

    /* Emit the structural op for non-Diff types.  We do NOT return here: every
     * frame still carries a style table (flags&1), an nruns field, its runs,
     * and an optional cursor block (flags&2) that we must CONSUME so the
     * returned length lands exactly on the ESC\ terminator.  For commit/resize/
     * clear the runs are redundant re-states (text is already in the buffer),
     * so `emit_runs` below is disabled for them. */
    int emit_runs = (type != 2 && type != 4 && type != 6 && type != 5 && type != 3);
    switch (type) {
    case 6: {                                          /* Commit: marker-bump */
        emacs_value v[2] = { e->make_string(e, "commit", 6), e->make_integer(e, rows) };
        op_push(t, e->funcall(e, e->intern(e, "vector"), 2, v)); break; }
    case 2: {                                           /* Resize */
        emacs_value v[3] = { e->make_string(e, "resize", 6),
                             e->make_integer(e, rows), e->make_integer(e, cols) };
        op_push(t, e->funcall(e, e->intern(e, "vector"), 3, v)); break; }
    case 4: {                                           /* Clear */
        emacs_value s = e->make_string(e, "clear", 5);
        op_push(t, e->funcall(e, e->intern(e, "vector"), 1, &s)); break; }
    default: break;                                     /* Diff/Full/Bell/Cursor */
    }

    if (flags & 1) {                                   /* style table */
        uint16_t n = rd16(&r);
        for (int k = 0; k < n && r.ok; ++k) {
            uint16_t id = rd16(&r);
            GColor fg = rdcolor(&r), bg = rdcolor(&r);
            uint16_t attrs = rd16(&r);
            if (id < MAX_STYLES) {        /* ids >= MAX_STYLES are silently dropped */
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
            if (!r.ok) break;                          /* ran dry on the lead byte */
            int nb = (lead < 0x80) ? 1 : (lead < 0xE0) ? 2 : (lead < 0xF0) ? 3 : 4;
            text[tp++] = (char)lead;
            for (int b = 1; b < nb; ++b) {
                unsigned char cont = rd8(&r);
                if (!r.ok) break;                      /* codepoint split across chunk */
                text[tp++] = (char)cont;
            }
        }
        /* If the reader ran past the buffer, the frame is incomplete: DO NOT
         * build a string from the half-written (invalid UTF-8) scratch —
         * `make_string' would signal `wrong-type-argument utf-8-string-p'.
         * Bail; the whole frame is rolled back and re-fed next chunk. */
        if (!r.ok) break;
        if (y < 0 || !emit_runs) continue;             /* consume bytes; emit only
                                                          for Diff/Full frames */
        utf8_sanitize(text, tp);                       /* guarantee valid UTF-8 */
        emacs_value patch[4] = {
            e->make_integer(e, y),
            e->make_integer(e, col),
            e->make_string(e, text, (ptrdiff_t)tp),
            face_lisp(t, sid)
        };
        op_push(t, e->funcall(e, e->intern(e, "vector"), 4, patch));
    }

    /* Optional trailing cursor block (flags bit 2): u16 row, u16 col, u8 vis.
     * We don't render a cursor, but we MUST consume these bytes so the
     * returned length lands exactly on the ESC\ terminator. */
    if (flags & 2) { rd16(&r); rd16(&r); rd8(&r); }

    /* If the reader ran past the accumulator at any point, the chunk boundary
     * split this frame mid-body.  Discard every op we emitted for it and tell
     * the caller to wait for more bytes; the whole frame is re-fed next time. */
    if (!r.ok) { t->ops_len = ops_checkpoint; return 0; }
    return (size_t)(r.p - buf);
}

/* Emit a follow op:  ["follow" PAYLOAD] */
static void push_follow(Term *t, const unsigned char *p, size_t len) {
    emacs_env *e = t->e;
    emacs_value v[2] = { e->make_string(e, "follow", 6),
                         e->make_string(e, (const char *)p, (ptrdiff_t)len) };
    op_push(t, e->funcall(e, e->intern(e, "vector"), 2, v));
}

/* Single left-to-right pass over the accumulator that recognises BOTH kinds of
 * out-of-band sequence agentty interleaves in the pty stream:
 *
 *   APC grid frame   ESC _ G <binary> ESC \        -> apply_frame -> ops
 *   follow OSC 5379   ESC ] 5379 ; <json> (BEL|ST)  -> push_follow -> op
 *
 * Doing the OSC scan HERE means the whole chunk is walked once, in C, instead
 * of a second linear pass in Elisp (the old agentty-grid--maybe-follow).  A
 * sequence whose terminator has not arrived yet is left unconsumed and picked
 * up when the next chunk extends the accumulator. */
static const unsigned char OSC5379[] = { 0x1b, ']', '5','3','7','9', ';' };
#define OSC5379_LEN (sizeof OSC5379)

static void drain(Term *t) {
    size_t i = 0, consumed = 0;
    while (i < t->acc_len) {
        unsigned char c = t->acc[i];
        if (c != 0x1b) { ++i; continue; }              /* fast-forward to ESC */

        /* Need at least 2 bytes to know which sequence this ESC opens. */
        if (i + 1 >= t->acc_len) break;                /* partial: keep from ESC */
        unsigned char c1 = t->acc[i+1];

        if (c1 == '_') {                               /* APC grid frame? */
            if (i + 3 > t->acc_len) break;             /* need ESC _ G */
            if (t->acc[i+2] != 'G') { ++i; continue; } /* not ours */
            /* v2 wire: ESC _ G  <u32 payload_len LE>  <payload>  ESC \ .  The
             * frame is LENGTH-PREFIXED, so binary payload bytes (even 0x1b
             * 0x5c) can never be mistaken for the terminator.  Read the length,
             * wait until the whole payload + terminator has arrived, then apply
             * exactly that slice. */
            if (i + 7 > t->acc_len) break;             /* need ESC _ G + u32 len */
            uint32_t plen = (uint32_t)t->acc[i+3]        |
                            (uint32_t)t->acc[i+4] << 8   |
                            (uint32_t)t->acc[i+5] << 16  |
                            (uint32_t)t->acc[i+6] << 24;
            size_t pstart = i + 7;
            size_t term   = pstart + plen;
            if (term + 2 > t->acc_len) break;          /* payload/terminator not all here */
            /* trailing ESC \ is a sanity check; if absent the stream is
             * desynced — skip this ESC and resync rather than trust plen. */
            if (!(t->acc[term] == 0x1b && t->acc[term+1] == '\\')) { ++i; continue; }
            apply_frame(t, t->acc + pstart, plen);     /* whole payload, exact length */
            i = term + 2; consumed = i;
            continue;
        }

        if (c1 == ']') {                               /* OSC?  match 5379 intro */
            if (i + OSC5379_LEN > t->acc_len) break;   /* partial intro: keep it */
            if (memcmp(t->acc + i, OSC5379, OSC5379_LEN) != 0) { ++i; continue; }
            size_t ps = i + OSC5379_LEN, j = ps, term = 0, tlen = 0;
            while (j < t->acc_len) {
                if (t->acc[j] == 0x07) { term = j; tlen = 1; break; }         /* BEL */
                if (t->acc[j]==0x1b && j+1 < t->acc_len && t->acc[j+1]=='\\') {
                    term = j; tlen = 2; break;                                /* ST  */
                }
                ++j;
            }
            if (!term) break;                          /* terminator not yet seen: keep from ESC */
            push_follow(t, t->acc + ps, term - ps);
            i = term + tlen; consumed = i;
            continue;
        }

        ++i;                                           /* some other ESC seq */
    }
    if (consumed) { memmove(t->acc, t->acc + consumed, t->acc_len - consumed);
                    t->acc_len -= consumed; }

    /* Resync guard: if the accumulator has grown past a sane frame/OSC size
     * without a single complete sequence, a malformed or never-terminated
     * intro is stuck at the front and we'd rescan it every chunk forever.
     * Drop everything up to the LAST ESC so a fresh sequence can still land. */
    if (t->acc_len > (1u << 20)) {                     /* 1 MiB ceiling */
        size_t last_esc = 0, k = t->acc_len;
        while (k-- > 0) { if (t->acc[k] == 0x1b) { last_esc = k; break; } }
        if (last_esc) { memmove(t->acc, t->acc + last_esc, t->acc_len - last_esc);
                        t->acc_len -= last_esc; }
        else t->acc_len = 0;
    }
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
        /* copy_string_contents writes `len` bytes = nb + 1 (a trailing NUL),
         * so we must reserve nb + 1, not nb, or the NUL lands one byte past
         * the buffer whenever acc_len + nb == acc_cap exactly. */
        if (t->acc_len + nb + 1 > t->acc_cap) {
            size_t cap = t->acc_cap ? t->acc_cap : 16384;
            while (cap < t->acc_len + nb + 1) cap *= 2;
            unsigned char *na = realloc(t->acc, cap);
            if (!na) return Qnil;                 /* OOM: keep old acc intact */
            t->acc = na; t->acc_cap = cap;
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
