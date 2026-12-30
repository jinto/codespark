// The `remote` command on a real pty. argv[1] is the built holder, which is also the
// server: a script stands in for ssh and runs `open --remote` in a folder of its own.
#include "remote.c"
#include <util.h>

static int failures; static const char *name, *holder; static char dir[64], far[80];
#define CHECK(ok, ...) do { if (!(ok)) { failures++; printf("FAIL %s (line %d): ", name, __LINE__); printf(__VA_ARGS__); putchar('\n'); } } while (0)
#define WITHIN(seconds, condition) ({ double end_ = now() + (seconds) * 6; bool ok_; while (!(ok_ = (condition)) && now() < end_) usleep(5000); ok_; })
static void nap(double s) { usleep((useconds_t)(s * 1e6)); }

typedef struct { pid_t pid; int fd; char out[1 << 18]; size_t n; } Tab;
static const char *in_dir(const char *file) { static char p[4][160]; static int i; i = (i + 1) % 4; snprintf(p[i], 160, "%s/%s", dir, file); return p[i]; }
static bool exists(const char *file) { struct stat s; return !stat(in_dir(file), &s); }
static void put(const char *file, const char *text) { FILE *f = fopen(in_dir(file), "w"); fputs(text, f); fclose(f); }
static const char *get(const char *file) { static char b[8192]; FILE *f = fopen(in_dir(file), "r"); size_t n = f ? fread(b, 1, sizeof b - 1, f) : 0; if (f) fclose(f); b[n] = 0; return b; }
static int number(const char *file) { return atoi(get(file)); }
static bool gone(pid_t pid) { if (pid <= 1) { CHECK(0, "no pid"); return true; } return kill(pid, 0) && errno == ESRCH; }

/// What stands in for ssh. Files in the test's folder steer it: `before` is sourced first.
static Tab *start(const char *flags, const char *shell) {
  char ssh[2048], command[4096]; Tab *t = calloc(1, sizeof *t);
  snprintf(ssh, sizeof ssh, "/bin/sh -c 'cd %s; echo \"$*\" >> asked; echo $$ > ssh; [ -e before ] && . ./before; CODESPARK_START=$(cat start) exec %s open --remote %s id' ssh \"$@\"", dir, holder, far);
  put("start", shell); snprintf(command, sizeof command, "%s", flags);
  struct winsize w = {.ws_row = 24, .ws_col = 100}; if ((t->pid = forkpty(&t->fd, NULL, NULL, &w)) < 0) { perror("forkpty"); _exit(1); }
  if (!t->pid) { const char *a[12] = {holder, "remote"}; int n = 2; for (char *f = strtok(command, " "); f; f = strtok(NULL, " ")) a[n++] = f; a[n++] = dir; a[n++] = "id"; a[n++] = ssh; a[n++] = "/bin/sh -c 'echo PLAIN; read x'"; a[n] = NULL; execv(holder, (char **)a); _exit(126); }
  fcntl(t->fd, F_SETFD, FD_CLOEXEC); fcntl(t->fd, F_SETFL, O_NONBLOCK); return t;
}
static void pump(Tab *t) { ssize_t n; while (t->n < sizeof t->out - 1 && (n = read(t->fd, t->out + t->n, sizeof t->out - 1 - t->n)) > 0) { for (ssize_t i = 0; i < n; i++) if (!t->out[t->n + (size_t)i]) t->out[t->n + (size_t)i] = '?'; t->n += (size_t)n; } t->out[t->n] = 0; }
static bool shows(Tab *t, const char *text) { pump(t); return strstr(t->out, text) != NULL; }
static void forget(Tab *t) { pump(t); t->n = 0; t->out[0] = 0; }
static void type(Tab *t, const char *text) { (void)!write(t->fd, text, strlen(text)); }
static bool closed(Tab *t) { pump(t); int s; if (t->pid && waitpid(t->pid, &s, WNOHANG) == t->pid) t->pid = 0; return !t->pid; }
static void hang_up(Tab *t) { close(t->fd); if (t->pid) { CHECK(WITHIN(1, waitpid(t->pid, NULL, WNOHANG) == t->pid), "remote outlived its terminal"); } free(t); }
static void break_link(void) { pid_t p = number("ssh"); if (p > 1) kill(p, SIGKILL); }
static void clean(void) { char c[400]; snprintf(c, sizeof c, "%s end %s id >/dev/null; rm -rf %s", holder, far, dir); (void)!system(c); }
static const char *reader(void) { static char s[400]; snprintf(s, sizeof s, "stty -echo; echo $$ > %s; echo READY; while read l; do echo \"got:$l\"; done", in_dir("shell")); return s; }

static void test_decisions(void) { // every line of the table in spec 4 that is ours to decide
  struct { Event event; bool known, live; Next next; const char *ended; } t[] = {
    {SHELL_ENDED, true, true, CLOSE, "ended"}, {SHELL_ENDED, true, false, CLOSE_ON_KEY, "ended"}, {SHELL_ENDED, false, false, CLOSE_ON_KEY, "ended"},
    {LINK_LOST, true, true, RETRY, NULL}, {LINK_LOST, true, false, RETRY, NULL}, {LINK_LOST, false, false, CLOSE_ON_KEY, "closed"},
    {TAKEN, true, true, WAIT_FOR_ENTER, NULL}, {TAKEN, true, false, WAIT_FOR_ENTER, NULL},
    {OTHER_MACHINE, true, false, WAIT_FOR_ENTER, NULL}, {OTHER_MACHINE, false, false, GO_PLAIN, "plain"},
    {FAILURE, true, false, WAIT_FOR_ENTER, NULL}, {FAILURE, false, false, GO_PLAIN, "plain"}};
  for (size_t i = 0; i < sizeof t / sizeof *t; i++) { Step s = decide(t[i].event, t[i].known, t[i].live); CHECK(s.next == t[i].next && (s.ended == t[i].ended || (s.ended && t[i].ended && !strcmp(s.ended, t[i].ended))), "row %zu", i); }
}
static void test_exit(void) {
  Tab *t = start("", "echo READY; read x; exit 255"); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); double s = now(); type(t, "\r"); CHECK(WITHIN(1, closed(t)), "stayed"); CHECK(now() - s < 3, "took %.1fs", now() - s); CHECK(!strcmp(get("id.ended"), "ended"), "said %s", get("id.ended")); hang_up(t);
}
static void test_break(void) {
  put("before", "echo startup noise; printf 'no newline'"); Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); CHECK(!shows(t, "noise"), "noise shown"); pid_t shell = number("shell");
  CHECK(!strstr(get("asked"), "BatchMode"), "the first connection may not ask: %s", get("asked"));
  for (int i = 0; i < 3; i++) { type(t, "\x1b[?1003h"); forget(t); break_link(); CHECK(WITHIN(1, shows(t, "Reconnecting")), "no word"); CHECK(shows(t, "\x1b[?1003l") && shows(t, "\x1b[=0;1u"), "modes left on"); CHECK(WITHIN(3, shows(t, "READY")), "not back: %s", t->out); type(t, "hi\r"); CHECK(WITHIN(1, shows(t, "got:")), "no input"); }
  CHECK(number("shell") == shell && !gone(shell), "another shell"); CHECK(strstr(get("asked"), "BatchMode=yes") && strstr(get("asked"), "ControlPath=none"), "asked %s", get("asked")); CHECK(!exists("id.ended"), "said %s", get("id.ended")); hang_up(t);
}
static void test_typing_while_away(void) {
  Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); put("before", "sleep 1"); break_link(); CHECK(WITHIN(1, shows(t, "Reconnecting")), "no word"); type(t, "LOST1\r"); forget(t); nap(.4); type(t, "LOST2\r"); CHECK(WITHIN(4, shows(t, "READY")), "not back"); type(t, "after\r"); CHECK(WITHIN(1, shows(t, "got:after")), "no input"); CHECK(!shows(t, "got:LOST"), "typed into the shell: %s", t->out); hang_up(t);
}
static void test_ended_while_away(void) {
  Tab *t = start("", "echo READY; sleep 1"); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); put("before", "sleep 2"); break_link(); CHECK(WITHIN(5, shows(t, "The shell ended")), "saw %s", t->out); CHECK(!closed(t), "closed unread"); CHECK(!strcmp(get("id.ended"), "ended"), "said %s", get("id.ended")); type(t, "x"); CHECK(WITHIN(1, closed(t)), "stayed"); hang_up(t);
}
static void test_slow_start(void) { // it has said it is ready and beats only once there is a shell: not a silent link
  put("before", "printf '\\n__CODESPARK_REMOTE__ ready\\n'; sleep 6; printf 'A\\000\\000\\000\\001\\001o\\000\\000\\000\\005READY'; sleep 1; printf 'E\\000\\000\\000\\000'; exit"); Tab *t = start("", ""); CHECK(WITHIN(2, shows(t, "READY")), "saw %s", t->out); CHECK(WITHIN(1, closed(t)), "stayed"); CHECK(!strcmp(get("id.ended"), "ended"), "said %s", get("id.ended")); hang_up(t);
}
static void test_new_tab_cannot_connect(void) {
  put("before", "echo \"ssh: Could not resolve hostname\" >&2; exit 255"); Tab *t = start("", "echo READY"); CHECK(WITHIN(2, shows(t, "Could not resolve") && shows(t, "Press any key")), "saw %s", t->out); CHECK(!closed(t), "closed unread"); CHECK(!strcmp(get("id.ended"), "closed"), "said %s", get("id.ended")); type(t, "x"); CHECK(WITHIN(1, closed(t)), "stayed"); hang_up(t);
}
static void test_new_tab_refused_in_words(void) {
  put("before", "echo This account is not available; exit 1"); Tab *t = start("", "echo READY"); CHECK(WITHIN(2, shows(t, "This account is not available")), "saw %s", t->out); hang_up(t);
}
static void test_reattach_waits_for_the_server(void) {
  Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); pid_t shell = number("shell"); hang_up(t); CHECK(!gone(shell), "died with the tab");
  put("before", "echo no route to host >&2; exit 255"); t = start("--reattach", "echo WRONG"); CHECK(WITHIN(3, shows(t, "Trying again") && shows(t, "no route to host")), "saw %s", t->out); nap(1); CHECK(!closed(t) && !exists("id.ended"), "gave up"); unlink(in_dir("before"));
  type(t, "\r"); CHECK(WITHIN(3, shows(t, "READY")), "not back: %s", t->out); CHECK(number("shell") == shell && !shows(t, "WRONG"), "another shell"); hang_up(t);
}
static void test_reattach_comes_back_by_itself(void) { // the owner's token is not ours yet
  Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); hang_up(t); put("before", "exit 255"); t = start("--reattach", ""); CHECK(WITHIN(3, shows(t, "Trying again")), "saw %s", t->out); unlink(in_dir("before")); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); hang_up(t);
}
static void test_server_restarted(void) {
  put("old", "\x1b[2JOLD SCREEN\r\n"); char flags[200]; snprintf(flags, sizeof flags, "--reattach --replay %s", in_dir("old")); Tab *t = start(flags, reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); CHECK(shows(t, "OLD SCREEN"), "saw %s", t->out); CHECK(!exists("old"), "the screen is left lying around"); CHECK(strchr(get("asked"), '\n') == strrchr(get("asked"), '\n'), "connected twice: %s", get("asked"));
  // And under a tab that is open: forget the shell without a word, as a reboot does.
  put("before", "sleep 1.5"); break_link(); CHECK(WITHIN(1, shows(t, "Reconnecting")), "no word"); char c[300]; snprintf(c, sizeof c, "%s end %s id >/dev/null; rm -f %s/*", holder, far, far); (void)!system(c); forget(t);
  CHECK(WITHIN(4, shows(t, "no longer has this shell") && shows(t, "READY")), "saw %s", t->out); CHECK(!strstr(t->out, "\x1b""c"), "the last screen was wiped"); type(t, "x\r"); CHECK(WITHIN(1, shows(t, "got:x")), "dead"); hang_up(t);
}
static void test_plain(void) {
  put("before", "echo \"__CODESPARK_REMOTE__ failed no space left\"; exit 0"); put("old", "OLD SCREEN\r\n"); char flags[200]; snprintf(flags, sizeof flags, "--replay %s", in_dir("old")); Tab *t = start(flags, "echo READY"); CHECK(WITHIN(2, shows(t, "PLAIN")), "saw %s", t->out); CHECK(shows(t, "no space left") && shows(t, "OLD SCREEN"), "saw %s", t->out); CHECK(!strcmp(get("id.ended"), "plain"), "said %s", get("id.ended")); struct termios m; tcgetattr(t->fd, &m); CHECK(m.c_lflag & ICANON, "left raw"); hang_up(t);
}
static void test_typing_before_it_turns_plain(void) {
  put("before", "sleep 1; echo \"__CODESPARK_REMOTE__ failed no space left\"; exit 0"); Tab *t = start("", "echo READY"); nap(.4); type(t, "rm important\r"); CHECK(WITHIN(3, shows(t, "PLAIN")), "saw %s", t->out); nap(.5); CHECK(!closed(t), "the plain command read what was typed before it"); hang_up(t);
}
static void test_interrupting_a_question(void) {
  put("before", "case \"$*\" in *BatchMode*) exit 255;; esac; printf 'password: ' > /dev/tty; read p < /dev/tty"); Tab *t = start("", reader()); CHECK(WITHIN(2, shows(t, "password: ")), "not asked"); type(t, "\x03"); CHECK(WITHIN(2, shows(t, "Cannot connect")), "saw %s", t->out); CHECK(!strcmp(get("id.ended"), "closed"), "said %s", get("id.ended")); hang_up(t);
}
static void test_other_machine(void) {
  Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); put("before", "echo; echo __CODESPARK_REMOTE__ machine; exit 0"); break_link(); CHECK(WITHIN(4, shows(t, "Another machine answers")), "saw %s", t->out); int asked = (int)strlen(get("asked")); nap(1); CHECK((int)strlen(get("asked")) == asked, "tries by itself"); unlink(in_dir("before")); forget(t); type(t, "\r"); CHECK(WITHIN(3, shows(t, "READY")), "Enter does nothing: %s", t->out); hang_up(t);
}
static void test_two_screens(void) {
  Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); Tab *u = start("--reattach", ""); CHECK(WITHIN(3, shows(u, "READY")), "saw %s", u->out); CHECK(WITHIN(1, shows(t, "on another screen")), "saw %s", t->out); forget(u); nap(1.5); CHECK(!shows(u, "another screen"), "they fight"); forget(t); type(t, "\r"); CHECK(WITHIN(3, shows(t, "READY")), "not brought back"); CHECK(WITHIN(1, shows(u, "on another screen")), "saw %s", u->out); hang_up(t); hang_up(u);
}
static void test_silent_link(void) { // built with SILENCE_SECONDS=4
  Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); nap(5); CHECK(!shows(t, "Connection lost"), "a quiet shell was taken for a dead link"); pid_t old = number("ssh"); forget(t); kill(old, SIGSTOP); CHECK(WITHIN(2, shows(t, "Connection lost")), "did not notice"); CHECK(WITHIN(2, shows(t, "READY")), "not back"); CHECK(WITHIN(1, gone(old)), "the dead ssh stays"); hang_up(t);
}
static void test_no_leftovers(void) {
  Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); pid_t ssh = number("ssh"); hang_up(t); CHECK(WITHIN(1, gone(ssh)), "ssh outlived the tab");
  put("before", "sleep 60"); t = start("--reattach", ""); CHECK(WITHIN(2, number("ssh") != ssh), "no ssh"); ssh = number("ssh"); hang_up(t); CHECK(WITHIN(1, gone(ssh)), "a connecting ssh outlived the tab");
  put("before", "exit 255"); t = start("--reattach", ""); CHECK(WITHIN(2, shows(t, "Trying again")), "saw %s", t->out); hang_up(t);
}
static void test_password(void) {
  put("before", "case \"$*\" in *BatchMode*) echo Permission denied >&2; exit 255;; esac; printf 'password: ' > /dev/tty; read p < /dev/tty; echo \"<$p>\" > password"); Tab *t = start("", reader()); CHECK(WITHIN(2, shows(t, "password: ")), "not asked"); type(t, "secret\r"); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); CHECK(!strcmp(get("password"), "<secret>\n"), "ssh got %s", get("password"));
  break_link(); CHECK(WITHIN(3, shows(t, "Permission denied")), "saw %s", t->out); unlink(in_dir("password")); forget(t); type(t, "\r"); CHECK(WITHIN(2, shows(t, "password: ")), "Enter does not ask"); type(t, "again\r"); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); CHECK(!strcmp(get("password"), "<again>\n"), "ssh got %s", get("password")); type(t, "x\r"); CHECK(WITHIN(1, shows(t, "got:x")), "dead"); CHECK(!shows(t, "got:again") && !shows(t, "got:secret"), "the password went to the shell"); hang_up(t);
}
static void test_ssh_talks_while_attached(void) {
  put("before", "(while [ ! -e go ]; do sleep .05; done; i=0; while [ $i -lt 4000 ]; do echo \"ssh chatter ssh chatter ssh chatter ssh chatter\"; i=$((i+1)); done; echo > chatted) >&2 &"); Tab *t = start("", reader()); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); put("go", ""); CHECK(WITHIN(3, exists("chatted")), "ssh is stuck"); type(t, "x\r"); CHECK(WITHIN(1, shows(t, "got:x")), "dead"); CHECK(!shows(t, "chatter"), "on the program's screen"); hang_up(t);
}
static void test_resize(void) {
  Tab *t = start("", "trap 'echo \"size:$(stty size)\"' WINCH; echo READY; while :; do sleep .1; done"); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); struct winsize w = {.ws_row = 31, .ws_col = 77}; ioctl(t->fd, TIOCSWINSZ, &w); CHECK(WITHIN(2, shows(t, "size:31 77")), "saw %s", t->out); hang_up(t);
}
static void test_big_paste(void) {
  Tab *t = start("", "stty raw -echo; echo READY; head -c 3000000 | wc -c; sleep 30"); CHECK(WITHIN(3, shows(t, "READY")), "saw %s", t->out); static char junk[65536]; memset(junk, 'x', sizeof junk); size_t sent = 0; double moved = now(); while (sent < 3000000 && now() - moved < 10) { size_t want = 3000000 - sent; ssize_t n = write(t->fd, junk, want < sizeof junk ? want : sizeof junk); if (n > 0) { sent += (size_t)n; moved = now(); } else usleep(1000); pump(t); } CHECK(WITHIN(10, shows(t, "3000000")), "sent %zu, saw %s", sent, t->out); hang_up(t);
}

int main(int argc, char **argv) {
  if (argc < 2) return 2; holder = argv[1]; setvbuf(stdout, NULL, _IONBF, 0); signal(SIGPIPE, SIG_IGN);
  struct { const char *n; void (*f)(void); } t[] = {
#define T(f) {#f, test_##f}
    T(decisions), T(exit), T(break), T(typing_while_away), T(ended_while_away), T(slow_start), T(new_tab_cannot_connect), T(new_tab_refused_in_words), T(reattach_waits_for_the_server), T(reattach_comes_back_by_itself), T(server_restarted), T(plain), T(typing_before_it_turns_plain), T(interrupting_a_question), T(other_machine), T(two_screens), T(silent_link), T(no_leftovers), T(password), T(ssh_talks_while_attached), T(resize), T(big_paste)};
  int count = sizeof t / sizeof *t, total = 0; pid_t pids[64]; double t0 = now();
  for (int i = 0; i < count; i++) if (!(pids[i] = fork())) { // side by side, each in its own directory
    name = t[i].n; snprintf(dir, sizeof dir, "/tmp/csremote.%d.%d", getppid(), i); snprintf(far, sizeof far, "%s/far", dir); mkdir(dir, 0700); double s = now(); if (argc < 3 || !strcmp(argv[2], name)) { t[i].f(); if (!failures) printf("ok %s %.1fs\n", name, now() - s); } clean(); _exit(failures ? 1 : 0); }
  for (int i = 0; i < count; i++) { int s; waitpid(pids[i], &s, 0); if (s) { total++; if (WIFSIGNALED(s)) printf("FAIL %s crashed: signal %d\n", t[i].n, WTERMSIG(s)); } }
  printf("remote: %d of %d failed, %.1fs\n", total, count, now() - t0); return total != 0;
}
