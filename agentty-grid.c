/* agentty-grid.c -- an Emacs dynamic module that runs agentty on a PTY and
 * paints its output natively, decoding agentty's binary "grid protocol"
 * (maya render/grid_emit) instead of parsing ANSI.  This REPLACES vterm for
 * the agent panel: no terminal emulator, no ANSI round trip -- agentty emits
 * cells, we paint cells.
 *
 * SPDX-License-Identifier: Apache-2.0
 * Copyright (C) 2025 Ayush Bhat
 *
 * Emacs side (see agentty-grid.el):
 *   (agentty-grid--spawn BUFFER PROGRAM ARGS CWD COLS ROWS) -> proc-handle int
 *   (agentty-grid--poll HANDLE)          drain the pty, apply frames, repaint
 *   (agentty-grid--send HANDLE STRING)    forward keystrokes to the pty
 *   (agentty-grid--resize HANDLE C R)     TIOCSWINSZ + repaint
 *   (agentty-grid--alive-p HANDLE)        child still running?
 *   (agentty-grid--kill HANDLE)
 *
 * The module owns the cell grid + a style-id -> Emacs-face cache; each poll it
 * decodes whatever frames arrived and rewrites the target buffer's text with
 * per-run face text-properties in one pass.
 */
#define _DEFAULT_SOURCE
#define _XOPEN_SOURCE 700
#include <emacs-module.h>

#include <errno.h>
#include <fcntl.h>
#include <pty.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

int plugin_is_GPL_compatible;

/* ------------------------------------------------------------------ model -- */

typedef struct {
    uint32_t ch;        /* codepoint (0 == space); for a wide glyph's trailing
                         * column this is 0 and width is 0 (continuation) */
    uint16_t style;     /* style id (index into the style cache) */
    uint8_t  width;     /* display columns: 1 normal, 2 wide lead, 0 trailing */
} Cell;

typedef struct {
    uint8_t  kind;      /* 0 default 1 named16 2 indexed256 3 rgb */
    uint8_t  a, b, c;   /* named/indexed: a=index; rgb: a,b,c */
} GColor;

typedef struct {
    int      valid;
    GColor   fg, bg;
    uint16_t attrs;     /* bit0 bold 1 dim 2 italic 3 underline 4 strike 5 inverse 6 conceal */
} StyleEntry;

#define MAX_STYLES 65536

typedef struct {
    pid_t    pid;
    int      fd;             /* master pty */
    int      cols, rows;
    Cell    *grid;           /* cols*rows, row-major */
    int      cur_row, cur_col, cur_vis;

    /* The STABLE viewport the host set (window body size, via F_new/F_resize).
     * agentty's grid frames report a fluctuating content_height (it uses a tall
     * inline canvas), so we clamp the reported live-region height to this to
     * stop the host's live region thrashing between sizes (which blanked and
     * dropped rows). */
    int      view_rows, view_cols;

    /* Per-row damage: dirty[y]!=0 means row y changed since last poll drain.
     * The Elisp painter rewrites only these rows -> no full-buffer resplat.
     * full_repaint forces every row (first frame / resize / clear). */
    unsigned char *dirty;    /* rows bytes */
    int      full_repaint;

    StyleEntry styles[MAX_STYLES];

    /* Scrollback: rows the app committed to history (COMMIT frames).  We store
     * each committed row as a copy of its Cells; poll() drains newly-committed
     * rows to the host, which appends them ABOVE the live viewport.  Styles are
     * global (style_id -> styles[]) so committed rows resolve at drain time. */
    Cell   *scroll;          /* scroll_len * cols cells, row-major */
    int     scroll_len;      /* committed rows held */
    int     scroll_cap;      /* capacity in rows */
    int     scroll_drained;  /* rows already handed to the host */

    /* incoming byte accumulator (frames can split across reads) */
    unsigned char *inbuf;
    size_t   inlen, incap;

    int      alive;
} Session;

/* A tiny handle registry so Elisp can pass an int and we resolve a Session*. */
#define MAX_SESSIONS 16
static Session *g_sessions[MAX_SESSIONS];

static int session_alloc(Session *s) {
    for (int i = 0; i < MAX_SESSIONS; ++i)
        if (!g_sessions[i]) { g_sessions[i] = s; return i; }
    return -1;
}
static Session *session_get(int h) {
    if (h < 0 || h >= MAX_SESSIONS) return NULL;
    return g_sessions[h];
}

static void grid_alloc(Session *s, int cols, int rows) {
    if (cols < 1) cols = 1;
    if (rows < 1) rows = 1;
    int cols_changed = (cols != s->cols);
    Cell *g = calloc((size_t)cols * rows, sizeof(Cell));
    for (int i = 0; i < cols * rows; ++i) { g[i].ch = ' '; g[i].width = 1; }
    free(s->grid);
    s->grid = g;
    free(s->dirty);
    s->dirty = calloc((size_t)rows, 1);
    s->cols = cols;
    s->rows = rows;
    s->full_repaint = 1;     /* new geometry -> host must repaint all rows */
    /* Scrollback rows are stored at the OLD column stride; a width change makes
     * the undrained ones unreadable.  Already-drained rows live in the host
     * buffer, so just drop the pending tail (reset the store). */
    if (cols_changed) {
        s->scroll_len = 0;
        s->scroll_drained = 0;
    }
}

/* Mark row y dirty (bounds-checked). */
static void mark_dirty(Session *s, int y) {
    if (s->dirty && y >= 0 && y < s->rows) s->dirty[y] = 1;
}

/* Display width of a codepoint in terminal columns: 0 (combining), 2 (wide/
 * fullwidth CJK + emoji), or 1.  Mirrors the wcwidth ranges maya uses so the
 * host's column model matches the emitter's exactly (a mismatch shifts every
 * cell after a wide glyph -> style/colour leak). */
static int cp_width(uint32_t c) {
    if (c == 0) return 0;
    if (c < 0x20 || (c >= 0x7f && c < 0xa0)) return 0;   /* control */
    /* zero-width: combining marks, ZWJ/ZWSP, variation selectors */
    if ((c >= 0x0300 && c <= 0x036f) ||
        (c >= 0x200b && c <= 0x200f) ||
        (c >= 0xfe00 && c <= 0xfe0f) ||
        (c >= 0x1ab0 && c <= 0x1aff) ||
        (c >= 0x1dc0 && c <= 0x1dff) ||
        c == 0x00ad) return 0;
    /* wide (East-Asian Wide/Fullwidth + common emoji blocks) */
    if ((c >= 0x1100 && c <= 0x115f) ||   /* Hangul Jamo */
        (c >= 0x2e80 && c <= 0x303e) ||   /* CJK radicals, Kangxi */
        (c >= 0x3041 && c <= 0x33ff) ||   /* Hiragana .. CJK symbols */
        (c >= 0x3400 && c <= 0x4dbf) ||   /* CJK Ext A */
        (c >= 0x4e00 && c <= 0x9fff) ||   /* CJK Unified */
        (c >= 0xa000 && c <= 0xa4cf) ||   /* Yi */
        (c >= 0xac00 && c <= 0xd7a3) ||   /* Hangul syllables */
        (c >= 0xf900 && c <= 0xfaff) ||   /* CJK compat */
        (c >= 0xfe30 && c <= 0xfe4f) ||   /* CJK compat forms */
        (c >= 0xff00 && c <= 0xff60) ||   /* fullwidth forms */
        (c >= 0xffe0 && c <= 0xffe6) ||
        (c >= 0x1f300 && c <= 0x1faff) ||  /* emoji + symbols */
        (c >= 0x20000 && c <= 0x3fffd))    /* CJK Ext B+ */
        return 2;
    return 1;
}

/* ------------------------------------------------------------- frame decode */

/* Little-endian readers over a buffer with bounds. */
typedef struct { const unsigned char *p; size_t n, i; int ok; } Rd;
static uint8_t  rd8 (Rd *r){ if(r->i>=r->n){r->ok=0;return 0;} return r->p[r->i++]; }
static uint16_t rd16(Rd *r){ uint16_t a=rd8(r); uint16_t b=rd8(r); return (uint16_t)(a|(b<<8)); }
static GColor   rdcolor(Rd *r){ GColor c={0,0,0,0}; c.kind=rd8(r);
    if(c.kind==1||c.kind==2) c.a=rd8(r);
    else if(c.kind==3){ c.a=rd8(r); c.b=rd8(r); c.c=rd8(r);} return c; }

/* Apply one decoded frame payload (between ESC _ G and ESC \) to the grid. */
static void apply_frame(Session *s, const unsigned char *payload, size_t len) {
    Rd r = { payload, len, 0, 1 };
    uint8_t ver   = rd8(&r); (void)ver;
    uint8_t type  = rd8(&r);
    uint8_t flags = rd8(&r);
    rd8(&r);                                   /* reserved */
    uint16_t cols = rd16(&r);
    uint16_t rows = rd16(&r);
    int16_t  base = (int16_t)rd16(&r);   /* signed: Commit uses -committed */

    /* COMMIT: `rows` header = the COMMIT COUNT (rows scrolling into history);
     * the runs carry those rows' content with base = -committed so run rows are
     * 0-based within this committed batch.  We decode them into `count` fresh
     * scrollback rows and append to the store.  agentty has ALREADY removed
     * these rows from the live viewport (the viewport starts after the
     * committed prefix), so there is NO shift and NO duplication here. */
    if (type == 6 /*COMMIT*/) {
        int count = rows;
        if (count <= 0 || cols < 1) return;
        /* grow the scrollback store by `count` rows */
        if (s->scroll_len + count > s->scroll_cap) {
            int nc = s->scroll_cap ? s->scroll_cap : 256;
            while (nc < s->scroll_len + count) nc *= 2;
            Cell *ns = realloc(s->scroll, (size_t)nc * cols * sizeof(Cell));
            if (!ns) return;
            s->scroll = ns; s->scroll_cap = nc;
        }
        Cell *dst = s->scroll + (size_t)s->scroll_len * cols;
        for (int i = 0; i < count * cols; ++i){ dst[i].ch=' '; dst[i].style=0; dst[i].width=1; }
        /* optional style table for this frame */
        if (flags & 1) {
            uint16_t nst = rd16(&r);
            for (int k = 0; k < nst && r.ok; ++k) {
                uint16_t id = rd16(&r);
                GColor fg = rdcolor(&r); GColor bg = rdcolor(&r);
                uint16_t attrs = rd16(&r);
                if (id < MAX_STYLES) {
                    s->styles[id].valid = 1;
                    s->styles[id].fg = fg; s->styles[id].bg = bg;
                    s->styles[id].attrs = attrs;
                }
            }
        }
        uint16_t nruns = rd16(&r);
        for (int k = 0; k < nruns && r.ok; ++k) {
            uint16_t row = rd16(&r);
            uint16_t col = rd16(&r);
            uint16_t rlen = rd16(&r);
            uint16_t style = rd16(&r);
            int y = base + row;            /* base = -committed -> 0-based batch */
            int x = col;
            for (int c = 0; c < rlen && r.ok; ++c) {
                uint32_t cp = 0;
                unsigned char lead = rd8(&r);
                int nb = (lead < 0x80) ? 1 : (lead < 0xE0) ? 2 : (lead < 0xF0) ? 3 : 4;
                if (nb == 1) cp = lead;
                else { cp = lead & (0xFF >> (nb + 1));
                       for (int b = 1; b < nb; ++b) cp = (cp << 6) | (rd8(&r) & 0x3F); }
                int wcw = cp_width(cp); if (wcw == 0) wcw = 1;
                if (y >= 0 && y < count && x >= 0 && x < cols) {
                    Cell *cell = &dst[y * cols + x];
                    cell->ch = cp ? cp : ' '; cell->style = style; cell->width = (uint8_t)wcw;
                    if (wcw == 2 && x + 1 < cols) {
                        Cell *t = &dst[y * cols + x + 1];
                        t->ch = 0; t->style = style; t->width = 0;
                    }
                }
                x += wcw;
            }
        }
        s->scroll_len += count;
        return;
    }

    /* Resize / Full / Diff all (re)establish dimensions.  Only reshape when the
     * WIDTH changes or the grid must GROW to hold this frame's rows.  agentty
     * alternates tall-canvas frames with short viewport frames; if we shrank
     * the grid on a short frame we'd realloc+CLEAR it and lose rows a later
     * frame doesn't re-send.  Keep the grid at least view_rows tall. */
    if (type == 2 /*RESIZE*/ || cols != s->cols || rows > s->rows) {
        if (cols >= 1 && rows >= 1) {
            int keep_rows = rows;
            if (s->view_rows > keep_rows) keep_rows = s->view_rows;
            if (keep_rows < s->rows) keep_rows = s->rows;   /* never shrink */
            if (cols != s->cols || keep_rows != s->rows)
                grid_alloc(s, cols, keep_rows);
        }
        if (type == 2) { s->full_repaint = 1; return; }
    }
    if (type == 4 /*CLEAR*/) {
        for (int i = 0; i < s->cols * s->rows; ++i){
            s->grid[i].ch=' '; s->grid[i].style=0; s->grid[i].width=1;
        }
        s->full_repaint = 1; return;
    }
    if (type == 5 /*BELL*/) { return; }

    /* Style table -> style cache (keyed by the emitter's style_id). */
    if (flags & 1) {
        uint16_t nst = rd16(&r);
        for (int k = 0; k < nst && r.ok; ++k) {
            uint16_t id = rd16(&r);
            GColor fg = rdcolor(&r);
            GColor bg = rdcolor(&r);
            uint16_t attrs = rd16(&r);
            if (id < MAX_STYLES) {
                s->styles[id].valid = 1;
                s->styles[id].fg = fg; s->styles[id].bg = bg;
                s->styles[id].attrs = attrs;
            }
        }
    }

    /* Cell runs.  `col` is a COLUMN; `len` counts CODEPOINTS.  A wide glyph is
     * one codepoint spanning 2 columns, so we advance x by the glyph's display
     * width (not 1) and mark the trailing column a continuation (width 0).
     * Getting this exactly right is what stops style/colour from leaking into
     * the cell after a wide glyph. */
    uint16_t nruns = rd16(&r);
    for (int k = 0; k < nruns && r.ok; ++k) {
        uint16_t row = rd16(&r);
        uint16_t col = rd16(&r);
        uint16_t rlen = rd16(&r);
        uint16_t style = rd16(&r);
        int y = base + row;
        int x = col;
        for (int c = 0; c < rlen && r.ok; ++c) {
            /* decode one UTF-8 codepoint */
            uint32_t cp = 0;
            unsigned char lead = rd8(&r);
            int nb = (lead < 0x80) ? 1 : (lead < 0xE0) ? 2 : (lead < 0xF0) ? 3 : 4;
            if (nb == 1) cp = lead;
            else {
                cp = lead & (0xFF >> (nb + 1));
                for (int b = 1; b < nb; ++b) cp = (cp << 6) | (rd8(&r) & 0x3F);
            }
            int wcw = cp_width(cp);
            if (wcw == 0) wcw = 1;               /* combining -> occupy 1 cell */
            if (y >= 0 && y < s->rows && x >= 0 && x < s->cols) {
                Cell *cell = &s->grid[y * s->cols + x];
                cell->ch = cp ? cp : ' ';
                cell->style = style;
                cell->width = (uint8_t)wcw;
                if (wcw == 2 && x + 1 < s->cols) {
                    /* a wide glyph's trailing column: blank continuation that
                     * carries the SAME style (so a bg fill doesn't break) */
                    Cell *t = &s->grid[y * s->cols + x + 1];
                    t->ch = 0; t->style = style; t->width = 0;
                } else if (wcw == 1 && x + 1 < s->cols) {
                    /* We just wrote a NARROW cell here.  If the next column is
                     * still flagged as a continuation from a wide glyph that
                     * used to live at x, that flag is now orphaned — clear it,
                     * else render_row would skip that column forever and the
                     * row would lose a cell on every frame. */
                    Cell *t = &s->grid[y * s->cols + x + 1];
                    if (t->width == 0) { t->width = 1; if (t->ch == 0) t->ch = ' '; }
                }
                mark_dirty(s, y);
            }
            x += wcw;
        }
    }

    if (flags & 2) {
        s->cur_row = rd16(&r);
        s->cur_col = rd16(&r);
        s->cur_vis = rd8(&r);
    }
}

/* Scan the accumulator for complete APC grid frames (ESC _ G ... ESC \) and
 * apply each; keep any trailing partial frame for the next poll.  Non-frame
 * bytes (rare -- raw-mode setup) are skipped. */
static void drain_frames(Session *s) {
    size_t i = 0;
    size_t last_consumed = 0;
    while (i + 3 <= s->inlen) {
        /* find ESC _ G */
        if (!(s->inbuf[i] == 0x1b && i + 2 < s->inlen &&
              s->inbuf[i+1] == '_' && s->inbuf[i+2] == 'G')) {
            ++i; continue;
        }
        /* find terminator ESC \ */
        size_t j = i + 3;
        int found = 0;
        for (; j + 1 < s->inlen; ++j) {
            if (s->inbuf[j] == 0x1b && s->inbuf[j+1] == '\\') { found = 1; break; }
        }
        if (!found) break;                     /* partial frame; wait for more */
        apply_frame(s, s->inbuf + i + 3, j - (i + 3));
        i = j + 2;
        last_consumed = i;
    }
    /* shift out consumed bytes */
    if (last_consumed > 0) {
        memmove(s->inbuf, s->inbuf + last_consumed, s->inlen - last_consumed);
        s->inlen -= last_consumed;
    }
    /* bound the buffer against a stuck partial */
    if (s->inlen > 8u * 1024 * 1024) s->inlen = 0;
}

/* -------------------------------------------------------------------- pty -- */

static int pty_read(Session *s) {
    unsigned char buf[65536];
    int any = 0;
    for (;;) {
        ssize_t n = read(s->fd, buf, sizeof(buf));
        if (n > 0) {
            if (s->inlen + (size_t)n > s->incap) {
                size_t cap = s->incap ? s->incap * 2 : 1 << 16;
                while (cap < s->inlen + (size_t)n) cap *= 2;
                s->inbuf = realloc(s->inbuf, cap);
                s->incap = cap;
            }
            memcpy(s->inbuf + s->inlen, buf, (size_t)n);
            s->inlen += (size_t)n;
            any = 1;
        } else if (n == 0) {
            s->alive = 0; break;               /* EOF: child exited */
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            s->alive = 0; break;
        }
    }
    /* reap if the child is gone */
    if (s->alive) {
        int status;
        pid_t r = waitpid(s->pid, &status, WNOHANG);
        if (r == s->pid) s->alive = 0;
    }
    /* Answer any DSR cursor-position query (ESC [ 6 n): agentty sends this at
     * startup (inline mouse anchor) and waits ~150ms for a reply.  A real
     * terminal answers ESC [ row ; col R; our dumb pty must too, else agentty
     * stalls that window every startup.  Report row 1, col 1 (the grid host
     * paints from the top). */
    if (s->alive && s->inlen >= 4) {
        for (size_t i = 0; i + 3 < s->inlen; ++i) {
            if (s->inbuf[i] == 0x1b && s->inbuf[i+1] == '[' &&
                s->inbuf[i+2] == '6' && s->inbuf[i+3] == 'n') {
                const char *cpr = "\x1b[1;1R";
                ssize_t w = write(s->fd, cpr, 6);
                (void)w;
                /* splice the query out so we don't answer it twice */
                memmove(s->inbuf + i, s->inbuf + i + 4, s->inlen - (i + 4));
                s->inlen -= 4;
                --i;
            }
        }
    }
    return any;
}

/* ------------------------------------------------------- emacs value glue -- */

static emacs_value Qnil, Qt;

static intmax_t extract_int(emacs_env *e, emacs_value v) {
    return e->extract_integer(e, v);
}

/* Copy an Emacs string's bytes into a fresh malloc'd buffer (caller frees).
 * copy_string_contents gives UTF-8 bytes for multibyte strings and raw bytes
 * for unibyte strings; either way that's what agentty wrote on the pty.
 * Sets *out_len to the byte count (excluding the NUL). */
static char *extract_str_raw(emacs_env *e, emacs_value v, size_t *out_len) {
    ptrdiff_t len = 0;
    if (!e->copy_string_contents(e, v, NULL, &len)) { *out_len = 0; return NULL; }
    char *buf = malloc((size_t)len);
    if (!buf) { *out_len = 0; return NULL; }
    if (!e->copy_string_contents(e, v, buf, &len)) { free(buf); *out_len = 0; return NULL; }
    *out_len = (len > 0) ? (size_t)(len - 1) : 0;   /* len includes the NUL */
    return buf;
}
static char *extract_str(emacs_env *e, emacs_value v, size_t *len_out) {
    ptrdiff_t len = 0;
    e->copy_string_contents(e, v, NULL, &len);
    char *buf = malloc((size_t)len);
    e->copy_string_contents(e, v, buf, &len);
    if (len_out) *len_out = (size_t)(len > 0 ? len - 1 : 0);   /* minus NUL */
    return buf;
}
static emacs_value make_str(emacs_env *e, const char *s, size_t n) {
    return e->make_string(e, s, (ptrdiff_t)n);
}

/* -------------------------------------------------------------- functions -- */

/* (agentty-grid--spawn PROGRAM ARGS-STRING CWD COLS ROWS) -> handle int */
static emacs_value F_spawn(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                           void *data) {
    (void)nargs; (void)data;
    size_t plen, alen, clen;
    char *program = extract_str(e, args[0], &plen);
    char *argstr  = extract_str(e, args[1], &alen);   /* space-joined extra args */
    char *cwd     = extract_str(e, args[2], &clen);
    int cols = (int)extract_int(e, args[3]);
    int rows = (int)extract_int(e, args[4]);
    if (cols < 1) cols = 80;
    if (rows < 1) rows = 24;

    Session *s = calloc(1, sizeof(Session));
    grid_alloc(s, cols, rows);
    s->cur_vis = 1;
    s->alive = 1;

    struct winsize ws = { (unsigned short)rows, (unsigned short)cols, 0, 0 };
    int master;
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) { free(program); free(argstr); free(cwd); free(s->grid); free(s->dirty); free(s->scroll); free(s);
                   return Qnil; }
    if (pid == 0) {
        /* child */
        if (clen > 0) { if (chdir(cwd) != 0) { /* ignore */ } }
        setenv("AGENTTY_HOST", "emacs", 1);
        setenv("TERM", "xterm-256color", 1);
        /* build argv: program + split argstr on spaces (simple; the Elisp side
         * pre-quotes nothing complex -- flags like --sandbox off -w /). */
        char *argv[64]; int ac = 0;
        argv[ac++] = program;
        char *tok = strtok(argstr, " ");
        while (tok && ac < 63) { argv[ac++] = tok; tok = strtok(NULL, " "); }
        argv[ac] = NULL;
        execvp(program, argv);
        _exit(127);
    }
    /* parent */
    free(program); free(argstr); free(cwd);
    fcntl(master, F_SETFL, O_NONBLOCK);
    s->pid = pid; s->fd = master;

    int h = session_alloc(s);
    if (h < 0) { close(master); free(s->grid); free(s->dirty); free(s->scroll); free(s); return Qnil; }
    return e->make_integer(e, h);
}

/* (agentty-grid--send HANDLE STRING) */
static emacs_value F_send(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                          void *data) {
    (void)nargs; (void)data;
    Session *s = session_get((int)extract_int(e, args[0]));
    if (!s || !s->alive) return Qnil;
    size_t n; char *str = extract_str(e, args[1], &n);
    ssize_t off = 0;
    while ((size_t)off < n) {
        ssize_t w = write(s->fd, str + off, n - off);
        if (w <= 0) { if (errno == EINTR) continue; break; }
        off += w;
    }
    free(str);
    return Qt;
}

/* (agentty-grid--resize HANDLE COLS ROWS) -- update the stable viewport size.
 * For a decoder session (fd=-1) Emacs does the real pty resize via
 * set-process-window-size; here we just record the new view dims so
 * poll_snapshot reports a stable live-region height. */
static emacs_value F_resize(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                            void *data) {
    (void)nargs; (void)data;
    Session *s = session_get((int)extract_int(e, args[0]));
    if (!s || !s->alive) return Qnil;
    int cols = (int)extract_int(e, args[1]);
    int rows = (int)extract_int(e, args[2]);
    if (cols < 1 || rows < 1) return Qnil;
    s->view_cols = cols;
    s->view_rows = rows;
    if (s->fd >= 0 && s->pid > 0) {   /* legacy pty-owning path */
        struct winsize ws = { (unsigned short)rows, (unsigned short)cols, 0, 0 };
        ioctl(s->fd, TIOCSWINSZ, &ws);
        kill(s->pid, SIGWINCH);
    }
    return Qt;
}

/* (agentty-grid--alive-p HANDLE) */
static emacs_value F_alive(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                           void *data) {
    (void)nargs; (void)data;
    Session *s = session_get((int)extract_int(e, args[0]));
    return (s && s->alive) ? Qt : Qnil;
}

/* (agentty-grid--kill HANDLE) */
static emacs_value F_kill(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                          void *data) {
    (void)nargs; (void)data;
    int h = (int)extract_int(e, args[0]);
    Session *s = session_get(h);
    if (!s) return Qnil;
    /* Only touch a real pty/child.  Decoder-only sessions (F_new) have
     * pid=-1/fd=-1 -- kill(-1) would signal our whole process group. */
    if (s->alive && s->pid > 0) { kill(s->pid, SIGKILL); waitpid(s->pid, NULL, 0); }
    if (s->fd >= 0) close(s->fd);
    free(s->inbuf); free(s->grid); free(s->dirty); free(s->scroll); free(s);
    g_sessions[h] = NULL;
    return Qt;
}

/* Serialize the grid as ONE propertized string the Elisp side inserts.  We
 * return a plist-ish flat vector: [ncols nrows cur-row cur-col cur-vis
 *   text  runs... ] where each run is (start end fg bg attrs).  To keep the
 * module simple we return the raw text plus a parallel per-cell style vector,
 * and let the thin Elisp painter apply faces.  That keeps ALL Emacs face
 * construction on the Lisp side (portable) while the hot decode stays in C. */
/* (agentty-grid--poll HANDLE) ->
 *     nil if nothing changed, else a vector:
 *       [COLS ROWS CUR-ROW CUR-COL CUR-VIS TEXT STYLES]
 *     TEXT  = the whole grid as rows joined by "\n" (cols chars each)
 *     STYLES= a string of the SAME length as TEXT, each byte/þ = a style ref;
 *             but style ids exceed 255, so STYLES is instead a vector of
 *             (POS . STYLE-PLIST) run descriptors: (BEG END FG BG ATTRS). */
static emacs_value color_to_lisp(emacs_env *e, GColor c) {
    /* return (KIND . VAL): 0->nil ; 1/2 -> index int ; 3 -> "#rrggbb" */
    switch (c.kind) {
        case 1: case 2: return e->make_integer(e, c.kind == 1 ? c.a : (256 + c.a));
        case 3: {
            char hex[8];
            snprintf(hex, sizeof(hex), "#%02x%02x%02x", c.a, c.b, c.c);
            return make_str(e, hex, strlen(hex));
        }
        default: return Qnil;
    }
}

/* Render one grid ROW (cells[0..cols)) into an Emacs [TEXT RUNS] pair, where
 * RUNS are row-local (BEG END FG BG ATTRS).  rowbuf must hold cols*4+4 bytes. */
/* Render one grid ROW into an Emacs [TEXT RUNS] pair.  RUNS are in CHARACTER
 * positions (one char per codepoint) to match Emacs's buffer model: a wide
 * glyph is one character that Emacs draws 2 columns wide, and its trailing
 * continuation cell (width 0) is skipped here.  rowbuf must hold cols*4+4. */
static void render_row(emacs_env *e, Session *s, const Cell *cells,
                       char *rowbuf, emacs_value *out_text, emacs_value *out_runs) {
    size_t tp = 0;
    int char_pos = 0, nruns = 0, x = 0;
    emacs_value runs[4096];
    /* A cell is a wide-glyph CONTINUATION only if the cell BEFORE it is a wide
     * lead (width==2).  Testing cells[x].width==0 alone is unsafe: a stale 0
     * left by an earlier wide glyph whose lead was later overwritten by a
     * normal char would make us skip that column forever, eating one cell off
     * the row every frame (the "row erases second by second" bug). */
#define AG_IS_CONT(i) ((i) > 0 && cells[(i) - 1].width == 2 && cells[(i)].width == 0)
    while (x < s->cols) {
        if (AG_IS_CONT(x)) { ++x; continue; }
        uint16_t st = cells[x].style;
        int beg = char_pos, rx = x;
        while (rx < s->cols) {
            if (AG_IS_CONT(rx)) { ++rx; continue; }
            if (cells[rx].style != st) break;
            uint32_t cp = cells[rx].ch;
            if (cp == 0) cp = ' ';
            if (cp < 0x80) rowbuf[tp++] = (char)cp;
            else if (cp < 0x800) { rowbuf[tp++]=(char)(0xC0|(cp>>6)); rowbuf[tp++]=(char)(0x80|(cp&0x3F)); }
            else if (cp < 0x10000){ rowbuf[tp++]=(char)(0xE0|(cp>>12)); rowbuf[tp++]=(char)(0x80|((cp>>6)&0x3F)); rowbuf[tp++]=(char)(0x80|(cp&0x3F)); }
            else { rowbuf[tp++]=(char)(0xF0|(cp>>18)); rowbuf[tp++]=(char)(0x80|((cp>>12)&0x3F)); rowbuf[tp++]=(char)(0x80|((cp>>6)&0x3F)); rowbuf[tp++]=(char)(0x80|(cp&0x3F)); }
            ++char_pos; ++rx;
        }
        int end = char_pos;
        StyleEntry *se = (st < MAX_STYLES) ? &s->styles[st] : NULL;
        if (se && se->valid && nruns < 4094) {
            emacs_value tuple[5] = {
                e->make_integer(e, beg), e->make_integer(e, end),
                color_to_lisp(e, se->fg), color_to_lisp(e, se->bg),
                e->make_integer(e, se->attrs),
            };
            runs[nruns++] = e->funcall(e, e->intern(e, "list"), 5, tuple);
        }
        x = rx;
    }
#undef AG_IS_CONT
    *out_text = make_str(e, rowbuf, tp);
    *out_runs = e->funcall(e, e->intern(e, "vector"), nruns, runs);
}

/* Build the incremental snapshot vector from the current decoder state.
 * Returns nil when there's nothing new (no dirty rows, no scrollback). */
static emacs_value poll_snapshot(emacs_env *e, Session *s) {
    /* Newly-committed scrollback rows to append above the live viewport. */
    int new_scroll = s->scroll_len - s->scroll_drained;

    /* Which live rows to emit: full_repaint -> all; else the dirty set. */
    int any = s->full_repaint;
    if (!any && s->dirty)
        for (int y = 0; y < s->rows; ++y) if (s->dirty[y]) { any = 1; break; }
    if (!any && new_scroll <= 0) return Qnil;

    const int full = s->full_repaint;
    size_t rowcap = (size_t)s->cols * 4 + 4;
    char *rowbuf = malloc(rowcap);

    /* --- scrollback rows drained this poll (each an [TEXT RUNS] pair) --- */
    emacs_value scroll_vec;
    if (new_scroll > 0) {
        emacs_value *sv = malloc(sizeof(emacs_value) * (size_t)new_scroll);
        for (int i = 0; i < new_scroll; ++i) {
            const Cell *row = s->scroll + (size_t)(s->scroll_drained + i) * s->cols;
            emacs_value text, rns;
            render_row(e, s, row, rowbuf, &text, &rns);
            emacs_value pair[2] = { text, rns };
            sv[i] = e->funcall(e, e->intern(e, "vector"), 2, pair);
        }
        scroll_vec = e->funcall(e, e->intern(e, "vector"), new_scroll, sv);
        free(sv);
        s->scroll_drained = s->scroll_len;
    } else {
        scroll_vec = e->funcall(e, e->intern(e, "vector"), 0, NULL);
    }

    /* --- live dirty rows (each an [ROWNUM TEXT RUNS] triple) --- */
    /* Emit only within the stable viewport; agentty's tall-canvas frames
     * (rows up to 500) would otherwise flood the host with rows it can't
     * show and that thrash the live region. */
    int emit_rows = (s->view_rows > 0 && s->view_rows < s->rows) ? s->view_rows : s->rows;
    emacs_value *rowvals = malloc(sizeof(emacs_value) * (size_t)emit_rows);
    int nrows = 0;
    for (int y = 0; y < emit_rows; ++y) {
        if (!full && !(s->dirty && s->dirty[y])) continue;
        emacs_value text, rns;
        render_row(e, s, s->grid + (size_t)y * s->cols, rowbuf, &text, &rns);
        emacs_value triple[3] = { e->make_integer(e, y), text, rns };
        rowvals[nrows++] = e->funcall(e, e->intern(e, "vector"), 3, triple);
    }

    free(rowbuf);

    if (s->dirty) memset(s->dirty, 0, (size_t)s->rows);
    s->full_repaint = 0;

    /* Stable live-region height = the viewport the host set, NOT the frame's
     * fluctuating content_height (agentty alternates 500-row canvas frames with
     * small viewport diffs; reporting those directly thrashed the host's live
     * region and dropped rows).  view_rows is fixed until the next resize. */
    int content_rows = (s->view_rows > 0) ? s->view_rows : s->rows;
    if (content_rows > s->rows) content_rows = s->rows;

    emacs_value rows_vec = e->funcall(e, e->intern(e, "vector"), nrows, rowvals);
    free(rowvals);

    emacs_value out[8] = {
        e->make_integer(e, s->cols),
        e->make_integer(e, content_rows),
        e->make_integer(e, s->cur_row),
        e->make_integer(e, s->cur_col),
        e->make_integer(e, s->cur_vis),
        full ? Qt : Qnil,
        rows_vec,
        scroll_vec,
    };
    return e->funcall(e, e->intern(e, "vector"), 8, out);
}

static emacs_value F_poll(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                          void *data) {
    (void)nargs; (void)data;
    Session *s = session_get((int)extract_int(e, args[0]));
    if (!s) return Qnil;
    pty_read(s);
    drain_frames(s);
    return poll_snapshot(e, s);
}

/* --------------------------------------------------------------- registry -- */

/* (agentty-grid--new COLS ROWS) -> handle
 * Create a DECODER-ONLY session: no pty, no child.  Emacs owns the process
 * (make-process) and feeds us bytes via F_feed.  This is the correct,
 * event-driven model — Emacs's process filter calls us exactly when agentty
 * produces output, so there is no polling timer to miss frames or die. */
static emacs_value F_new(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                         void *data) {
    (void)nargs; (void)data;
    int cols = (int)extract_int(e, args[0]);
    int rows = (int)extract_int(e, args[1]);
    if (cols < 1) cols = 80;
    if (rows < 1) rows = 24;
    Session *s = calloc(1, sizeof(Session));
    grid_alloc(s, cols, rows);
    s->view_cols = cols;      /* stable viewport = window body size */
    s->view_rows = rows;
    s->cur_vis = 1;
    s->alive   = 1;
    s->fd      = -1;      /* no pty; Emacs owns the process */
    s->pid     = -1;
    int h = session_alloc(s);
    if (h < 0) { free(s->grid); free(s->dirty); free(s->scroll); free(s); return Qnil; }
    return e->make_integer(e, h);
}

/* (agentty-grid--feed HANDLE BYTES) -> t
 * Append raw agentty output BYTES and decode complete grid frames.  Does NOT
 * build or clear the snapshot: dirty rows ACCUMULATE across many feeds so the
 * host can coalesce a burst of streaming frames into one drain+paint (that's
 * the streaming-lag win).  Call agentty-grid--drain to get the snapshot. */
static emacs_value F_feed(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                          void *data) {
    (void)nargs; (void)data;
    Session *s = session_get((int)extract_int(e, args[0]));
    if (!s) return Qnil;
    size_t n = 0;
    char *bytes = extract_str_raw(e, args[1], &n);
    if (bytes && n > 0) {
        if (s->inlen + n > s->incap) {
            size_t nc = s->incap ? s->incap : 8192;
            while (nc < s->inlen + n) nc *= 2;
            s->inbuf = realloc(s->inbuf, nc); s->incap = nc;
        }
        memcpy(s->inbuf + s->inlen, bytes, n);
        s->inlen += n;
    }
    free(bytes);
    drain_frames(s);
    return Qt;
}

/* (agentty-grid--drain HANDLE) -> snapshot vector or nil
 * Build the incremental snapshot from ALL dirty rows accumulated since the
 * last drain, and clear the damage.  This is where the paint work happens;
 * the host calls it at most once per coalesced repaint. */
static emacs_value F_drain(emacs_env *e, ptrdiff_t nargs, emacs_value *args,
                           void *data) {
    (void)nargs; (void)data;
    Session *s = session_get((int)extract_int(e, args[0]));
    if (!s) return Qnil;
    return poll_snapshot(e, s);
}

static void bind(emacs_env *e, const char *name, ptrdiff_t amin, ptrdiff_t amax,
                 emacs_value (*fn)(emacs_env*, ptrdiff_t, emacs_value*, void*),
                 const char *doc) {
    emacs_value f = e->make_function(e, amin, amax, fn, doc, NULL);
    emacs_value sym = e->intern(e, name);
    emacs_value fset = e->intern(e, "fset");
    emacs_value a[2] = { sym, f };
    e->funcall(e, fset, 2, a);
}

int emacs_module_init(struct emacs_runtime *rt) {
    emacs_env *e = rt->get_environment(rt);
    Qnil = e->make_global_ref(e, e->intern(e, "nil"));
    Qt   = e->make_global_ref(e, e->intern(e, "t"));

    bind(e, "agentty-grid--spawn",  5, 5, F_spawn,  "Spawn agentty on a pty (grid mode).");
    bind(e, "agentty-grid--poll",   1, 1, F_poll,   "Drain pty + return [cols rows crow ccol cvis text runs] or nil.");
    bind(e, "agentty-grid--send",   2, 2, F_send,   "Write STRING to the pty.");
    bind(e, "agentty-grid--resize", 3, 3, F_resize, "Resize the pty (cols rows).");
    bind(e, "agentty-grid--alive-p",1, 1, F_alive,  "Non-nil if the child is alive.");
    bind(e, "agentty-grid--kill",   1, 1, F_kill,   "Kill the child + free the session.");
    /* process-driven model: Emacs owns the process, feeds us bytes */
    bind(e, "agentty-grid--new",    2, 2, F_new,    "Create a decoder session (COLS ROWS), no pty.");
    bind(e, "agentty-grid--feed",   2, 2, F_feed,   "Feed raw bytes; decode frames (accumulate dirty).");
    bind(e, "agentty-grid--drain",  1, 1, F_drain,  "Return the accumulated snapshot vector or nil.");
    bind(e, "agentty-grid--free",   1, 1, F_kill,   "Free a decoder session (alias of kill).");

    emacs_value provide = e->intern(e, "provide");
    emacs_value feat = e->intern(e, "agentty-grid-module");
    e->funcall(e, provide, 1, &feat);
    return 0;
}
