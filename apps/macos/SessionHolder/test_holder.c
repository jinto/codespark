// The holder as a process: real ptys, real signals. argv[1] is the built holder.
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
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
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <util.h>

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
static void test_responsible(void) {
  pid_t (*responsible)(pid_t) = (pid_t (*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"); if (!responsible) { CHECK(0, "cannot ask macOS"); return; }
  Relay *r = OPEN("tcc", "sleep 30"); pid_t shell = shell_of("tcc"); struct proc_bsdinfo info = {0}; proc_pidinfo(shell, PROC_PIDTBSDINFO, 0, &info, sizeof info); pid_t parent = (pid_t)info.pbi_ppid;
  CHECK(responsible(shell) == parent, "responsible %d, holder %d", responsible(shell), parent); drop(r); nap(.2); CHECK(responsible(shell) == parent, "changed after the app went: %d", responsible(shell)); end("tcc");
}
static void test_answers_while_alone(void) {
  Relay *r = OPEN("ask", "stty raw -echo; echo READY; sleep 1; printf '\\033[c'; dd bs=1 count=4 2>/dev/null | od -An -tx1; sleep 30"); CHECK(WITHIN(5, shows(r, "READY")), "not ready"); drop(r); nap(3);
  r = start(holder, "ask", true, NULL); CHECK(WITHIN(3, shows(r, "1b  5b  3f")), "nobody answered: %s", r->out); end("ask"); drop(r);
}
static void test_ends_a_shell_that_ignores_hangup(void) {
  Relay *r = OPEN("deaf", "trap '' HUP; echo \"pid:$$:\"; while :; do sleep 1; done"); CHECK(WITHIN(5, shows(r, "pid:")), "not ready"); pid_t shell = shell_of("deaf"); int fd = control("deaf"); (void)!write(fd, "E", 1); double t = now(); CHECK(WITHIN(8, !exists("deaf")), "never ends"); CHECK(now() - t > 1, "no patience"); CHECK(WITHIN(2, gone(shell)), "left running with nobody to reach it"); close(fd); drop(r);
}
static void test_questions_without_end(void) {
  Relay *r = OPEN("nosy", "stty raw -echo; echo READY; while :; do printf '\\033[c\\033[c\\033[c\\033[c\\033[c\\033[c\\033[c\\033[c'; done"); CHECK(WITHIN(5, shows(r, "READY")), "not ready");
  struct proc_bsdinfo info = {0}; proc_pidinfo(shell_of("nosy"), PROC_PIDTBSDINFO, 0, &info, sizeof info); drop(r); struct rusage_info_v4 a, b; nap(1); proc_pid_rusage((int)info.pbi_ppid, RUSAGE_INFO_V4, (void *)&a); nap(2.5); proc_pid_rusage((int)info.pbi_ppid, RUSAGE_INFO_V4, (void *)&b);
  double grew = ((double)b.ri_phys_footprint - (double)a.ri_phys_footprint) / 1048576; CHECK(grew < 8, "%.0f MB more in 2.5s", grew); end("nosy");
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

int main(int argc, char **argv) {
  if (argc < 2) return 2; holder = argv[1]; setvbuf(stdout, NULL, _IONBF, 0); signal(SIGPIPE, SIG_IGN);
  struct { const char *n; void (*f)(void); } t[] = {
#define T(f) {#f, test_##f}
    T(survives), T(exit), T(exits_at_once), T(background_job), T(many_at_once), T(big_paste), T(paste_into_echo), T(screen_that_does_not_read), T(other_version), T(attach_only), T(environment), T(responsible), T(answers_while_alone), T(ends_a_shell_that_ignores_hangup), T(questions_without_end), T(unwanted), T(bad_arguments), T(login_shell)};
  int count = sizeof t / sizeof *t, total = 0; pid_t pids[64]; double t0 = now();
  for (int i = 0; i < count; i++) if (!(pids[i] = fork())) { // side by side, each in its own directory
    name = t[i].n; snprintf(dir, sizeof dir, "/tmp/cshold.%d.%d", getppid(), i); double s = now(); if (argc < 3 || !strcmp(argv[2], name)) { t[i].f(); if (!failures) printf("ok %s %.1fs\n", name, now() - s); } rmdir(dir); _exit(failures ? 1 : 0); }
  for (int i = 0; i < count; i++) { int s; waitpid(pids[i], &s, 0); if (s) { total++; if (WIFSIGNALED(s)) printf("FAIL %s crashed: signal %d\n", t[i].n, WTERMSIG(s)); } }
  printf("holder: %d of %d failed, %.1fs\n", total, count, now() - t0); return total != 0;
}
