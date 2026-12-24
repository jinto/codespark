// Spike: one process per tab that owns the pty, so the shell outlives the app.
//   holder run <sock> cmd...     start (daemonizes)
//   holder attach <sock> [flags] relay this tty; flags: r=replay tail m=modes w=winch  (default mw)
//   holder pid <sock>            print the shell pid
// Wire: client hello = 'A' flags rows cols (u16 BE) | 'P'. Then client frames: 'i' len16 bytes | 'w' rows cols.
// Holder -> client is the raw pty stream.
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

// --- tail ring
static char *tail; static size_t cap = 1 << 20, total;
static void keep(const char *b, size_t n) { for (size_t i = 0; i < n; i++) tail[total++ % cap] = b[i]; }

// --- sticky mode tracker: the one-time setup a program never re-sends
static signed char mode[10000];            // DEC private: 1 set, -1 reset, 0 untouched
static int kitty[2][32], depth[2], keypad, otherKeys = -1, cursorStyle = -1;
static int st; static char seq[64]; static int sl;
static int alt(void) { return mode[1049] == 1 || mode[1047] == 1 || mode[47] == 1; }
static void csi(char f) {
  seq[sl] = 0;
  char p = seq[0]; int a = alt();
  if (p == '?' && (f == 'h' || f == 'l') && !strchr(seq, '$'))
    for (char *s = strtok(seq + 1, ";"); s; s = strtok(NULL, ";")) { int m = atoi(s); if (m > 0 && m < 10000) mode[m] = f == 'h' ? 1 : -1; }
  else if (p == '>' && f == 'u') { if (depth[a] < 31) kitty[a][++depth[a]] = atoi(seq + 1); }
  else if (p == '<' && f == 'u') { int n = atoi(seq + 1); depth[a] -= n ? n : 1; if (depth[a] < 0) depth[a] = 0; }
  else if (p == '=' && f == 'u') {
    int v = atoi(seq + 1), how = 1; char *s = strchr(seq, ';'); if (s) how = atoi(s + 1);
    int *k = &kitty[a][depth[a]]; *k = how == 2 ? *k | v : how == 3 ? *k & ~v : v;
  }
  else if (p == '>' && f == 'm') { int r, v = 0; if (sscanf(seq + 1, "%d;%d", &r, &v) >= 1 && r == 4) otherKeys = v; else if (sl == 1) otherKeys = 0; }
  else if (f == 'q' && sl && seq[sl - 1] == ' ') cursorStyle = atoi(seq);
}
static void track(const char *b, size_t n) {
  for (size_t i = 0; i < n; i++) {
    unsigned char c = b[i];
    switch (st) {
    case 0: if (c == 27) st = 1; break;
    case 1:
      st = 0;
      if (c == '[') { st = 2; sl = 0; }
      else if (c == ']' || c == 'P' || c == '_' || c == '^') st = 3;
      else if (c == '=' || c == '>') keypad = c == '=';
      else if (c == 'c') { memset(mode, 0, sizeof mode); memset(kitty, 0, sizeof kitty); depth[0] = depth[1] = keypad = 0; otherKeys = cursorStyle = -1; }
      break;
    case 2:
      if (c >= 0x40 && c <= 0x7e) { csi(c); st = 0; }
      else if (c == 27) st = 1;
      else if (sl < 63) seq[sl++] = c;
      break;
    case 3: if (c == 7) st = 0; else if (c == 27) st = 4; break;   // string body: never parsed as modes
    case 4: st = c == '\\' ? 0 : 3; break;
    }
  }
}
static void sendModes(int fd) {
  static char o[65536]; int n = 0;
#define P(...) n += snprintf(o + n, sizeof o - n, __VA_ARGS__)
  int a = alt();
  P("\e[<99u");                                             // a replayed tail may have pushed already
  for (int i = 0; i <= depth[0]; i++) if (kitty[0][i]) P(i ? "\e[>%du" : "\e[=%du", kitty[0][i]);
  static const int alts[] = {47, 1047, 1049};
  for (int i = 0; i < 3; i++) if (mode[alts[i]] == 1) P("\e[?%dh", alts[i]);
  if (a) for (int i = 0; i <= depth[1]; i++) if (kitty[1][i]) P(i ? "\e[>%du" : "\e[=%du", kitty[1][i]);
  for (int m = 1; m < 10000 && n < 60000; m++)
    if (mode[m] && m != 47 && m != 1047 && m != 1049 && m != 1048 && m != 2026) P("\e[?%d%c", m, mode[m] > 0 ? 'h' : 'l');
  if (keypad) P("\e=");
  if (otherKeys > 0) P("\e[>4;%dm", otherKeys);
  if (cursorStyle >= 0) P("\e[%d q", cursorStyle);
  writeAll(fd, o, n);
}

static int isQuery(const char *q, int n) {     // q = whole escape sequence
  char f = q[n - 1];
  if (q[1] == '[') return f == 'c' || f == 'n' || (n == 4 && !memcmp(q, "\e[?u", 4)) || (f == 'p' && q[n - 2] == '$') ||
                          (f == 'q' && q[2] == '>') || f == 't' || (n > 4 && f == 'm' && q[2] == '?') ||
                          ((f == 'h' || f == 'l') && (memmem(q, n, "1049", 4) || memmem(q, n, "1047", 4)));   // modes are sent separately
  if (q[1] == ']') return memmem(q, n, ";?", 2) != 0 || !memcmp(q, "\e]52", 4) || !memcmp(q, "\e]9;", 4) || !memcmp(q, "\e]777", 5);   // and never rewrite the clipboard
  return q[1] == 'P' || q[1] == '_';
}
static void replay(int fd) {
  size_t n = total < cap ? total : cap, s = (total - n) % cap, w = 0, i = 0;
  char *in = malloc(n + 1), *out = malloc(n + 1);
  for (size_t k = 0; k < n; k++) in[k] = tail[(s + k) % cap];
  if (total > cap) { while (i < n && in[i++] != '\n'); if (i == n) i = 0; }              // cut tail: start on a line, not inside a sequence
  while (i < n) {
    size_t e = i + 1;
    if (in[i] == 27 && e < n) {
      char k = in[e++];
      if (k == '[') { while (e < n && !(in[e] >= 0x40 && in[e] <= 0x7e)) e++; if (e < n) e++; }
      else if (strchr("]P_^X", k)) while (e < n) { char c = in[e++]; if (c == 7 && k == ']') break; if (c == 27 && e < n && in[e] == '\\') { e++; break; } }
      if (isQuery(in + i, e - i)) { i = e; continue; }
    }
    memcpy(out + w, in + i, e - i); w += e - i; i = e;
  }
  writeAll(fd, out, w); free(in); free(out);
}

static void size(int pty, int r, int c) { struct winsize w = {r, c, 0, 0}; ioctl(pty, TIOCSWINSZ, &w); }

static int run(const char *path, char **cmd) {
  struct sockaddr_un a = addr(path);
  if (getenv("HOLD_TAIL")) cap = strtoul(getenv("HOLD_TAIL"), 0, 10);
  if (!cap || !(tail = malloc(cap))) die("tail");
  // A live holder must never lose its socket to a second one.
  int probe = socket(AF_UNIX, SOCK_STREAM, 0);
  if (connect(probe, (void *)&a, sizeof a) == 0) { fprintf(stderr, "already running\n"); return 1; }
  close(probe); unlink(path);
  int ls = socket(AF_UNIX, SOCK_STREAM, 0);
  umask(077);
  if (bind(ls, (void *)&a, sizeof a) || listen(ls, 4)) die("bind");
  signal(SIGHUP, SIG_IGN); signal(SIGPIPE, SIG_IGN);
  int pty; struct winsize ws = {24, 80, 0, 0};
  fcntl(ls, F_SETFD, FD_CLOEXEC);
  pid_t child = forkpty(&pty, NULL, NULL, &ws);
  if (child < 0) die("forkpty");
  if (!child) { signal(SIGHUP, SIG_DFL); signal(SIGPIPE, SIG_DFL); execvp(cmd[0], cmd); _exit(127); }
  int nul = open("/dev/null", O_RDWR); for (int i = 0; i < 3; i++) dup2(nul, i);
  fcntl(pty, F_SETFD, FD_CLOEXEC);

  int cl = -1; char buf[65536];
  for (;;) {
    struct pollfd f[3] = {{pty, POLLIN, 0}, {ls, POLLIN, 0}, {cl, POLLIN, 0}};
    if (poll(f, 3, -1) < 0) { if (errno == EINTR) continue; break; }
    if (f[0].revents) {
      ssize_t n = read(pty, buf, sizeof buf);
      if (n <= 0) break;                                   // shell and everything on its tty are gone
      for (ssize_t i = 0; i < n; i++) { int was = alt(); track(buf + i, 1); if (!was) keep(buf + i, 1); }
      if (cl >= 0 && writeAll(cl, buf, n)) { close(cl); cl = -1; continue; }
    }
    if (cl >= 0 && f[2].revents) {
      unsigned char h[5]; int bad = readAll(cl, h, 1);
      if (!bad && h[0] == 'i') {
        bad = readAll(cl, h + 1, 2); int n = h[1] << 8 | h[2];
        // ponytail: blocking write; a program that stops reading stdin during a huge paste stalls the holder. Queue it in the real one.
        if (!bad) { bad = readAll(cl, buf, n); if (!bad) writeAll(pty, buf, n); }
      } else if (!bad && h[0] == 'w') { bad = readAll(cl, h + 1, 4); if (!bad) size(pty, h[1] << 8 | h[2], h[3] << 8 | h[4]); }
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
      if (h[1] & A) h[1] = alt() ? R | M | W : R | M;
      if (h[1] & R) replay(cl);
      if (h[1] & M) sendModes(cl);
      int r = h[2] << 8 | h[3], co = h[4] << 8 | h[5];
      if (h[1] & W) { size(pty, r > 1 ? r - 1 : r + 1, co); usleep(60000); }   // same size = no SIGWINCH
      size(pty, r, co);
    }
  }
  unlink(path);
  int s; waitpid(child, &s, 0);
  return 0;
}

static struct termios saved; static volatile sig_atomic_t resized;
static void restore(void) { tcsetattr(0, TCSANOW, &saved); }
static void onWinch(int s) { (void)s; resized = 1; }
static int attach(const char *path, const char *fl) {
  struct sockaddr_un a = addr(path); int s = socket(AF_UNIX, SOCK_STREAM, 0);
  if (connect(s, (void *)&a, sizeof a)) die("connect");
  if (tcgetattr(0, &saved) == 0) { struct termios t = saved; cfmakeraw(&t); tcsetattr(0, TCSANOW, &t); atexit(restore); }
  struct sigaction sa = {.sa_handler = onWinch}; sigaction(SIGWINCH, &sa, 0); signal(SIGPIPE, SIG_IGN);
  struct winsize w = {24, 80, 0, 0}; ioctl(0, TIOCGWINSZ, &w);
  unsigned char h[6] = {'A', 0, w.ws_row >> 8, w.ws_row, w.ws_col >> 8, w.ws_col};
  for (; *fl; fl++) h[1] |= *fl == 'r' ? R : *fl == 'm' ? M : *fl == 'w' ? W : *fl == 'a' ? A : 0;
  writeAll(s, h, 6);
  unsigned char buf[32768];
  for (;;) {
    if (resized) { resized = 0; ioctl(0, TIOCGWINSZ, &w); unsigned char z[5] = {'w', w.ws_row >> 8, w.ws_row, w.ws_col >> 8, w.ws_col}; writeAll(s, z, 5); }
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
