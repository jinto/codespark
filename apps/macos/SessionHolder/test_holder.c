// The holder as a process: real ptys, real signals. argv[1] is the built holder.
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#include <util.h>
#else
#include <pty.h>
#endif

static int failures; static const char *name; static const char *holder; static char dir[64];
#define CHECK(ok, ...) do { if (!(ok)) { failures++; printf("FAIL %s (line %d): ", name, __LINE__); printf(__VA_ARGS__); putchar('\n'); } } while (0)
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }
static void nap(double s) { usleep((useconds_t)(s * 1e6)); }
// Limits are for a quick machine. A CI runner with 18 of these starting at once took
// over 5 seconds to run the first shell; waiting longer costs nothing when it works.
enum { PATIENCE = 6 };
#define WITHIN(seconds, condition) ({ double end_ = now() + (seconds) * PATIENCE; bool ok_; while (!(ok_ = (condition)) && now() < end_) usleep(5000); ok_; })

typedef struct { pid_t pid; int fd; char out[1 << 16]; size_t n; } Relay;
static Relay *start(const char *exe, const char *id, bool attach_only, const char *script) {
  Relay *r = calloc(1, sizeof *r); struct winsize w = {.ws_row = 40, .ws_col = 120};
  for (int tries = 0; (r->pid = forkpty(&r->fd, NULL, NULL, &w)) < 0 && tries < 20; tries++) usleep(20000);   // see holder.c
  if (r->pid < 0) { perror("forkpty"); _exit(1); }   // -1 must never reach kill()
  if (!r->pid) {
    const char *a[10]; int n = 0; a[n++] = "-/not/the/path"; a[n++] = "open"; if (attach_only) a[n++] = "--attach-only"; a[n++] = dir; a[n++] = id;
    if (script) { a[n++] = "--"; a[n++] = "/bin/sh"; a[n++] = "-c"; a[n++] = script; }
    a[n] = NULL; execv(exe, (char **)a); _exit(126);
  }
  fcntl(r->fd, F_SETFD, FD_CLOEXEC); fcntl(r->fd, F_SETFL, O_NONBLOCK); return r;
}
#define OPEN(id, script) start(holder, id, false, script)
static bool pump(Relay *r) { ssize_t n = read(r->fd, r->out + r->n, sizeof r->out - 1 - r->n); if (n > 0) r->n += (size_t)n; r->out[r->n] = 0; if (r->n > sizeof r->out / 2) { memmove(r->out, r->out + r->n - 1000, 1001); r->n = 1000; } return n > 0; }
static bool shows(Relay *r, const char *text) { struct pollfd p = {.fd = r->fd, .events = POLLIN}; while (poll(&p, 1, 20) > 0 && pump(r)) if (strstr(r->out, text)) return true; while (pump(r)) if (strstr(r->out, text)) return true; return strstr(r->out, text) != NULL; }
static void type(Relay *r, const char *text) { (void)!write(r->fd, text, strlen(text)); }
// 0 and -1 mean "my group" and "everyone": no pid means stop, not signal.
static pid_t real(pid_t pid) { if (pid > 1) return pid; printf("FAIL %s: no pid to signal\n", name); _exit(1); }
static bool gone(pid_t pid) { return kill(real(pid), 0) && errno == ESRCH; }
static bool reaped(Relay *r) { pump(r); int s; return waitpid(r->pid, &s, WNOHANG) == r->pid; }
static void drop(Relay *r) { kill(real(r->pid), SIGKILL); waitpid(r->pid, NULL, 0); close(r->fd); free(r); }
static const char *path(const char *id) { static char p[128]; snprintf(p, sizeof p, "%s/%s", dir, id); return p; }
static bool exists(const char *id) { struct stat s; return !lstat(path(id), &s); }

static int dial(const char *id, uint8_t version, char kind, uint8_t *status) {
  struct sockaddr_un a = {.sun_family = AF_UNIX}; strcpy(a.sun_path, path(id)); int fd = -1;
  if (!WITHIN(5, (fd = socket(AF_UNIX, SOCK_STREAM, 0)) >= 0 && (connect(fd, (void *)&a, sizeof a) == 0 || (close(fd), false)))) return -1;
  uint8_t h[6] = {version, (uint8_t)kind, 0, 40, 0, 120}; (void)!write(fd, h, kind == 'S' ? 6 : 2);
  *status = 0; (void)!read(fd, status, 1); return fd;
}
static int control(const char *id) { uint8_t s; int fd = dial(id, 1, 'C', &s); CHECK(s == 1, "control refused: %d", s); return fd; }
static bool line(int fd, const char *format, int *value, double seconds) {
  char b[64]; size_t n = 0; double end = now() + seconds * PATIENCE;
  while (now() < end) { struct pollfd p = {.fd = fd, .events = POLLIN}; if (poll(&p, 1, 50) <= 0) continue; if (read(fd, b + n, 1) != 1) return false; if (b[n++] == '\n') { b[n] = 0; return sscanf(b, format, value) == 1; } if (n == 63) return false; }
  return false;
}
static pid_t shell_of(const char *id) { int fd = control(id), pid = 0; CHECK(line(fd, "ready %d", &pid, 5), "no ready"); close(fd); return pid; }
static void end(const char *id) { int fd = control(id); (void)!write(fd, "E", 1); int s; line(fd, "ready %d", &s, 1); line(fd, "exited %d", &s, 6); close(fd); WITHIN(2, !exists(id)); }

static void test_survives(void) {
  Relay *r = OPEN("live", "stty -echo; echo ONCE; while read l; do echo \"got:$l\"; done");
  CHECK(WITHIN(5, shows(r, "ONCE")), "no output: %s", r->out);
  pid_t shell = shell_of("live"); struct stat s;
  CHECK(!stat(path("live"), &s) && !(s.st_mode & 077), "socket mode %o", s.st_mode); CHECK(!stat(dir, &s) && (s.st_mode & 0777) == 0700, "directory mode %o", s.st_mode);
  drop(r); nap(.2); CHECK(!gone(shell), "the shell died with its relay");
  r = start(holder, "live", true, NULL); CHECK(WITHIN(3, shows(r, "ONCE")), "screen not restored: %s", r->out);
  CHECK(shell_of("live") == shell, "another shell"); type(r, "hello\r"); CHECK(WITHIN(3, shows(r, "got:hello")), "input lost");
  end("live"); CHECK(WITHIN(2, gone(shell)), "the shell outlived the end"); CHECK(WITHIN(3, reaped(r)), "the relay stayed"); CHECK(!exists("live") && !exists("live.lock"), "files left");
}
static void test_exit(void) {
  Relay *r = OPEN("exit", "read x; exit 7"); int fd = control("exit"), v = 0; CHECK(line(fd, "ready %d", &v, 5), "no ready");
  double t = now(); type(r, "\r"); CHECK(WITHIN(4, reaped(r)), "the relay stayed"); CHECK(now() - t < 1, "the tab took %.1fs to close", now() - t);
  CHECK(line(fd, "exited %d", &v, .01) && v == 7, "the tab closed before the app was told why: %d", v); CHECK(WITHIN(1, !exists("exit")), "socket left"); close(fd);
}
static void test_exits_at_once(void) {
  Relay *r = OPEN("fast", "echo BYE"); nap(1); int fd = control("fast"), v = -1;
  CHECK(line(fd, "ready %d", &v, 2), "no ready"); CHECK(line(fd, "exited %d", &v, 2) && v == 0, "a shell that ended before the app asked: %d", v);
  CHECK(WITHIN(3, reaped(r)) && strstr(r->out, "BYE"), "last words lost: %s", r->out); close(fd);
}
static void test_background_job(void) {
  Relay *r = OPEN("job", "trap '' HUP; sleep 30 & echo \"job:$!:\"; read x; exit 0"); CHECK(WITHIN(5, shows(r, "job:")), "no job"); nap(.1); pump(r);
  pid_t job = atoi(strstr(r->out, "job:") + 4); int fd = control("job"), v; line(fd, "ready %d", &v, 2); type(r, "\r");
  CHECK(line(fd, "exited %d", &v, 3), "a job holding the tty hides the exit"); CHECK(WITHIN(3, reaped(r)), "tab stays open"); close(fd); if (job > 1) kill(job, SIGKILL);
}
static void test_many_at_once(void) {
  char log[96], script[160]; snprintf(log, sizeof log, "%s.log", dir); snprintf(script, sizeof script, "echo $$ >> %s; while :; do sleep 1; done", log);
  Relay *r[20]; for (int i = 0; i < 20; i++) r[i] = OPEN("race", script);
  pid_t shell = shell_of("race"); nap(1.2);
  FILE *f = fopen(log, "r"); int n = 0, p; while (f && fscanf(f, "%d", &p) == 1) n++; if (f) fclose(f); unlink(log);
  CHECK(n == 1, "%d shells for one tab", n); CHECK(shell_of("race") == shell, "the shell changed"); end("race"); for (int i = 0; i < 20; i++) drop(r[i]);
}
static void test_big_paste(void) {
  Relay *r = OPEN("paste", "stty raw -echo; echo READY; sleep 2; head -c 3000000 | wc -c; sleep 30"); CHECK(WITHIN(5, shows(r, "READY")), "not ready");
  static char junk[65536]; memset(junk, 'x', sizeof junk); size_t sent = 0; double t = now(), moved = t, slowest = 0; bool asked = false;
  while (sent < 3000000 && now() - moved < 10) {   // stuck means no progress; a busy machine is only slow
    size_t want = 3000000 - sent; ssize_t n = write(r->fd, junk, want < sizeof junk ? want : sizeof junk); if (n > 0) { sent += (size_t)n; moved = now(); } else usleep(1000); pump(r);
    if (!asked && now() - t > .5) { asked = true; double q = now(); shell_of("paste"); slowest = now() - q; } }
  CHECK(slowest < 1.5, "a program not reading froze the holder for %.1fs", slowest); CHECK(WITHIN(20, shows(r, "3000000")), "paste lost: sent %zu, saw %s", sent, r->out); end("paste"); drop(r);
}
static void test_paste_into_echo(void) {
  Relay *r = OPEN("echo", "stty raw -echo; echo READY; exec cat"); CHECK(WITHIN(5, shows(r, "READY")), "not ready");
  static char junk[65536]; memset(junk, 'y', sizeof junk); size_t sent = 0, back = 0; double moved = now(); char b[65536];
  while (back < 4000000 && now() - moved < 10) { if (sent < 4000000) { size_t want = 4000000 - sent; ssize_t n = write(r->fd, junk, want < sizeof junk ? want : sizeof junk); if (n > 0) { sent += (size_t)n; moved = now(); } } ssize_t n = read(r->fd, b, sizeof b); if (n > 0) { back += (size_t)n; moved = now(); } }
  CHECK(back >= 4000000, "stuck: %zu in, %zu out", sent, back); end("echo"); drop(r);
}
static void test_screen_that_does_not_read(void) {
  Relay *r = OPEN("flood", "read x; head -c 20000000 /dev/zero | tr '\\0' z; echo DONE; read x"); shell_of("flood"); uint8_t s; int fd = dial("flood", 1, 'S', &s); CHECK(s == 1, "refused"); CHECK(WITHIN(2, reaped(r)), "the older screen stayed");
  (void)!write(fd, "i\0\1\r", 4); nap(1); double t = now(); shell_of("flood"); CHECK(now() - t < 1.5, "holder stuck behind a screen"); close(fd);
  Relay *q = start(holder, "flood", true, NULL); CHECK(WITHIN(40, shows(q, "DONE")), "output did not resume"); end("flood"); drop(q);
}
static void test_other_version(void) {
  Relay *r = OPEN("ver", "echo HERE; sleep 30"); pid_t shell = shell_of("ver"); uint8_t s; int fd = dial("ver", 9, 'S', &s); CHECK(s == 2, "status %d", s); close(fd);
  CHECK(!gone(shell) && !reaped(r), "a stranger hurt the session"); fd = dial("ver", 1, '?', &s); CHECK(s == 0, "nonsense accepted"); close(fd); CHECK(shell_of("ver") == shell, "gone"); end("ver"); drop(r);
}
static void test_attach_only(void) {
  Relay *r = start(holder, "none", true, NULL); CHECK(WITHIN(2, reaped(r)), "waits for nobody"); CHECK(!exists("none") && !exists("none.lock"), "started one anyway");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0); struct sockaddr_un a = {.sun_family = AF_UNIX}; strcpy(a.sun_path, path("stale")); bind(fd, (void *)&a, sizeof a); close(fd);
  r = start(holder, "stale", true, NULL); CHECK(WITHIN(2, reaped(r)), "waits on a dead socket"); r = OPEN("stale", "echo FRESH; sleep 30"); CHECK(WITHIN(5, shows(r, "FRESH")), "a dead socket blocks a new shell"); end("stale"); drop(r);
}
static void test_environment(void) {
  char app[128], command[512]; snprintf(app, sizeof app, "%s.app", dir); snprintf(command, sizeof command, "mkdir -p %s/Contents/MacOS %s/Contents/Resources/terminfo %s/Contents/Resources/ghostty && cp '%s' %s/Contents/MacOS/h", app, app, app, holder, app); CHECK(!system(command), "setup");
  char exe[160]; snprintf(exe, sizeof exe, "%s/Contents/MacOS/h", app); setenv("TERMINFO", "/old/bundle/terminfo", 1); mode_t old = umask(027);
  Relay *r = start(exe, "env", false, "echo \"[$TERMINFO][$GHOSTTY_RESOURCES_DIR][$(umask)][$PWD][$(stty size)]\"; ls /dev/fd | tr '\\n' ' '; echo ok; sleep 30"); umask(old);
  CHECK(WITHIN(5, shows(r, "ok\r\n")), "nothing: %s", r->out); char want[512], cwd[256], real[1024]; getcwd(cwd, sizeof cwd); realpath(app, real); snprintf(want, sizeof want, "[%s/Contents/Resources/terminfo][%s/Contents/Resources/ghostty][0027][%s][40 120]", real, real, cwd);
  CHECK(strstr(r->out, want), "\n  want %s\n  got  %s", want, r->out); CHECK(!strstr(r->out, " 5 "), "the shell inherited descriptors: %s", r->out); end("env"); drop(r); snprintf(command, sizeof command, "rm -r %s", app); (void)!system(command);
}
#ifdef __APPLE__
static pid_t parent_of(pid_t pid) { struct proc_bsdinfo info = {0}; proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info); return (pid_t)info.pbi_ppid; }
static double memory_of(pid_t pid) { struct rusage_info_v4 usage = {0}; proc_pid_rusage(pid, RUSAGE_INFO_V4, (void *)&usage); return (double)usage.ri_phys_footprint; }
static void test_responsible(void) {
  pid_t (*responsible)(pid_t) = (pid_t (*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"); if (!responsible) { CHECK(0, "cannot ask macOS"); return; }
  Relay *r = OPEN("tcc", "sleep 30"); pid_t shell = shell_of("tcc"); pid_t parent = parent_of(shell);
  CHECK(responsible(shell) == parent, "responsible %d, holder %d", responsible(shell), parent); drop(r); nap(.2); CHECK(responsible(shell) == parent, "changed after the app went: %d", responsible(shell)); end("tcc");
}
#else
static pid_t parent_of(pid_t pid) { char file[64]; int parent = 0; snprintf(file, sizeof file, "/proc/%d/stat", pid); FILE *f = fopen(file, "r"); if (f) { if (fscanf(f, "%*d (%*[^)]) %*c %d", &parent) != 1) parent = 0; fclose(f); } return parent; }
static double memory_of(pid_t pid) { char file[64]; long pages = 0; snprintf(file, sizeof file, "/proc/%d/statm", pid); FILE *f = fopen(file, "r"); if (f) { if (fscanf(f, "%*d %ld", &pages) != 1) pages = 0; fclose(f); } return (double)pages * (double)sysconf(_SC_PAGESIZE); }
static void test_responsible(void) {}   // only macOS has the idea
#endif
static void test_answers_while_alone(void) {
  Relay *r = OPEN("ask", "stty raw -echo; echo READY; sleep 1; printf '\\033[c'; dd bs=1 count=4 2>/dev/null | od -An -tx1 | tr -s ' '; sleep 30"); CHECK(WITHIN(5, shows(r, "READY")), "not ready"); drop(r); nap(3);
  r = start(holder, "ask", true, NULL); CHECK(WITHIN(3, shows(r, "1b 5b 3f")), "nobody answered: %s", r->out); end("ask"); drop(r);
}
static void test_ends_a_shell_that_ignores_hangup(void) {
  Relay *r = OPEN("deaf", "trap '' HUP; echo \"pid:$$:\"; while :; do sleep 1; done"); CHECK(WITHIN(5, shows(r, "pid:")), "not ready"); pid_t shell = shell_of("deaf"); int fd = control("deaf"); (void)!write(fd, "E", 1); double t = now(); CHECK(WITHIN(8, !exists("deaf")), "never ends"); CHECK(now() - t > 1, "no patience"); CHECK(WITHIN(2, gone(shell)), "left running with nobody to reach it"); close(fd); drop(r);
}
static void test_questions_without_end(void) {
  Relay *r = OPEN("nosy", "stty raw -echo; echo READY; while :; do printf '\\033[c\\033[c\\033[c\\033[c\\033[c\\033[c\\033[c\\033[c'; done"); CHECK(WITHIN(5, shows(r, "READY")), "not ready");
  pid_t keeper = parent_of(shell_of("nosy")); CHECK(keeper > 1, "no holder"); drop(r); nap(1); double before = memory_of(keeper); nap(2.5);
  double grew = (memory_of(keeper) - before) / 1048576; CHECK(grew < 8, "%.0f MB more in 2.5s", grew); end("nosy");
}
static void test_unwanted(void) { // built with START_SECONDS=8
  pid_t p = fork(); if (p < 0) _exit(1); if (!p) { execl(holder, holder, "hold", dir, "alone", (char *)NULL); _exit(126); } CHECK(WITHIN(5, exists("alone")), "did not start"); int s; CHECK(WITHIN(5, waitpid(p, &s, WNOHANG) == p), "waits forever"); CHECK(!exists("alone"), "socket left");
}
static void test_bad_arguments(void) {
  char wide[80]; snprintf(wide, sizeof wide, "%s-wide", dir); mkdir(wide, 0755); chmod(wide, 0755); const char *bad[][2] = {{dir, "../x"}, {dir, ""}, {dir, "a/b"}, {wide, "ok"}, {"/tmp/a-directory-name-long-enough-that-no-unix-socket-could-ever-be-bound-inside-it-because-of-the-limit-xx", "id"}};
  for (int i = 0; i < 5; i++) { pid_t p = fork(); if (p < 0) _exit(1); if (!p) { int n = open("/dev/null", O_RDWR); dup2(n, 1); dup2(n, 2); execl(holder, holder, "open", bad[i][0], bad[i][1], "--", "/usr/bin/true", (char *)NULL); _exit(126); } int s = 0; bool done = WITHIN(2, waitpid(p, &s, WNOHANG) == p); CHECK(done && WIFEXITED(s) && WEXITSTATUS(s) == 2, "case %d accepted: %d", i, WEXITSTATUS(s)); if (!done) { kill(p, SIGKILL); waitpid(p, NULL, 0); } } rmdir(wide); rmdir(bad[4][0]);
}
static void test_login_shell(void) {
  Relay *r = OPEN("login", NULL); CHECK(WITHIN(10, (type(r, "echo \"L:$0:$SHELL:\"\r"), nap(.3), shows(r, "L:-"))), "not a login shell: %s", r->out); end("login"); drop(r);
}

// MARK: - From another machine: `open --remote` on two pipes, as sshd runs it

typedef struct { pid_t pid; int in, out; size_t have; bool greeted; uint8_t buffer[1 << 21]; char type; uint8_t body[1 << 17]; size_t length; char text[1 << 16]; size_t shown; } Far;
static Far *far_start(const char *id, const char *script) {
  Far *f = calloc(1, sizeof *f); int in[2], out[2]; if (pipe(in) || pipe(out)) _exit(1);
  if (!(f->pid = fork())) {
    dup2(in[0], 0); dup2(out[1], 1); for (int i = 3; i < 64; i++) close(i);
    if (script) setenv("CODESPARK_START", script, 1); else unsetenv("CODESPARK_START");
    execl(holder, holder, "open", "--remote", dir, id, (char *)NULL); _exit(126);
  }
  close(in[0]); close(out[1]); f->in = in[1]; f->out = out[0]; fcntl(f->in, F_SETFD, FD_CLOEXEC); fcntl(f->out, F_SETFD, FD_CLOEXEC); fcntl(f->out, F_SETFL, O_NONBLOCK); return f;
}
static void far_send(Far *f, char type, const void *body, size_t length) { uint8_t head[5] = {(uint8_t)type, (uint8_t)(length >> 24), (uint8_t)(length >> 16), (uint8_t)(length >> 8), (uint8_t)length}; (void)!write(f->in, head, 5); if (length) (void)!write(f->in, body, length); }
static void far_hello(Far *f, uint8_t revision, char mode, char token, const char *screen) {
  static uint8_t h[70000]; size_t n = strlen(screen); h[0] = revision; h[1] = (uint8_t)mode; h[2] = 0; h[3] = 40; h[4] = 0; h[5] = 120; memset(h + 6, token, 16); memcpy(h + 22, screen, n); far_send(f, 'H', h, 22 + n);
}
/// The next frame, waiting for it. False on silence, or when the other end is gone (type 0).
static bool far_next(Far *f, double seconds) {
  double end = now() + seconds;
  for (;;) {
    if (!f->greeted) { uint8_t *newline; while ((newline = memchr(f->buffer, '\n', f->have))) { size_t n = (size_t)(newline - f->buffer) + 1; f->greeted = n > 1 && !strncmp((char *)f->buffer, "__CODESPARK_REMOTE__ ready\n", n); memmove(f->buffer, f->buffer + n, f->have -= n); if (f->greeted) break; } }
    if (f->greeted && f->have >= 5) {
      f->length = (size_t)f->buffer[1] << 24 | (size_t)f->buffer[2] << 16 | (size_t)f->buffer[3] << 8 | f->buffer[4];
      if (f->length > sizeof f->body) { CHECK(0, "a frame of %zu bytes", f->length); return false; }
      if (f->have >= 5 + f->length) { f->type = (char)f->buffer[0]; memcpy(f->body, f->buffer + 5, f->length); memmove(f->buffer, f->buffer + 5 + f->length, f->have -= 5 + f->length); return true; }
    }
    f->type = 0; double left = end - now(); if (left <= 0) return false;
    struct pollfd p = {.fd = f->out, .events = POLLIN}; if (poll(&p, 1, (int)(left * 1000) + 1) <= 0) continue;
    ssize_t n = read(f->out, f->buffer + f->have, sizeof f->buffer - f->have); if (n == 0) return false; if (n > 0) f->have += (size_t)n;
  }
}
static bool gone_quietly(Far *f) { struct pollfd p = {.fd = f->out, .events = POLLIN}; char byte; return poll(&p, 1, 0) > 0 && read(f->out, &byte, 0) == 0 && (p.revents & POLLHUP) && !(p.revents & POLLIN); }
/// Collects output until a frame that is neither output nor a heartbeat: its type, or 0.
static char far_until(Far *f, const char *text, double seconds) {
  double end = now() + seconds * PATIENCE;
  while (now() < end) {
    if (text && strstr(f->text, text)) return 'o';
    if (!far_next(f, end - now())) return 0;
    if (f->type == 'o') { if (f->shown + f->length >= sizeof f->text) f->shown = 0; memcpy(f->text + f->shown, f->body, f->length); f->shown += f->length; f->text[f->shown] = 0; }
    else if (f->type != 'h') return f->type;
  }
  return 0;
}
static bool far_shows(Far *f, const char *text) { return far_until(f, text, 4) == 'o'; }
static void far_drop(Far *f) { kill(real(f->pid), SIGKILL); waitpid(f->pid, NULL, 0); close(f->in); close(f->out); free(f); }
/// Opens, says hello and returns the answer: 'A', 'E', 'N', 'T', 'F', 'V'.
static Far *far_open(const char *id, char mode, char token, const char *script, const char *screen, char *answer) { Far *f = far_start(id, script); far_hello(f, 1, mode, token, screen); *answer = far_until(f, NULL, 5); return f; }
static char far_ask(const char *id, char mode, char token) { char answer; far_drop(far_open(id, mode, token, "sleep 30", "", &answer)); return answer; }
static int tool(const char *verb, const char *a, const char *b, char *said, size_t room) {
  int out[2], status; if (pipe(out)) _exit(1); pid_t p = fork(); if (!p) { dup2(out[1], 1); for (int i = 3; i < 64; i++) close(i); execl(holder, holder, verb, dir, a, b, (char *)NULL); _exit(126); }
  close(out[1]); size_t n = 0; ssize_t r; while (n < room - 1 && (r = read(out[0], said + n, room - 1 - n)) > 0) n += (size_t)r; said[n] = 0; close(out[0]); waitpid(p, &status, 0); return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
static bool far_end(const char *id) { char said[256]; return tool("end", id, NULL, said, sizeof said) == 0; }
static void tidy(void) { char command[128]; snprintf(command, sizeof command, "rm -rf '%s'", dir); (void)!system(command); }   // the notes that outlive a shell

static void test_remote_survives(void) {
  char a; Far *f = far_open("far", 'n', 'x', "stty -echo; echo \"[$(stty size)][${CODESPARK_START-gone}]\"; while read l; do echo \"got:$l\"; done", "\x1b[2JOLD SCREEN\r\n", &a);
  CHECK(a == 'A' && f->length == 1 && f->body[0] == 1, "not a new shell: %c", a); CHECK(far_shows(f, "[40 120][gone]"), "saw %s", f->text); CHECK(strstr(f->text, "OLD SCREEN"), "the old screen is not there");
  pid_t shell = shell_of("far"); far_drop(f); nap(.2); CHECK(!gone(shell), "died with its connection");
  f = far_open("far", 'r', 'x', NULL, "NOT THIS", &a); CHECK(a == 'A' && f->body[0] == 0, "answer %c", a); CHECK(far_shows(f, "gone]"), "screen not restored"); CHECK(strstr(f->text, "OLD SCREEN") && !strstr(f->text, "NOT THIS"), "saw %s", f->text);
  far_send(f, 'i', "hello\r", 6); CHECK(far_shows(f, "got:hello"), "input lost"); far_send(f, 'w', "\0\12\0\24", 4); CHECK(shell_of("far") == shell, "another shell");
  CHECK(far_end("far"), "end failed"); CHECK(WITHIN(2, gone(shell)), "outlived the end"); CHECK(far_until(f, NULL, 3) == 'E', "said %c", f->type); CHECK(exists("far.closed") && !exists("far") && !exists("far.lock"), "files"); far_drop(f);
  CHECK(far_ask("far", 'n', 'x') == 'E', "a closed tab got a new shell"); tidy();
}
static void test_remote_exit(void) {
  int codes[] = {0, 3, 255}; for (int i = 0; i < 3; i++) {
    char a, id[8], script[64]; snprintf(id, sizeof id, "x%d", i); snprintf(script, sizeof script, "read x; echo BYE; exit %d", codes[i]); Far *f = far_open(id, 'n', 'x', script, "", &a); CHECK(a == 'A', "answer %c", a);
    double t = now(); far_send(f, 'i', "\r", 1); CHECK(far_until(f, NULL, 4) == 'E', "exit %d said %c", codes[i], f->type); CHECK(now() - t < 1, "took %.1fs", now() - t); CHECK(strstr(f->text, "BYE"), "last words lost"); far_drop(f);
    CHECK(WITHIN(1, !exists(id)), "holder stayed"); CHECK(far_ask(id, 'r', 'x') == 'E' && far_ask(id, 'a', 'x') == 'E', "an ended shell is not remembered"); }
  char a; Far *f = far_open("while", 'n', 'x', "sleep 1", "", &a); far_drop(f); CHECK(WITHIN(4, exists("while.exited") && !exists("while")), "ended with nobody watching, and no note"); CHECK(far_ask("while", 'r', 'x') == 'E', "not remembered"); tidy();
}
static void test_remote_nobody_there(void) {
  CHECK(far_ask("none", 'a', 'x') == 'N' && far_ask("none", 'r', 'x') == 'N', "answer"); CHECK(!exists("none.lock"), "started one anyway");
  Far *f = far_start("none", NULL); far_hello(f, 9, 'n', 'x', ""); CHECK(far_until(f, NULL, 5) == 'V', "revision 9: %c", f->type); far_drop(f);
  int fd = open(path("shut.lock"), O_CREAT | O_RDWR, 0600); fchmod(fd, 0); close(fd); if (getuid()) { CHECK(far_ask("shut", 'r', 'x') == 'F', "could not ask, but claimed to know"); CHECK(!far_end("shut"), "claimed to have ended it"); } tidy();
}
static void test_remote_other_version(void) {
  char a; Far *f = far_open("ver", 'n', 'x', "sleep 30", "", &a); pid_t shell = shell_of("ver"); Far *g = far_start("ver", NULL); far_hello(g, 9, 'a', 'y', ""); CHECK(far_until(g, NULL, 5) == 'V', "said %c", g->type); CHECK(!gone(shell), "hurt"); far_drop(g); far_drop(f); far_end("ver"); tidy();
}
static void test_remote_owner(void) {
  char a; Far *f = far_open("own", 'n', 'x', "while read l; do echo \"got:$l\"; done", "", &a); Far *g = far_open("own", 'a', 'y', NULL, "", &a); CHECK(a == 'A', "a new screen may take it: %c", a);
  CHECK(far_until(f, NULL, 3) == 'T', "the older screen heard %c", f->type); CHECK(far_ask("own", 'r', 'x') == 'T', "and took it back by itself"); far_send(g, 'i', "still\r", 6); CHECK(far_shows(g, "got:still"), "the owner was disturbed"); far_drop(g);
  CHECK(far_ask("own", 'r', 'y') == 'A', "the owner could not return"); CHECK(far_ask("own", 'a', 'x') == 'A', "asked by the user"); far_drop(f); far_end("own"); tidy();
}
/// Lets time pass on a connection that is alive: beats as a client does. False if it was dropped.
static bool far_wait(Far *f, double seconds) { double end = now() + seconds, beat = 0; while (now() < end) { if (now() > beat) { far_send(f, 'h', NULL, 0); beat = now() + 1; } if (!far_next(f, .1) && f->type == 0 && gone_quietly(f)) return false; if (f->type && !strchr("oh", f->type)) return false; } return true; }
static int number_in(const char *id) { FILE *file = fopen(path(id), "r"); int n = 0; if (file) { if (fscanf(file, "%d", &n) != 1) n = 0; fclose(file); } return n; }
static void test_remote_silence(void) { // built with BEAT_SECONDS=1, SILENCE_SECONDS=4
  char a, script[256]; snprintf(script, sizeof script, "i=0; while :; do head -c 100000 /dev/zero | tr '\\0' z; i=$((i+1)); echo $i > %s; sleep .02; done", path("count"));
  Far *f = far_open("dead", 'n', 'x', script, "", &a); CHECK(a == 'A', "answer %c", a); nap(3); int stuck = number_in("count");   // nothing read, nothing said: a laptop with its lid shut
  CHECK(WITHIN(3, number_in("count") > stuck + 50), "the program stands still at %d", stuck); CHECK(WITHIN(2, waitpid(f->pid, NULL, WNOHANG) == f->pid), "its relay stays behind"); close(f->in); close(f->out); free(f);
  f = far_open("quiet", 'n', 'x', "echo HERE; sleep 60", "", &a); CHECK(far_wait(f, 7), "a quiet tab was dropped: %c", f->type); far_drop(f); far_end("dead"); far_end("quiet"); tidy();
}
static void test_remote_unread_paste(void) {
  char a; Far *f = far_open("paste", 'n', 'x', "stty raw -echo; echo READY; sleep 8; head -c 3000000 | wc -c; sleep 30", "", &a); CHECK(far_shows(f, "READY"), "not ready");
  static char junk[50000]; memset(junk, 'x', sizeof junk); pid_t writer = fork(); if (!writer) { for (int i = 0; i < 60; i++) far_send(f, 'i', junk, sizeof junk); for (;;) { far_send(f, 'h', NULL, 0); nap(1); } }
  double end = now() + 7; char other = 0; while (now() < end && !other) { if (far_next(f, .5)) { if (!strchr("oh", f->type)) other = f->type; } else if (gone_quietly(f)) other = '0'; }
  CHECK(!other, "dropped while the program was not reading: %c", other); CHECK(far_shows(f, "3000000"), "paste lost: %s", f->text); kill(real(writer), SIGKILL); waitpid(writer, NULL, 0); far_drop(f); far_end("paste"); tidy();
}
/// The link dies during a paste the program isn't reading, and it has much to say.
static void test_remote_silence_both_ways(void) {
  char a, script[256]; snprintf(script, sizeof script, "stty raw -echo; echo READY; sleep 2; i=0; while :; do head -c 100000 /dev/zero | tr '\\0' z; i=$((i+1)); echo $i > %s; sleep .02; done", path("count"));
  Far *f = far_open("both", 'n', 'x', script, "", &a); CHECK(far_shows(f, "READY"), "not ready"); static char junk[50000]; memset(junk, 'x', sizeof junk);
  pid_t writer = fork(); if (!writer) { for (;;) far_send(f, 'i', junk, sizeof junk); }
  nap(5); int stuck = number_in("count"); CHECK(WITHIN(3, number_in("count") > stuck + 50), "the program stands still at %d", stuck); kill(real(writer), SIGKILL); waitpid(writer, NULL, 0); far_drop(f); far_end("both"); tidy();
}
static void test_remote_end_races(void) {
  char script[200]; snprintf(script, sizeof script, "echo $$ > %s; sleep 60", path("pid"));
  for (int i = 0; i < 60; i++) {
    char a, id[8]; snprintf(id, sizeof id, "r%d", i); unlink(path("pid"));
    if (i % 3 == 0) { CHECK(far_end(id), "nothing to end is not a failure"); CHECK(far_ask(id, 'n', 'x') == 'E', "opened after its end"); }
    else if (i % 3 == 1) { Far *f = far_start(id, script); far_hello(f, 1, 'n', 'x', ""); usleep((useconds_t)(i * 1500)); CHECK(far_end(id), "end failed"); far_until(f, NULL, 1); far_drop(f); }
    else { Far *f = far_open(id, 'n', 'x', script, "", &a); CHECK(far_end(id), "end failed"); far_drop(f); }
    nap(.05); int pid = number_in("pid"); CHECK(!pid || gone(pid), "round %d: the shell outlived its end", i); char lock[16]; snprintf(lock, sizeof lock, "%s.lock", id); CHECK(WITHIN(1, !exists(lock)), "round %d: a holder is left", i); if (failures) break;
  } tidy();
}
static void test_remote_agent(void) {
  char a, target[128] = ""; setenv("SSH_AUTH_SOCK", "/tmp/first", 1); Far *f = far_open("agent", 'n', 'x', "echo \"<$SSH_AUTH_SOCK=$(readlink \"$SSH_AUTH_SOCK\")>\"; sleep 30", "", &a); char want[160]; snprintf(want, sizeof want, "<%s=/tmp/first>", path("agent.agent")); CHECK(far_shows(f, want), "saw %s", f->text);
  setenv("SSH_AUTH_SOCK", "/tmp/second", 1); Far *g = far_open("agent", 'a', 'y', NULL, "", &a); CHECK(WITHIN(1, readlink(path("agent.agent"), target, sizeof target - 1) > 0 && !strcmp(target, "/tmp/second")), "still %s", target);
  setenv("SSH_AUTH_SOCK", "/tmp/third", 1); CHECK(far_ask("agent", 'r', 'x') == 'T', "not refused"); CHECK(readlink(path("agent.agent"), target, sizeof target - 1) > 0 && !strcmp(target, "/tmp/second"), "a refused screen changed it: %s", target); unsetenv("SSH_AUTH_SOCK"); CHECK(far_ask("agent", 'a', 'z') == 'A' && !exists("agent.agent") && readlink(path("agent.agent"), target, sizeof target) < 0, "the agent of an earlier connection is left to one without"); far_drop(f); far_drop(g); far_end("agent"); CHECK(!exists("agent.agent"), "link left"); tidy();
}
static void test_remote_secrets(void) {
  char a; Far *f = far_open("hush", 'n', 'x', "echo READY; : SCRIPTWORD; sleep 30", "SCREENWORD\r\n", &a); CHECK(far_shows(f, "READY"), "not ready"); FILE *ps = popen("ps -axww -o command= 2>/dev/null || ps ax -o args=", "r"); char l[8192]; while (fgets(l, sizeof l, ps)) CHECK(!strstr(l, "SCRIPTWORD") && !strstr(l, "SCREENWORD"), "anyone can read %s", l); pclose(ps); far_drop(f); far_end("hush"); tidy();
}
static void test_remote_list(void) {
  char a, said[256]; Far *f = far_open("one", 'n', 'x', "sleep 30", "", &a), *g = far_open("two", 'n', 'x', "sleep 30", "", &a); CHECK(tool("list", NULL, NULL, said, sizeof said) == 0 && strstr(said, "one\n") && strstr(said, "two\n") && strlen(said) == 8, "said %s", said);
  double t = now(); CHECK(tool("end", "one", "two", said, sizeof said) == 0 && strstr(said, "one\n") && strstr(said, "two\n"), "said %s", said); CHECK(now() - t < 3, "took %.1fs", now() - t); CHECK(tool("list", NULL, NULL, said, sizeof said) == 0 && !*said, "still lists %s", said); far_drop(f); far_drop(g); tidy();
  char kept[80]; snprintf(kept, sizeof kept, "%s", dir); snprintf(dir, sizeof dir, "/nonexistent/x"); CHECK(far_ask("id", 'n', 'x') == 'F', "no reason given"); snprintf(dir, sizeof dir, "%s", kept);
}
static void test_remote_try(void) {
  char said[256]; CHECK(tool("try", NULL, NULL, said, sizeof said) == 0, "does not work here"); CHECK(rmdir(dir) == 0, "left something behind"); mkdir(dir, 0700);
  setenv("CODESPARK_FAILED", "no such folder", 1); char a; Far *f = far_open("cd", 'n', 'x', "sleep 30", "", &a); CHECK(a == 'F' && f->length == 14 && !memcmp(f->body, "no such folder", 14), "answer %c", a); far_drop(f); CHECK(tool("try", NULL, NULL, said, sizeof said) == 1, "said it works"); tidy(); unsetenv("CODESPARK_FAILED");
}
static void test_remote_old_notes(void) {
  far_end("old"); far_end("new"); struct timeval long_ago[2] = {{.tv_sec = time(NULL) - 31 * 86400}, {.tv_sec = time(NULL) - 31 * 86400}}; utimes(path("old.closed"), long_ago); CHECK(far_ask("other", 'a', 'x') == 'N', "answer"); CHECK(!exists("old.closed") && exists("new.closed"), "swept the wrong ones"); tidy();
}

int main(int argc, char **argv) {
  if (argc < 2) return 2; holder = argv[1]; setvbuf(stdout, NULL, _IONBF, 0); signal(SIGPIPE, SIG_IGN);
  struct { const char *n; void (*f)(void); } t[] = {
#define T(f) {#f, test_##f}
    T(survives), T(exit), T(exits_at_once), T(background_job), T(many_at_once), T(big_paste), T(paste_into_echo), T(screen_that_does_not_read), T(other_version), T(attach_only), T(environment), T(responsible), T(answers_while_alone), T(ends_a_shell_that_ignores_hangup), T(questions_without_end), T(unwanted), T(bad_arguments), T(login_shell),
    T(remote_survives), T(remote_exit), T(remote_nobody_there), T(remote_other_version), T(remote_owner), T(remote_silence), T(remote_silence_both_ways), T(remote_unread_paste), T(remote_end_races), T(remote_agent), T(remote_secrets), T(remote_list), T(remote_try), T(remote_old_notes)};
  int count = sizeof t / sizeof *t, total = 0; pid_t pids[64]; double t0 = now();
  for (int i = 0; i < count; i++) if (!(pids[i] = fork())) { // side by side, each in its own directory
    name = t[i].n; snprintf(dir, sizeof dir, "/tmp/cshold.%d.%d", getppid(), i); double s = now(); if (argc < 3 || !strcmp(argv[2], name)) { t[i].f(); if (!failures) printf("ok %s %.1fs\n", name, now() - s); } rmdir(dir); _exit(failures ? 1 : 0); }
  for (int i = 0; i < count; i++) { int s; waitpid(pids[i], &s, 0); if (s) { total++; if (WIFSIGNALED(s)) printf("FAIL %s crashed: signal %d\n", t[i].n, WTERMSIG(s)); } }
  printf("holder: %d of %d failed, %.1fs\n", total, count, now() - t0); return total != 0;
}
