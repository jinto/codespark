// The Mac's end of a shell kept on a server. A tab's surface runs it:
//
//   remote [--reattach] [--replay <file>] <directory> <id> <ssh command> <plain command>
//
// It runs ssh, speaks to `open --remote` through it (wire.h), and connects again
// when the link breaks, so the tab and its last screen stay where they are.
//
// The commands are for /bin/sh. The first gets the options we add as "$@", and has
// to end up in `open --remote`. The second is the ordinary ssh tab, for a server
// that can't keep shells. --reattach: the shell should be there already.
//
// The app learns how it ended from <directory>/<id>.ended: "ended" the shell is
// over, "closed" there never was one, "plain" it became an ordinary ssh tab.
#include "wire.h"
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>

#ifndef RETRY_SECONDS
#define RETRY_SECONDS 1.0   // doubling up to thirty
#endif

typedef enum { LINK_LOST, SHELL_ENDED, TAKEN, OTHER_MACHINE, FAILURE } Event;
typedef enum { CLOSE, CLOSE_ON_KEY, RETRY, WAIT_FOR_ENTER, GO_PLAIN } Next;
typedef struct { Next next; const char *ended; } Step;

/// `known`: this tab has had its shell, now or in an earlier run of the app, so
/// it never gets another one unasked. `live`: it was on the screen until now.
static Step decide(Event event, bool known, bool live) {
  switch (event) {
    case SHELL_ENDED: return (Step){live ? CLOSE : CLOSE_ON_KEY, "ended"};
    case LINK_LOST: return known ? (Step){RETRY, NULL} : (Step){CLOSE_ON_KEY, "closed"};
    case TAKEN: return (Step){WAIT_FOR_ENTER, NULL};
    case OTHER_MACHINE: case FAILURE: break;
  }
  return known ? (Step){WAIT_FOR_ENTER, NULL} : (Step){GO_PLAIN, "plain"};
}

static struct {
  const char *directory, *id;
  uint8_t token[TOKEN];
  struct termios cooked;
  bool has_tty;
  char *old; size_t old_count;       // the screen from the app's last run, until a shell has it
  bool known, live;
  bool painted;                      // a holder's screen is on the surface
  bool told;                         // ssh's own words are on the surface already
  char said[600];                    // what ssh or the server gave as the reason
} tab;
static volatile sig_atomic_t ssh_pid;
static int size_pipe[2];

static void on_size(int signal) { (void)signal; int e = errno; (void)!write(size_pipe[1], "", 1); errno = e; }
static void on_end(int signal) { if (ssh_pid > 0) kill(ssh_pid, SIGTERM); _exit(128 + signal); }

static void say(const char *text) { write_all(1, text, strlen(text)); }
static void set_raw(bool raw) {
  struct termios mode = tab.cooked;
  if (raw) cfmakeraw(&mode);
  if (tab.has_tty) tcsetattr(0, TCSANOW, &mode);
}

static void tell_app(const char *how) {
  char path[1100], next[1200];
  snprintf(path, sizeof path, "%s/%s.ended", tab.directory, tab.id);
  snprintf(next, sizeof next, "%s.%d", path, (int)getpid());
  int fd = open(next, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  if (fd < 0) return;
  bool whole = write_all(fd, how, strlen(how));
  close(fd);
  if (!whole || rename(next, path)) unlink(next);
}

/// Keeps the end of what was said, on one line and without anything a terminal obeys.
static void note(const char *bytes, size_t count) {
  size_t have = strlen(tab.said);
  for (size_t i = 0; i < count; i++) {
    unsigned char c = (unsigned char)bytes[i];
    if (c == '\n') c = ' ';
    if (c < 0x20 || c == 0x7f || (c == ' ' && (!have || tab.said[have - 1] == ' '))) continue;
    if (have == sizeof tab.said - 1) { memmove(tab.said, tab.said + 200, have -= 200); }
    tab.said[have++] = (char)c;
    tab.said[have] = 0;
  }
}

static void note_text(const char *text) { note(text, strlen(text)); }

/// CAN ends a sequence the break cut in half; it would swallow what follows. The
/// modes would turn every mouse move into input and Enter into something else.
/// What is on the screen stays.
static const char let_go[] = "\x18\x1b[?9l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1004l\x1b[?2004l\x1b[?2026l\x1b[?2031l\x1b[?2048l"
                             "\x1b[?1l\x1b>\x1b[>4;0m\x1b[=0;1u\x1b[?6l\x1b[r\x1b[?25h\x1b[m\x1b(B\x0f";

/// On the bottom line, over whatever the program had there.
static void banner(const char *text, const char *reason) {
  struct winsize size = {.ws_col = 80};
  char line[900];
  ioctl(0, TIOCGWINSZ, &size);
  snprintf(line, sizeof line, "%s%s%s", text, *reason ? " — " : "", reason);
  say("\x1b[999;1H\x1b[2K\x1b[7m\x1b[?7l ");   // unwrapped: a long reason must not scroll the screen away
  say(line);
  say(" \x1b[?7h\x1b[m");
}

static _Noreturn void leave(int status) { set_raw(false); exit(status); }

/// What was typed, or 0 when `seconds` pass. The terminal going away ends us:
/// one that stayed would fight the next run of the app over the shell.
static char key(double seconds, bool enter_only) {
  double end = now() + seconds;
  for (double left = seconds; left > 0; left = end - now()) {
    struct pollfd p = {.fd = 0, .events = POLLIN};
    if (poll(&p, 1, left > 1000 ? 1000000 : (int)(left * 1000) + 1) <= 0) continue;
    char typed[4096];
    ssize_t n = read(0, typed, sizeof typed);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) leave(1);
    if (!enter_only) return typed[0];
    if (memchr(typed, '\r', (size_t)n) || memchr(typed, '\n', (size_t)n)) return '\r';
  }
  return 0;
}

// MARK: - One connection

typedef struct { pid_t pid; int in, out, err; } Ssh;

/// Ctrl-C at a question is for ssh. It would take us along, and the app would see a
/// relay that died and connect again without a word.
static void keep_signals(void) { signal(SIGPIPE, SIG_IGN); signal(SIGINT, SIG_IGN); signal(SIGQUIT, SIG_IGN); signal(SIGTSTP, SIG_IGN); }
static void leave_signals(void) { signal(SIGPIPE, SIG_DFL); signal(SIGINT, SIG_DFL); signal(SIGQUIT, SIG_DFL); signal(SIGTSTP, SIG_DFL); }

static Ssh start_ssh(const char *command, bool may_ask) {
  int in[2], out[2], err[2];
  if (pipe(in) || pipe(out) || pipe(err)) { perror("pipe"); leave(1); }
  Ssh ssh = {.in = in[1], .out = out[0], .err = err[0]};
  fcntl(ssh.in, F_SETFD, FD_CLOEXEC); fcntl(ssh.out, F_SETFD, FD_CLOEXEC); fcntl(ssh.err, F_SETFD, FD_CLOEXEC);
  if ((ssh.pid = fork()) < 0) { perror("fork"); leave(1); }
  if (!ssh.pid) {
    signal(SIGHUP, SIG_DFL); signal(SIGTERM, SIG_DFL);
    leave_signals();
    dup2(in[0], 0); dup2(out[1], 1); dup2(err[1], 2);
    close(in[0]); close(out[1]); close(err[1]);
    char *run = NULL;
    if (asprintf(&run, "exec %s", command) < 0) _exit(1);
    const char *a[16] = {"sh", "-c", run, "ssh"};
    int n = 4;
    if (tab.known) {
      a[n++] = "-o"; a[n++] = "ControlMaster=no"; a[n++] = "-o"; a[n++] = "ControlPath=none";   // likely the dead one
      a[n++] = "-o"; a[n++] = "ConnectTimeout=10";
    }
    if (!may_ask) { a[n++] = "-o"; a[n++] = "BatchMode=yes"; }
    execv("/bin/sh", (char **)a);
    _exit(127);
  }
  ssh_pid = ssh.pid;
  close(in[0]); close(out[1]); close(err[1]);
  fcntl(ssh.in, F_SETFL, O_NONBLOCK);
  return ssh;
}

static void stop_ssh(Ssh ssh) {
  char last[4096];
  ssize_t n;
  close(ssh.in);
  fcntl(ssh.err, F_SETFL, O_NONBLOCK);
  // It may be about to say why it gave up.
  for (double end = now() + .3; waitpid(ssh.pid, NULL, WNOHANG) == 0; usleep(5000)) {
    if (now() > end + 1) { kill(ssh.pid, SIGKILL); waitpid(ssh.pid, NULL, 0); break; }
    if (now() > end) kill(ssh.pid, SIGTERM);
  }
  ssh_pid = 0;
  while ((n = read(ssh.err, last, sizeof last)) > 0) { if (!tab.known) { write_all(1, last, (size_t)n); tab.told = true; } note(last, (size_t)n); }
  close(ssh.out); close(ssh.err);
}

static void greet(Queue *to, char mode) {
  struct winsize size = {.ws_row = 24, .ws_col = 80};
  ioctl(0, TIOCGWINSZ, &size);
  size_t old = mode == 'n' ? tab.old_count : 0;
  uint8_t head[HELLO] = {REVISION, (uint8_t)mode, (uint8_t)(size.ws_row >> 8), (uint8_t)size.ws_row, (uint8_t)(size.ws_col >> 8), (uint8_t)size.ws_col};
  memcpy(head + 6, tab.token, TOKEN);
  uint8_t outer[FRAME];
  frame_head(outer, 'H', HELLO + old);
  enqueue(to, outer, sizeof outer); enqueue(to, head, sizeof head); enqueue(to, tab.old, old);
}

static void take_screen(bool new_shell) {
  set_raw(true);
  if (tab.has_tty) tcflush(0, TCIFLUSH);   // typed at whatever was here before
  if (new_shell && tab.painted) {
    // The last screen is all there is left of the old shell.
    say(let_go);
    say("\x1b[?1049l\x1b[999;1H\r\n\x1b[2mThe server no longer has this shell. This is a new one.\x1b[m\r\n");
  } else if (tab.known) say("\x18\x1b""c");   // the holder paints for a terminal that is fresh
  free(tab.old);
  tab.old = NULL; tab.old_count = 0;
  tab.known = tab.live = tab.painted = true;
  tab.said[0] = 0;
  on_size(0);   // it may have changed since the hello
}

static Event event_for(uint8_t type) {
  switch (type) {
    case 'E': return SHELL_ENDED;
    case 'T': return TAKEN;
    case 'V': note_text("the helper there is from another version of CodeSpark"); return FAILURE;
    default: return FAILURE;
  }
}

/// Connects, relays until it is over, and says how.
static Event connection(const char *command, char mode, bool may_ask) {
  static uint8_t bytes[65536];
  Queue from = {0}, to = {0};
  bool ready = false, deaf = false;
  Event event = LINK_LOST;
  tab.live = false;
  tab.said[0] = 0;
  set_raw(!may_ask);
  Ssh ssh = start_ssh(command, may_ask);
  double heard = now(), beat = heard + BEAT_SECONDS;
  while (true) {
    // It may have hung up on us with its reason still to be read.
    if (deaf || !flush_queue(&to, ssh.in)) { deaf = true; clear(&to); }
    // While ssh may be asking something, the keyboard is its own.
    bool reads_keys = tab.live ? queued(&to) < QUEUE : !may_ask;
    struct pollfd f[5] = {{.fd = ssh.out, .events = POLLIN}, {.fd = ssh.err, .events = POLLIN}, {.fd = reads_keys ? 0 : -1, .events = POLLIN},
                          {.fd = size_pipe[0], .events = POLLIN}, {.fd = queued(&to) ? ssh.in : -1, .events = POLLOUT}};
    if (poll(f, 5, 1000) < 0 && errno != EINTR) break;
    if (f[1].revents) {
      ssize_t n = read(ssh.err, bytes, sizeof bytes);
      if (n > 0) { if (!tab.known) { write_all(1, bytes, (size_t)n); tab.told = true; } note((char *)bytes, (size_t)n); }
      if (n == 0) { close(ssh.err); ssh.err = -1; }
    }
    if (f[2].revents) {
      ssize_t n = read(0, bytes, sizeof bytes);
      if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN)) { stop_ssh(ssh); leave(1); }
      if (n > 0 && tab.live) enqueue_frame(&to, 'i', bytes, (size_t)n);   // else it is dropped: nobody saw what it would land in
    }
    if (f[3].revents) {
      struct winsize size;
      while (read(size_pipe[0], bytes, sizeof bytes) > 0) {}
      if (tab.live && !ioctl(0, TIOCGWINSZ, &size)) {
        uint8_t body[4] = {(uint8_t)(size.ws_row >> 8), (uint8_t)size.ws_row, (uint8_t)(size.ws_col >> 8), (uint8_t)size.ws_col};
        enqueue_frame(&to, 'w', body, sizeof body);
      }
    }
    if (f[0].revents) {
      ssize_t n = read(ssh.out, bytes, sizeof bytes);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) break;
      enqueue(&from, bytes, (size_t)n);
      while (!ready) {   // startup files may print anything first
        char *line = from.bytes + from.start, *newline = memchr(line, '\n', queued(&from));
        if (!newline) break;
        size_t length = (size_t)(newline - line), prefix = sizeof SIGN - 1;
        from.start += length + 1;
        if (length && line[length - 1] == '\r') length--;
        if (length < prefix || memcmp(line, SIGN, prefix)) { note(line, length + 1); continue; }
        tab.said[0] = 0;
        line += prefix; length -= prefix;
        if (length == 5 && !memcmp(line, "ready", 5)) { ready = true; greet(&to, mode); }
        else if (length == 7 && !memcmp(line, "machine", 7)) { event = OTHER_MACHINE; goto over; }
        else { if (length > 7) note(line + 7, length - 7); event = FAILURE; goto over; }   // "failed <reason>"
      }
      while (ready && queued(&from) >= FRAME) {
        uint8_t *p = (uint8_t *)from.bytes + from.start, *body = p + FRAME;
        size_t length = frame_length(p);
        if (length > LONGEST_FRAME) { event = FAILURE; goto over; }
        if (queued(&from) < FRAME + length) break;
        from.start += FRAME + length;
        if (p[0] == 'o' && tab.live) { if (!write_all(1, body, length)) { stop_ssh(ssh); leave(1); } }
        else if (p[0] == 'h') {}
        else if (p[0] == 'A' && !tab.live) take_screen(length && body[0]);
        else if (p[0] == 'N' && mode != 'n') { mode = 'n'; greet(&to, mode); }   // same connection: a password is asked for once
        else { if (p[0] == 'F') note((char *)body, length); event = event_for(p[0]); goto over; }
      }
      heard = now();   // after painting: a slow surface is not a dead link
    }
    double t = now();
    if (tab.live && t > heard + SILENCE_SECONDS) break;
    // The server beats only once there is a shell. Before that: long enough to type a
    // password, and to start one there; a server that stalls must not hold the tab for good.
    if (!tab.live && (ready || tab.known) && t > heard + (may_ask && !ready ? 8 : 2) * SILENCE_SECONDS) break;
    if (ready && t > beat) { if (!queued(&to)) enqueue_frame(&to, 'h', "", 0); beat = t + BEAT_SECONDS; }
  }
over:
  free(from.bytes); free(to.bytes);
  stop_ssh(ssh);
  return event;
}

// MARK: -

static void go_plain(const char *command) {
  set_raw(false);
  say("\r\nThis shell will not be kept: ");
  say(*tab.said ? tab.said : "the server has changed");
  say("\r\n");
  write_all(1, tab.old, tab.old_count);
  if (tab.has_tty) tcflush(0, TCIFLUSH);   // typed before anyone knew where it would go
  leave_signals();
  char *run = NULL;
  if (asprintf(&run, "exec %s", command) >= 0) execl("/bin/sh", "sh", "-c", run, (char *)NULL);
  perror("sh");
  leave(1);
}

static void read_old_screen(const char *path) {
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  struct stat s;
  if (fd < 0) return;
  if (!fstat(fd, &s) && s.st_size > 0 && s.st_size < LONGEST_FRAME - HELLO && (tab.old = malloc((size_t)s.st_size)) && read_all(fd, tab.old, (size_t)s.st_size))
    tab.old_count = (size_t)s.st_size;
  close(fd);
  unlink(path);   // it was made for us, and it is somebody's screen
}

int remote_main(char **a) {
  bool reattach = *a && !strcmp(*a, "--reattach");
  if (reattach) a++;
  const char *old = NULL;
  if (*a && !strcmp(*a, "--replay") && a[1]) { old = a[1]; a += 2; }
  if (!a[0] || !a[1] || !a[2] || !a[3] || a[4]) return 2;
  tab.directory = a[0]; tab.id = a[1];
  tab.known = reattach;
  if (old) read_old_screen(old);
  arc4random_buf(tab.token, sizeof tab.token);
  tab.has_tty = !tcgetattr(0, &tab.cooked);
  if (pipe(size_pipe)) { perror("pipe"); return 1; }
  for (int i = 0; i < 2; i++) { fcntl(size_pipe[i], F_SETFL, O_NONBLOCK); fcntl(size_pipe[i], F_SETFD, FD_CLOEXEC); }
  keep_signals();
  signal(SIGWINCH, on_size); signal(SIGHUP, on_end); signal(SIGTERM, on_end);

  char mode = reattach ? 'a' : 'n';
  bool may_ask = !reattach, ever_live = false;
  double delay = RETRY_SECONDS;
  while (true) {
    Event event = connection(a[2], mode, may_ask);
    bool was_live = tab.live;
    Step step = decide(event, tab.known, was_live);
    if (step.ended) tell_app(step.ended);
    if (step.next == CLOSE) leave(0);
    if (step.next == GO_PLAIN) go_plain(a[3]);
    set_raw(true);
    if (step.next == CLOSE_ON_KEY) {
      if (tab.painted) say(let_go);
      if (event == SHELL_ENDED) banner("The shell ended while it was out of sight. Press any key to close this tab.", "");
      else {
        say("\r\n");
        if (!tab.told) say(tab.said);
        say("\r\nCannot connect. Press any key to close this tab.\r\n");
      }
      if (tab.has_tty) tcflush(0, TCIFLUSH);
      key(1e9, false);
      leave(0);
    }
    if (was_live) { say(let_go); delay = RETRY_SECONDS; }
    bool enter;
    if (step.next == WAIT_FOR_ENTER) {
      banner(event == TAKEN ? "This shell is open on another screen. Press Enter to bring it here."
             : event == OTHER_MACHINE ? "Another machine answers at this address. Press Enter to try again."
             : "Cannot reach this shell. Press Enter to try again.", tab.said);
      enter = key(1e9, true);
    } else {
      banner(was_live ? "Connection lost. Reconnecting…" : "No connection. Trying again… (Enter: now)", was_live ? "" : tab.said);
      enter = key(delay, true);
      delay = delay * 2 < 30 * RETRY_SECONDS ? delay * 2 : 30 * RETRY_SECONDS;
    }
    if (enter) { say("\x1b[999;1H\x1b[2K"); delay = RETRY_SECONDS; }
    // By hand may take the shell from another screen and may ask for a password; by
    // itself does neither. Until it has been ours once, nothing was taken from us.
    ever_live |= was_live;
    mode = enter || !ever_live ? 'a' : 'r';
    may_ask = enter;
  }
}
