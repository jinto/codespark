// Spike: one process per tab that owns the pty, so the shell outlives the app.
//   holder run <sock> cmd...     start (daemonizes)
//   holder attach <sock> [flags] relay this tty; flags: r=replay tail m=modes w=winch  (default mw)
//   holder pid <sock>            print the shell pid
// Wire: client hello = 'A' flags rows cols (u16 BE) | 'P'. Then client frames: 'i' len16 bytes | 'w' rows cols.
// Holder -> client is the raw pty stream.
#include <ghostty/vt.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
extern char **environ; extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *, int);
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <sys/time.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

enum { R = 1, M = 2, W = 4, A = 8 };   // A: holder picks - alt screen: modes+winch, else tail+modes
static void die(const char *m) { perror(m); exit(1); }

static struct sockaddr_un addr(const char *p) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  if (strlen(p) >= sizeof a.sun_path) { fprintf(stderr, "socket path too long\n"); exit(1); }
  strcpy(a.sun_path, p);
  return a;
}
static int writeAll(int fd, const void *b, size_t n) {
  const char *p = b;
  while (n) {
    ssize_t k = write(fd, p, n);
    if (k > 0) { p += k; n -= k; continue; }
    if (k < 0 && errno == EINTR) continue;
    if (k < 0 && errno == EAGAIN) { struct pollfd f = {fd, POLLOUT, 0}; if (poll(&f, 1, 2000) > 0) continue; }
    return -1;
  }
  return 0;
}
static int readAll(int fd, void *b, size_t n) {
  char *p = b;
  while (n) { ssize_t k = read(fd, p, n); if (k > 0) { p += k; n -= k; } else if (k < 0 && errno == EINTR) continue; else return -1; }
  return 0;
}

static GhosttyTerminal vt;
typedef struct { uint8_t *p; size_t n; } Buf;
static void add(Buf *b, const void *p, size_t n) { b->p = realloc(b->p, b->n + n + 1); memcpy(b->p + b->n, p, n); b->n += n; b->p[b->n] = 0; }
#define S(b, s) add(b, s, sizeof(s) - 1)
static void put(GhosttyTerminal t, const void *p, size_t n) { ghostty_terminal_vt_write(t, p, n); }
static GhosttyTerminal mk(void) { GhosttyTerminal t = NULL; if (ghostty_terminal_new(NULL, &t, 80, 24)) { puts("new failed"); exit(1); } size_t m = 10u << 20; if (ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &m)) die("limit"); m = 1 << 20; if (ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &m)) die("continuation"); return t; }
static Buf fmt(GhosttyTerminal t) {
  GhosttyFormatterTerminalOptions o = {.size = sizeof o, .emit = GHOSTTY_FORMATTER_FORMAT_VT, .unwrap = 1};
  o.extra = (GhosttyFormatterTerminalExtra){.size = sizeof o.extra, .modes = 1, .scrolling_region = 1, .tabstops = 0, .pwd = 1, .keyboard = 1,
    .screen = {.size = sizeof o.extra.screen, .cursor = 1, .style = 1, .hyperlink = 1, .protection = 1, .kitty_keyboard = 1, .charsets = 1}};
  GhosttyFormatter f; Buf b = {0}; uint8_t *p = NULL; size_t n = 0;
  if (ghostty_formatter_terminal_new(NULL, &f, t, o) || ghostty_formatter_format_alloc(f, NULL, &p, &n)) { puts("fmt failed"); exit(1); }
  add(&b, p ? p : (uint8_t *)"", n); ghostty_free(NULL, p, n); ghostty_formatter_free(f); return b;
}
static int alt(GhosttyTerminal t) { GhosttyTerminalScreen s = 0; ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &s); return s == GHOSTTY_TERMINAL_SCREEN_ALTERNATE; }
static GhosttyTerminal hidden(GhosttyTerminal t) {          // a copy that has left alt screen
  uint8_t *p; size_t n; GhosttySnapshotDecoder d; GhosttyTerminal c = NULL;
  if (ghostty_snapshot_encode_alloc(t, NULL, &p, &n) || ghostty_snapshot_decoder_new_buf(NULL, &d, p, n) || ghostty_snapshot_decoder_decode(d, &c)) { puts("snapshot failed"); exit(1); }
  ghostty_snapshot_decoder_free(d); ghostty_free(NULL, p, n); put(c, "\x18\x1b[?1049l", 9); return c;
}
static void strip(Buf *b, const char *s) { size_t k = strlen(s); for (uint8_t *q; (q = memmem(b->p, b->n, s, k));) { memmove(q, q + k, b->n - (q - b->p) - k); b->n -= k; } }
static Buf paint(GhosttyTerminal t) {
  Buf o = {0};
  if (alt(t)) { GhosttyTerminal h = hidden(t); o = fmt(h); ghostty_terminal_free(h); strip(&o, "\x1b[?2048h"); S(&o, "\x1b[?1049h\x1b[!p\x1b[H"); }
  Buf s = fmt(t); const char *no[] = {"\x1b[?2026h", "\x1b[?47h", "\x1b[?1047h", "\x1b[?1049h", "\x1b[?2048h"};
  for (int i = 0; i < 5; i++) strip(&s, no[i]);
  add(&o, s.p, s.n);
  GhosttyString ti = {0}; ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_TITLE, &ti);
  if (ti.len) { S(&o, "\x1b]2;"); for (size_t k = 0; k < ti.len; k++) if ((uint8_t)ti.ptr[k] >= 32 && ti.ptr[k] != 127) add(&o, ti.ptr + k, 1); S(&o, "\x1b\\"); }
  size_t cn = 0; ghostty_terminal_continuation_buf(t, NULL, 0, &cn);
  if (cn) { uint8_t *c = malloc(cn); if (!ghostty_terminal_continuation_buf(t, c, cn, &cn)) add(&o, c, cn); free(c); }
  return o;
}

static void size(int pty, int r, int c) { struct winsize w = {r, c, 0, 0}; ioctl(pty, TIOCSWINSZ, &w); }

static int pty = -1, cl = -1;
// Nobody on screen to answer: the holder's own terminal does, or a program started meanwhile waits for its timeout.
static void answer(GhosttyTerminal t, void *u, const uint8_t *d, size_t n) { (void)t; (void)u; if (cl < 0 && pty >= 0) writeAll(pty, d, n); }
static int run(const char *path, char **cmd) {
  struct sockaddr_un a = addr(path);
  vt = mk(); ghostty_terminal_set(vt, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)answer);
  // A live holder must never lose its socket to a second one.
  int probe = socket(AF_UNIX, SOCK_STREAM, 0);
  if (connect(probe, (void *)&a, sizeof a) == 0) { fprintf(stderr, "already running\n"); return 1; }
  close(probe); unlink(path);
  int ls = socket(AF_UNIX, SOCK_STREAM, 0);
  umask(077);
  if (bind(ls, (void *)&a, sizeof a) || listen(ls, 4)) die("bind");
  signal(SIGHUP, SIG_IGN); signal(SIGPIPE, SIG_IGN);
  fcntl(ls, F_SETFD, FD_CLOEXEC); pid_t child = 0;
  int nul = open("/dev/null", O_RDWR); for (int i = 0; i < 3; i++) dup2(nul, i);
  char buf[65536];
  for (;;) {
    struct pollfd f[3] = {{pty, POLLIN, 0}, {ls, POLLIN, 0}, {cl, POLLIN, 0}};
    if (poll(f, 3, child ? -1 : 10000) <= 0) { if (child && errno == EINTR) continue; break; }
    if (f[0].revents) {
      ssize_t n = read(pty, buf, sizeof buf);
      if (n <= 0) break;                                   // shell and everything on its tty are gone
      put(vt, buf, n);
      if (cl >= 0 && writeAll(cl, buf, n)) { close(cl); cl = -1; continue; }
    }
    if (cl >= 0 && f[2].revents) {
      unsigned char h[5]; int bad = readAll(cl, h, 1);
      if (!bad && h[0] == 'i') {
        bad = readAll(cl, h + 1, 2); int n = h[1] << 8 | h[2];
        // ponytail: blocking write; a program that stops reading stdin during a huge paste stalls the holder. Queue it in the real one.
        if (!bad) { bad = readAll(cl, buf, n); if (!bad) writeAll(pty, buf, n); }
      } else if (!bad && h[0] == 'w') { bad = readAll(cl, h + 1, 4); if (!bad) { ghostty_terminal_resize(vt, h[3] << 8 | h[4], h[1] << 8 | h[2], 0, 0); size(pty, h[1] << 8 | h[2], h[3] << 8 | h[4]); } }
      else bad = 1;
      if (bad) { close(cl); cl = -1; }
    }
    if (f[1].revents) {
      int c = accept(ls, 0, 0); unsigned char h[6];
      if (c < 0) continue;
      struct timeval tv = {1, 0}; setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
      fcntl(c, F_SETFD, FD_CLOEXEC);
      if (readAll(c, h, 1)) { close(c); continue; }
      if (h[0] == 'P') { int n = snprintf(buf, 64, "%d\n", child); writeAll(c, buf, n); close(c); continue; }
      if (h[0] == 'I') { ssize_t n = read(c, buf, sizeof buf); if (n > 0) writeAll(pty, buf, n); close(c); continue; }   // test hook
      if (h[0] != 'A' || readAll(c, h + 1, 5)) { close(c); continue; }
      if (cl >= 0) close(cl);                              // newest attach wins
      cl = c;
      int r = h[2] << 8 | h[3], co = h[4] << 8 | h[5];
      ghostty_terminal_resize(vt, co, r, 0, 0);
      { static int seen; if (seen++) writeAll(cl, "\x1b[H\x1b[2J\x1b[3J", 11); Buf o = paint(vt); writeAll(cl, o.p, o.n); free(o.p); }   // login(1)'s banner, not ours
      if (!child) {                                        // the shell starts with someone watching, at the real size
        struct winsize ws = {r, co, 0, 0}; child = forkpty(&pty, NULL, NULL, &ws);
        if (child < 0) die("forkpty");
        if (!child) { signal(SIGHUP, SIG_DFL); signal(SIGPIPE, SIG_DFL); umask(022); execvp(cmd[0], cmd); _exit(127); }
        fcntl(pty, F_SETFD, FD_CLOEXEC);
      } else size(pty, r, co);
    }
  }
  unlink(path);
  int s; if (child > 0) waitpid(child, &s, 0);
  return 0;
}

static struct termios saved; static volatile sig_atomic_t resized;
static void restore(void) { tcsetattr(0, TCSANOW, &saved); }
static void onWinch(int s) { (void)s; resized = 1; }
static void trace(const char *w, struct winsize *z) { const char *p = getenv("HOLD_TRACE"); if (!p) return; FILE *f = fopen(p, "a"); if (!f) return;
  struct timeval t; gettimeofday(&t, 0); fprintf(f, "%ld.%03d pid=%d %s %dx%d\n", t.tv_sec, (int)t.tv_usec / 1000, getpid(), w, z->ws_col, z->ws_row); fclose(f); }
static int attach(const char *path, const char *fl) {
  struct sockaddr_un a = addr(path); int s = socket(AF_UNIX, SOCK_STREAM, 0);
  if (connect(s, (void *)&a, sizeof a)) die("connect");
  if (tcgetattr(0, &saved) == 0) { struct termios t = saved; cfmakeraw(&t); tcsetattr(0, TCSANOW, &t); atexit(restore); }
  struct sigaction sa = {.sa_handler = onWinch}; sigaction(SIGWINCH, &sa, 0); signal(SIGPIPE, SIG_IGN);
  struct winsize w = {24, 80, 0, 0}; ioctl(0, TIOCGWINSZ, &w); trace("start", &w);
  unsigned char h[6] = {'A', 0, w.ws_row >> 8, w.ws_row, w.ws_col >> 8, w.ws_col};
  for (; *fl; fl++) h[1] |= *fl == 'r' ? R : *fl == 'm' ? M : *fl == 'w' ? W : *fl == 'a' ? A : 0;
  writeAll(s, h, 6);
  unsigned char buf[32768];
  for (;;) {
    if (resized) { resized = 0; ioctl(0, TIOCGWINSZ, &w); trace("winch", &w); unsigned char z[5] = {'w', w.ws_row >> 8, w.ws_row, w.ws_col >> 8, w.ws_col}; writeAll(s, z, 5); }
    struct pollfd f[2] = {{0, POLLIN, 0}, {s, POLLIN, 0}};
    if (poll(f, 2, -1) < 0) { if (errno == EINTR) continue; break; }
    if (f[1].revents) { ssize_t n = read(s, buf, sizeof buf); if (n <= 0) break; if (writeAll(1, buf, n)) break; }
    if (f[0].revents) { ssize_t n = read(0, buf + 3, sizeof buf - 3); if (n <= 0) break; buf[0] = 'i'; buf[1] = n >> 8; buf[2] = n; if (writeAll(s, buf, n + 3)) break; }
  }
  return 0;
}

int main(int c, char **v) {
  if (c >= 4 && !strcmp(v[1], "hold")) return run(v[2], v + 3);
  if (c >= 4 && !strcmp(v[1], "run")) {
    // One spawn, no double fork: macOS keys permissions to the pid that disclaimed, so that pid must be the one that stays.
    posix_spawnattr_t a; posix_spawnattr_init(&a); pid_t p; v[1] = "hold";
    posix_spawnattr_setflags(&a, POSIX_SPAWN_SETSID); responsibility_spawnattrs_setdisclaim(&a, 1);
    int e = posix_spawnp(&p, v[0], 0, &a, v, environ); if (e) { errno = e; die("spawn"); }
    return 0;
  }
  if (c >= 3 && !strcmp(v[1], "attach")) return attach(v[2], c > 3 ? v[3] : "mw");
  if (c == 3 && !strcmp(v[1], "pid")) {
    struct sockaddr_un a = addr(v[2]); int s = socket(AF_UNIX, SOCK_STREAM, 0); char b[64]; ssize_t n;
    if (connect(s, (void *)&a, sizeof a)) die("connect");
    writeAll(s, "P", 1); if ((n = read(s, b, 64)) > 0) writeAll(1, b, n); return n <= 0;
  }
  if (c == 4 && !strcmp(v[1], "type")) {
    struct sockaddr_un a = addr(v[2]); int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(s, (void *)&a, sizeof a)) die("connect");
    return writeAll(s, "I", 1) || writeAll(s, v[3], strlen(v[3]));
  }
  fprintf(stderr, "usage: holder run|attach|pid <sock> ...\n"); return 2;
}
