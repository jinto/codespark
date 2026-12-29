// Keeps a tab's shell alive outside the app. One process per tab.
//
//   open [--attach-only] <directory> <id> [-- command...]
//       what the tab's surface runs: relays this tty to the holder, starting
//       one if there is none. --attach-only never starts one.
//   open --remote <directory> <id>
//       the same for a screen on another machine: sshd runs it on two pipes. A
//       new shell runs the script in $CODESPARK_START.
//   end <directory> <id>...
//       ends these shells and prints each id once its holder is gone. An id that
//       was ended never gets a shell again.
//   list <directory>
//       the ids of the shells alive here.
//   hold [--remote] <directory> <id> [-- command...]
//       the holder itself. Only `open` runs it.
//
// <directory>/<id>       unix socket
// <directory>/<id>.lock  held by fcntl for the holder's whole life. This, not the
//                        socket file, says whether a holder is alive.
// Remote ones also leave notes, swept after a month:
// <directory>/<id>.closed  someone asked for its end
// <directory>/<id>.exited  the shell ended by itself
// <directory>/<id>.agent   link to the ssh agent of the newest connection
//
// Wire, version 1. A client says {1, 'S', rows, cols} (big-endian u16) or
// {1, 'C'} and hears one status byte.
//   'S' screen   sends 'i' <u16 length> <bytes> | 'w' <rows> <cols>; hears terminal output.
//   'C' control  sends 'E' to end the session; hears "ready <pid>\n", "exited <status>\n".
//
// A remote screen says {1, 'R'} and from then on both sides speak in frames:
// <type> <u32 length> <content>. Over ssh a line saying "__CODESPARK_REMOTE__ ready"
// comes first; startup files may have printed anything before it.
//   sends 'H' <revision> <mode> <rows> <cols> <16 byte token> <old screen>, once
//         mode 'n' may start a shell, on whose screen the old one is painted first
//              'a' attaches only; 'r' too, and only while its token is the newest
//         'i' <bytes> | 'w' <rows> <cols> | 'h' heartbeat
//   hears one answer: 'A' <1 if the shell is new>, 'E' the shell has ended,
//         'N' no such shell, 'V' another revision, 'T' taken by another screen,
//         'F' <reason>. After 'A': 'o' <output>, 'h', and 'E' or 'T' at its end.
#include "state.h"
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#include <util.h>
#else
#include <pty.h>
#endif

extern char **environ;
enum { VERSION = 1, OK = 1, OTHER_VERSION = 2, ENDED = 3 };
#ifndef START_SECONDS
#define START_SECONDS 10   // a holder nobody attaches to gives up
#endif
#ifndef BEAT_SECONDS
#define BEAT_SECONDS 5
#define SILENCE_SECONDS 15   // a remote screen not heard for this long is gone
#endif
enum { LINGER_SECONDS = 5, CONTROLS = 8, QUEUE = 1 << 20 };
enum { REVISION = 1, TOKEN = 16, HELLO = 6 + TOKEN, FRAME = 5, LONGEST_FRAME = 8 << 20, NOTE_DAYS = 30 };

static bool speaks_frames;   // `open --remote`: nobody reads its stderr
static _Noreturn void quit(int status, const char *format, ...) __attribute__((format(printf, 2, 3)));
static void fail(const char *what) { quit(1, "%s: %s", what, strerror(errno)); }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }

// MARK: - Paths

static char socket_path[sizeof((struct sockaddr_un *)0)->sun_path], lock_path[1100];

static void set_paths(const char *directory, const char *id) {
  if (!*id || strlen(id) > 64 || strspn(id, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != strlen(id)) {
    quit(2, "bad session id");
  }
  if (snprintf(socket_path, sizeof socket_path, "%s/%s", directory, id) >= (int)sizeof socket_path) {
    quit(2, "socket path too long");
  }
  snprintf(lock_path, sizeof lock_path, "%s/%s.lock", directory, id);
  struct stat s;
  if (mkdir(directory, 0700) && errno != EEXIST) fail(directory);
  if (lstat(directory, &s)) fail(directory);
  if (!S_ISDIR(s.st_mode) || s.st_uid != getuid() || (s.st_mode & 077)) quit(2, "%s must be a private directory", directory);
}

static int connect_socket(void) {
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  strcpy(address.sun_path, socket_path);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  if (connect(fd, (struct sockaddr *)&address, sizeof address) == 0) return fd;
  close(fd);
  return -1;
}

typedef enum { NOBODY, ALIVE, UNKNOWN } Holder;

/// Asks who holds the lock without ever taking it, so asking can't get in the way of a holder starting.
static Holder find_holder(void) {
  int fd = open(lock_path, O_RDWR | O_CLOEXEC);
  if (fd < 0) return errno == ENOENT ? NOBODY : UNKNOWN;
  struct flock lock = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
  Holder found = fcntl(fd, F_GETLK, &lock) ? UNKNOWN : lock.l_type == F_UNLCK ? NOBODY : ALIVE;
  close(fd);
  return found;
}

static const char *note_path(const char *kind) {
  static char path[sizeof socket_path + 16];
  snprintf(path, sizeof path, "%s.%s", socket_path, kind);
  return path;
}
static bool has_note(const char *kind) { struct stat s; return !lstat(note_path(kind), &s); }
static bool leave_note(const char *kind) {
  int fd = open(note_path(kind), O_WRONLY | O_CREAT | O_CLOEXEC, 0600);
  if (fd < 0) return false;
  futimens(fd, NULL);   // the month starts now
  close(fd);
  return true;
}

// MARK: - Bytes

static bool write_all(int fd, const void *bytes, size_t count) {
  for (const char *p = bytes; count;) {
    ssize_t n = write(fd, p, count);
    if (n > 0) { p += n; count -= (size_t)n; }
    else if (n < 0 && errno == EAGAIN) { struct pollfd f = {.fd = fd, .events = POLLOUT}; if (poll(&f, 1, 2000) <= 0) return false; }
    else if (n == 0 || errno != EINTR) return false;
  }
  return true;
}

static bool read_all(int fd, void *bytes, size_t count) {
  for (char *p = bytes; count;) {
    ssize_t n = read(fd, p, count);
    if (n > 0) { p += n; count -= (size_t)n; }
    else if (n == 0 || errno != EINTR) return false;
  }
  return true;
}

typedef struct { char *bytes; size_t start, end, capacity; } Queue;
static size_t queued(const Queue *q) { return q->end - q->start; }
static void clear(Queue *q) { q->start = q->end = 0; }

static void enqueue(Queue *q, const void *bytes, size_t count) {
  if (q->start && q->end + count > q->capacity) { memmove(q->bytes, q->bytes + q->start, queued(q)); q->end -= q->start; q->start = 0; }
  if (q->end + count > q->capacity) {
    size_t capacity = (q->end + count) * 2;
    char *grown = realloc(q->bytes, capacity);
    if (!grown) return;
    q->bytes = grown; q->capacity = capacity;
  }
  if (count) memcpy(q->bytes + q->end, bytes, count);
  q->end += count;
}

static void frame_head(uint8_t head[FRAME], char type, size_t length) {
  head[0] = (uint8_t)type;
  for (int i = 0; i < 4; i++) head[1 + i] = (uint8_t)(length >> (24 - 8 * i));
}
static size_t frame_length(const uint8_t *head) { return (size_t)head[1] << 24 | (size_t)head[2] << 16 | (size_t)head[3] << 8 | head[4]; }

static void enqueue_frame(Queue *q, char type, const void *bytes, size_t count) {
  uint8_t head[FRAME];
  frame_head(head, type, count);
  enqueue(q, head, sizeof head);
  enqueue(q, bytes, count);
}

static bool write_frame(int fd, char type, const void *bytes, size_t count) {
  uint8_t head[FRAME];
  frame_head(head, type, count);
  return write_all(fd, head, sizeof head) && write_all(fd, bytes, count);
}

static _Noreturn void quit(int status, const char *format, ...) {
  char reason[1500];
  va_list values;
  va_start(values, format);
  vsnprintf(reason, sizeof reason, format, values);
  va_end(values);
  if (speaks_frames) write_frame(1, 'F', reason, strlen(reason));
  else fprintf(stderr, "%s\n", reason);
  exit(status);
}

/// False when the other end is gone.
static bool flush_queue(Queue *q, int fd) {
  while (queued(q)) {
    ssize_t n = write(fd, q->bytes + q->start, queued(q));
    if (n > 0) q->start += (size_t)n;
    else if (n < 0 && errno == EINTR) continue;
    else return n < 0 && errno == EAGAIN;
  }
  clear(q);
  return true;
}

// MARK: - Holder

static State *state;
static int pty = -1, screen = -1, controls[CONTROLS];
static Queue to_pty, to_screen, from_screen;
static pid_t shell;
static int shell_status = -1;       // -1 while it runs
static bool ending;                 // someone asked for the end
static int child_pipe[2];

static bool remote;                 // `hold --remote`
static bool framed;                 // the screen is a remote one
static uint8_t owner[TOKEN];        // of the newest remote screen
static double heard_at, beat_at;    // from it, and when to send it the next heartbeat

static void on_child(int signal) { (void)signal; int saved = errno; (void)!write(child_pipe[1], "", 1); errno = saved; }

/// With no screen attached nobody else can answer, and a program started
/// meanwhile would sit out its timeout.
static void answer(const uint8_t *bytes, size_t count) {
  // Not without end: a program may ask for ever and never read.
  if (screen < 0 && pty >= 0 && queued(&to_pty) < QUEUE) enqueue(&to_pty, bytes, count);
}

static void close_screen(void) { if (screen >= 0) close(screen); screen = -1; framed = false; clear(&to_screen); clear(&from_screen); }

static void show(const void *from, size_t count) {
  const char *bytes = from;
  if (!framed) { enqueue(&to_screen, bytes, count); return; }
  while (count) {
    size_t piece = count < 65536 ? count : 65536;
    enqueue_frame(&to_screen, 'o', bytes, piece);
    bytes += piece; count -= piece;
  }
}

static bool tell(int control, const char *event, int value) {
  char line[40];
  int n = snprintf(line, sizeof line, "%s %d\n", event, value);
  return write_all(control, line, (size_t)n);
}

static bool tell_all(const char *event, int value) {
  bool heard = false;
  for (int i = 0; i < CONTROLS; i++) if (controls[i] >= 0 && tell(controls[i], event, value)) heard = true;
  return heard;
}

static void integrate(const char *name) {
  const char *resources = getenv("GHOSTTY_RESOURCES_DIR");
  char path[2048], list[8192];
  struct stat s;
  if (!resources) return;
  // What Ghostty does for a shell it starts itself (shell_integration.zig). It
  // starts our relay instead, so it can't. Bash reads PROMPT_COMMAND, already set.
  if (!strcmp(name, "zsh")) {
    snprintf(path, sizeof path, "%s/shell-integration/zsh", resources);
    if (stat(path, &s)) return;
    const char *old = getenv("ZDOTDIR");
    if (old) setenv("GHOSTTY_ZSH_ZDOTDIR", old, 1);
    setenv("ZDOTDIR", path, 1);
  } else if (!strcmp(name, "fish")) {
    snprintf(path, sizeof path, "%s/shell-integration", resources);
    if (stat(path, &s)) return;
    const char *old = getenv("XDG_DATA_DIRS");
    snprintf(list, sizeof list, "%s:%s", path, old && *old ? old : "/usr/local/share:/usr/share");
    setenv("GHOSTTY_SHELL_INTEGRATION_XDG_DIR", path, 1);
    setenv("XDG_DATA_DIRS", list, 1);
  }
}

static _Noreturn void run_shell(char **command) {
  signal(SIGPIPE, SIG_DFL); signal(SIGCHLD, SIG_DFL);
  if (remote && getenv("CODESPARK_START"))   // as an argument, everyone on the machine could read it
    execl("/bin/sh", "sh", "-c", "s=$CODESPARK_START; unset CODESPARK_START; eval \"$s\"", (char *)NULL);
  if (command) { execvp(command[0], command); perror(command[0]); _exit(127); }
  struct passwd *user = getpwuid(getuid());
  const char *path = user && user->pw_shell && *user->pw_shell ? user->pw_shell : "/bin/zsh";
  const char *name = strrchr(path, '/') ? strrchr(path, '/') + 1 : path;
  char login[256];
  snprintf(login, sizeof login, "-%s", name);
  setenv("SHELL", path, 1);
  integrate(name);
  execl(path, login, (char *)NULL);
  perror(path);
  _exit(127);
}

static void set_size(uint16_t rows, uint16_t cols) {
  if (!rows || !cols) return;
  state_resize(state, cols, rows);
  struct winsize size = {.ws_row = rows, .ws_col = cols};
  if (pty >= 0) ioctl(pty, TIOCSWINSZ, &size);
}

/// `token` and `old` come from a remote screen.
static void attach_screen(int fd, uint16_t rows, uint16_t cols, const uint8_t *token, const char *old, size_t old_count, char **command) {
  if (screen >= 0 && framed) { enqueue_frame(&to_screen, 'T', "", 0); flush_queue(&to_screen, screen); }
  close_screen();   // the newest one wins
  screen = fd;
  fcntl(fd, F_SETFL, O_NONBLOCK);
  if (token) {
    framed = true;
    memcpy(owner, token, TOKEN);
    heard_at = now();
    beat_at = heard_at + BEAT_SECONDS;
    enqueue_frame(&to_screen, 'A', shell ? "\0" : "\1", 1);
  } else memset(owner, 0, TOKEN);
  if (shell) {
    set_size(rows, cols);
    // The surface runs its relay through login(1), which has printed a banner by now.
    static const char blank[] = "\x1b[H\x1b[2J\x1b[3J";
    show(blank, sizeof blank - 1);
    Bytes paint = state_paint(state);
    show(paint.bytes, paint.count);
    free(paint.bytes);
    return;
  }
  // The shell waits for its first screen: one started earlier asks its opening
  // questions to nobody (fish then hangs for ten seconds) and at the wrong size.
  struct winsize size = {.ws_row = rows ? rows : 24, .ws_col = cols ? cols : 80};
  state_resize(state, size.ws_col, size.ws_row);
  if (old_count) { state_feed(state, old, old_count); show(old, old_count); }
  // With many tabs opening at once macOS now and then refuses one (measured:
  // errno -6, 2 of 324). Asking again works.
  // A hangup meant for the shell may come while it still ignores them as we do,
  // and be lost. Blocked, it waits until `run_shell` is ready to die of it.
  sigset_t hangup, before;
  sigemptyset(&hangup); sigaddset(&hangup, SIGHUP);
  sigprocmask(SIG_BLOCK, &hangup, &before);
  signal(SIGHUP, SIG_DFL);
  for (int tries = 0; (shell = forkpty(&pty, NULL, NULL, &size)) < 0; tries++) {
    if (tries == 20) fail("forkpty");
    usleep(20000);
  }
  if (!shell) { sigprocmask(SIG_SETMASK, &before, NULL); run_shell(command); }
  signal(SIGHUP, SIG_IGN);
  sigprocmask(SIG_SETMASK, &before, NULL);
  fcntl(pty, F_SETFD, FD_CLOEXEC);
  fcntl(pty, F_SETFL, O_NONBLOCK);
  if (chdir("/")) {}   // don't keep a disk or a worktree busy
  tell_all("ready", shell);
}

/// A remote screen's hello. Only the revision byte is promised to stay where it is.
static void greet_remote(int fd, char **command) {
  uint8_t head[FRAME];
  size_t length;
  uint8_t *hello = NULL;
  char answer = 0;
  if (read_all(fd, head, sizeof head) && head[0] == 'H' && (length = frame_length(head)) >= 1 && length <= LONGEST_FRAME
      && (hello = malloc(length)) && read_all(fd, hello, length)) {
    if (hello[0] != REVISION) answer = 'V';
    else if (length < HELLO) answer = 0;
    else if (!shell && has_note("closed")) { answer = 'E'; ending = true; }   // ended before it began
    else if (ending || shell_status >= 0) answer = 'E';
    else if (hello[1] == 'r' && shell && memcmp(owner, hello + 6, TOKEN)) answer = 'T';
    else if (hello[1] != 'n' && !shell) answer = 'N';   // one is on its way up, for somebody else
    else {
      attach_screen(fd, (uint16_t)(hello[2] << 8 | hello[3]), (uint16_t)(hello[4] << 8 | hello[5]), hello + 6, (char *)hello + HELLO, length - HELLO, command);
      free(hello);
      return;
    }
  }
  if (answer) write_frame(fd, answer, "", 0);
  free(hello);
  close(fd);
}

static bool same_user(int fd) {
#ifdef __APPLE__
  uid_t uid; gid_t gid;
  return !getpeereid(fd, &uid, &gid) && uid == getuid();
#else
  struct ucred peer;
  socklen_t size = sizeof peer;
  return !getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &size) && peer.uid == getuid();
#endif
}

static void accept_client(int listener, char **command) {
  int fd = accept(listener, NULL, NULL);
  if (fd < 0) return;
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  // ponytail: a client that connects and says nothing holds everyone up for a second. Queue hellos if that ever shows.
  struct timeval patience = {.tv_sec = 1};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, sizeof patience);
  uint8_t hello[2], size[4], status = OK;
  if (!same_user(fd) || !read_all(fd, hello, 2)) { close(fd); return; }
  if (hello[0] != VERSION) { status = OTHER_VERSION; write_all(fd, &status, 1); close(fd); return; }
  if (hello[1] == 'R') { greet_remote(fd, command); return; }
  if (hello[1] == 'C') {
    for (int i = 0; i < CONTROLS; i++) if (controls[i] < 0) {
      controls[i] = fd;
      write_all(fd, &status, 1);
      if (shell) tell(fd, "ready", shell);
      if (shell_status >= 0) tell(fd, "exited", shell_status);
      return;
    }
  } else if (hello[1] == 'S' && read_all(fd, size, 4)) {
    if (shell_status >= 0) { status = ENDED; write_all(fd, &status, 1); close(fd); return; }
    write_all(fd, &status, 1);
    attach_screen(fd, (uint16_t)(size[0] << 8 | size[1]), (uint16_t)(size[2] << 8 | size[3]), NULL, NULL, 0, command);
    return;
  }
  close(fd);
}

static void read_screen(void) {
  char bytes[65536];
  ssize_t n = read(screen, bytes, sizeof bytes);
  if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;
  if (n <= 0) { close_screen(); return; }
  heard_at = now();
  enqueue(&from_screen, bytes, (size_t)n);
  while (framed) {
    const uint8_t *p = (uint8_t *)from_screen.bytes + from_screen.start, *body = p + FRAME;
    size_t have = queued(&from_screen), length = have >= FRAME ? frame_length(p) : 0;
    if (length > LONGEST_FRAME) { close_screen(); return; }
    if (have < FRAME + length) return;
    if (p[0] == 'i' && pty >= 0) enqueue(&to_pty, body, length);
    if (p[0] == 'w' && length == 4) set_size((uint16_t)(body[0] << 8 | body[1]), (uint16_t)(body[2] << 8 | body[3]));
    from_screen.start += FRAME + length;
  }
  for (;;) {
    const uint8_t *p = (uint8_t *)from_screen.bytes + from_screen.start;
    size_t have = queued(&from_screen);
    if (have && p[0] == 'i') {
      size_t length = have >= 3 ? (size_t)(p[1] << 8 | p[2]) : 0;
      if (have < 3 || have < 3 + length) return;
      if (pty >= 0) enqueue(&to_pty, p + 3, length);
      from_screen.start += 3 + length;
    } else if (have && p[0] == 'w') {
      if (have < 5) return;
      set_size((uint16_t)(p[1] << 8 | p[2]), (uint16_t)(p[3] << 8 | p[4]));
      from_screen.start += 5;
    } else { if (have) close_screen(); return; }
  }
}

/// False once there is nothing more to read, for now or for good.
static bool read_pty(void) {
  char bytes[65536];
  ssize_t n = read(pty, bytes, sizeof bytes);
  if (n < 0 && errno == EINTR) return true;
  if (n < 0 && errno == EAGAIN) return false;
  if (n <= 0) { close(pty); pty = -1; clear(&to_pty); return false; }
  state_feed(state, bytes, (size_t)n);
  if (screen >= 0) show(bytes, (size_t)n);
  return true;
}

static int hold(char **command) {
  signal(SIGHUP, SIG_IGN); signal(SIGPIPE, SIG_IGN);
  for (;;) {
    int fd = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) fail(lock_path);
    struct flock lock = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
    if (fcntl(fd, F_SETLK, &lock)) return 0;   // another one was faster
    // The one before us removes its lock file as it goes. Holding that file means nothing.
    struct stat held, named;
    if (!fstat(fd, &held) && !stat(lock_path, &named) && held.st_ino == named.st_ino) break;
    close(fd);
  }
  // `end` leaves its note before it looks at the lock, so one of us always sees the other.
  if (remote && has_note("closed")) { unlink(lock_path); return 0; }
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  strcpy(address.sun_path, socket_path);
  unlink(socket_path);
  int listener = socket(AF_UNIX, SOCK_STREAM, 0);
  mode_t mask = umask(077);
  if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof address) || listen(listener, 32)) fail("socket");
  umask(mask);   // the shell inherits this: it must be the user's own
  fcntl(listener, F_SETFD, FD_CLOEXEC);
  if (pipe(child_pipe)) fail("pipe");
  for (int i = 0; i < 2; i++) { fcntl(child_pipe[i], F_SETFD, FD_CLOEXEC); fcntl(child_pipe[i], F_SETFL, O_NONBLOCK); }
  signal(SIGCHLD, on_child);
  for (int i = 0; i < CONTROLS; i++) controls[i] = -1;
  if (!(state = state_new(80, 24, answer))) fail("terminal");

  double deadline = now() + START_SECONDS;   // moves when the shell starts, and again when it ends
  bool heard = false;
  while (true) {
    if (ending && !shell) break;
    bool waiting = !shell || ending || shell_status >= 0;
    if (shell_status >= 0 && heard && (screen < 0 || !queued(&to_screen))) break;
    double left = deadline - now();
    if (waiting && left <= 0) {
      // Asked to end and hung up on, and still there. The user closed this tab;
      // a shell nobody can reach again must not stay. It is our unreaped child,
      // so the pid is still its own.
      if (ending && shell_status < 0) kill(shell, SIGKILL);
      break;
    }
    if (framed) {
      double t = now();
      if (queued(&to_pty) >= QUEUE) heard_at = t;   // it is us who isn't listening
      if (t >= heard_at + SILENCE_SECONDS) close_screen();   // or the program would stand still behind a dead link
      else if (t >= beat_at) {
        if (!queued(&to_screen)) enqueue_frame(&to_screen, 'h', "", 0);
        beat_at = t + BEAT_SECONDS;
      }
    }
    if (framed) {
      double next = (heard_at + SILENCE_SECONDS < beat_at ? heard_at + SILENCE_SECONDS : beat_at) - now();
      if (!waiting || next < left) left = next > 0 ? next : 0;
      waiting = true;
    }
    struct pollfd f[4 + CONTROLS] = {
      {.fd = child_pipe[0], .events = POLLIN},
      {.fd = listener, .events = POLLIN},
      // A screen that falls behind holds the program back, as any terminal does.
      {.fd = pty, .events = (short)((queued(&to_screen) < QUEUE ? POLLIN : 0) | (queued(&to_pty) ? POLLOUT : 0))},
      {.fd = screen, .events = (short)((queued(&to_pty) < QUEUE ? POLLIN : 0) | (queued(&to_screen) ? POLLOUT : 0))}};
    for (int i = 0; i < CONTROLS; i++) f[4 + i] = (struct pollfd){.fd = controls[i], .events = POLLIN};
    if (!f[2].events) f[2].fd = -1;   // a hangup would spin
    if (poll(f, 4 + CONTROLS, waiting ? (int)(left * 1000) + 1 : -1) < 0) { if (errno == EINTR) continue; break; }

    if (f[2].revents & (POLLIN | POLLHUP | POLLERR)) read_pty();
    if (pty >= 0 && queued(&to_pty) && !flush_queue(&to_pty, pty)) clear(&to_pty);
    if (screen >= 0 && queued(&to_screen) && !flush_queue(&to_screen, screen)) close_screen();
    if (screen >= 0 && screen == f[3].fd && (f[3].revents & (POLLIN | POLLHUP | POLLERR))) read_screen();
    for (int i = 0; i < CONTROLS; i++) if (controls[i] >= 0 && controls[i] == f[4 + i].fd && f[4 + i].revents) {
      char request;
      if (read(controls[i], &request, 1) != 1) { close(controls[i]); controls[i] = -1; }
      else if (request == 'E' && !ending) {
        if (!shell) goto done;
        ending = true;
        deadline = now() + LINGER_SECONDS;
        // Hanging up is how a terminal closes: the kernel tells the shell and its foreground job.
        if (pty >= 0) close(pty);
        pty = -1;
        if (shell_status < 0) kill(shell, SIGHUP);   // reaped, its pid may be anyone's
      }
    }
    if (f[1].revents) accept_client(listener, command);
    if (f[0].revents) {
      char drain[64];
      while (read(child_pipe[0], drain, sizeof drain) > 0) {}
      int status;
      if (shell > 0 && shell_status < 0 && waitpid(shell, &status, WNOHANG) == shell) {
        while (pty >= 0 && queued(&to_screen) < QUEUE && read_pty()) {}   // its last words
        if (pty >= 0) close(pty);   // a background job may still have the tty; the tab is over
        pty = -1;
        shell_status = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        if (remote) {   // no app listens here: the screen is told, or finds the note
          if (!ending) leave_note("exited");
          if (framed) enqueue_frame(&to_screen, 'E', "", 0);
          heard = true;
          tell_all("exited", shell_status);
        }
        deadline = now() + LINGER_SECONDS;
      }
    }
    // Said before the screen closes, so an app that sees the relay end already knows why.
    if (shell_status >= 0 && !heard) heard = tell_all("exited", shell_status);
  }
done:
  if (remote) unlink(note_path("agent"));
  unlink(socket_path);
  unlink(lock_path);
  return 0;
}

// MARK: - Relay

static int resize_pipe[2];
static struct termios saved;
static void on_resize(int signal) { (void)signal; int e = errno; (void)!write(resize_pipe[1], "", 1); errno = e; }
static void restore_tty(void) { tcsetattr(0, TCSANOW, &saved); }

static const char *own_path(void) {
  // Not argv[0]: Ghostty runs us through `exec -l`, which puts a dash on it.
  static char real[PATH_MAX];
#ifdef __APPLE__
  char path[4096];
  uint32_t size = sizeof path;
  if (_NSGetExecutablePath(path, &size) || !realpath(path, real)) fail("own path");
#else
  if (!realpath("/proc/self/exe", real)) fail("own path");
#endif
  return real;
}

/// Ghostty points these into the app's bundle, which an update replaces under a running shell.
static void use_own_resources(void) {
  char root[4096], path[4200];
  snprintf(root, sizeof root, "%s", own_path());
  for (int i = 0; i < 2; i++) { char *slash = strrchr(root, '/'); if (!slash) return; *slash = 0; }
  static const char *const names[][2] = {{"TERMINFO", "terminfo"}, {"GHOSTTY_RESOURCES_DIR", "ghostty"}};
  for (int i = 0; i < 2; i++) {
    struct stat s;
    snprintf(path, sizeof path, "%s/Resources/%s", root, names[i][1]);
    if (!stat(path, &s)) setenv(names[i][0], path, 1);
  }
}

/// macOS asks for permissions in the name of the process responsible for a shell.
/// Left alone that is the app, and when the app dies it becomes the shell itself.
/// The holder disclaims the app and is responsible from start to end, which only
/// works if the very process that disclaimed is the one that stays: no forking after.
static pid_t start_holder(const char *directory, const char *id, char **command) {
  int count = 0, n = 0;
  while (command && command[count]) count++;
  char **arguments = calloc((size_t)count + 7, sizeof *arguments);
  if (!arguments) fail("holder");
  arguments[n++] = (char *)own_path(); arguments[n++] = "hold";
  if (speaks_frames) arguments[n++] = "--remote";
  arguments[n++] = (char *)directory; arguments[n++] = (char *)id;
  if (command) { arguments[n++] = "--"; memcpy(arguments + n, command, (size_t)count * sizeof *command); }
  pid_t pid;
#ifdef __APPLE__
  int (*disclaim)(posix_spawnattr_t *, int) = (int (*)(posix_spawnattr_t *, int))dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
  posix_spawnattr_t attributes;
  posix_spawn_file_actions_t files;
  sigset_t all, none;
  sigfillset(&all); sigemptyset(&none);
  posix_spawnattr_init(&attributes);
  posix_spawn_file_actions_init(&files);
  posix_spawnattr_setsigdefault(&attributes, &all);
  posix_spawnattr_setsigmask(&attributes, &none);
  // Close everything: a holder with the relay's tty open would keep the tab's own pty alive.
  if (posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
      || !disclaim || disclaim(&attributes, 1)) quit(4, "cannot start a session holder on this macOS");
  posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_addopen(&files, 1, "/dev/null", O_WRONLY, 0);
  posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0);
  errno = posix_spawn(&pid, own_path(), &files, &attributes, arguments, environ);
  if (errno) fail("holder");
#else
  if ((pid = fork()) < 0) fail("holder");
  if (!pid) {
    setsid();
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    for (int i = 1; i < 32; i++) signal(i, SIG_DFL);
    int null = open("/dev/null", O_RDWR);
    for (int i = 0; i < 3; i++) dup2(null, i);
    for (int i = 3; i < 256; i++) close(i);
    execv(arguments[0], arguments);
    _exit(127);
  }
#endif
  free(arguments);
  return pid;
}

static int relay(const char *directory, const char *id, bool attach_only, char **command) {
  struct winsize size = {.ws_row = 24, .ws_col = 80};
  int fd = -1;
  uint8_t status = 0;
  double deadline = now() + 15, next_start = 0;   // macOS may inspect a new executable first
  pid_t started = 0;
  if (!attach_only) use_own_resources();
  while (true) {
    if ((fd = connect_socket()) >= 0) {
      ioctl(0, TIOCGWINSZ, &size);
      uint8_t hello[6] = {VERSION, 'S', (uint8_t)(size.ws_row >> 8), (uint8_t)size.ws_row, (uint8_t)(size.ws_col >> 8), (uint8_t)size.ws_col};
      if (write_all(fd, hello, sizeof hello) && read_all(fd, &status, 1)) break;
      close(fd);
    }
    if (find_holder() != ALIVE) {
      if (attach_only) return 3;
      // Not while ours is still on its way up: a spare that arrives after a short
      // shell has ended finds the lock free and sits there as an empty session.
      if (now() >= next_start && (!started || waitpid(started, NULL, WNOHANG))) { started = start_holder(directory, id, command); next_start = now() + 1; }
    }
    if (now() > deadline) { fprintf(stderr, "the session holder does not answer\n"); return 1; }
    usleep(10000);
  }
  if (status == OTHER_VERSION) {
    printf("This session was opened by a different version of CodeSpark.\r\nIt is still running. Open it with that version, or close this tab to end it.\r\n");
    fflush(stdout);
    while (pause()) {}
  }
  if (status != OK) return 0;

  if (pipe(resize_pipe)) fail("pipe");
  for (int i = 0; i < 2; i++) fcntl(resize_pipe[i], F_SETFL, O_NONBLOCK);
  signal(SIGPIPE, SIG_IGN);
  signal(SIGWINCH, on_resize);
  on_resize(0);   // it may have changed since the hello
  if (!tcgetattr(0, &saved)) { struct termios raw = saved; cfmakeraw(&raw); tcsetattr(0, TCSANOW, &raw); atexit(restore_tty); }
  fcntl(fd, F_SETFL, O_NONBLOCK);
  // Never blocks sending: with a big paste into a program that echoes, both
  // sides would wait for the other to read first.
  Queue out = {0};
  uint8_t bytes[32768];
  while (true) {
    if (!flush_queue(&out, fd)) break;
    struct pollfd f[3] = {{.fd = fd, .events = (short)(POLLIN | (queued(&out) ? POLLOUT : 0))},
                          {.fd = queued(&out) < QUEUE ? 0 : -1, .events = POLLIN}, {.fd = resize_pipe[0], .events = POLLIN}};
    if (poll(f, 3, -1) < 0) { if (errno == EINTR) continue; break; }
    if (f[2].revents) {
      while (read(resize_pipe[0], bytes, sizeof bytes) > 0) {}
      struct winsize new_size = size;
      ioctl(0, TIOCGWINSZ, &new_size);
      if (new_size.ws_row != size.ws_row || new_size.ws_col != size.ws_col) {
        size = new_size;
        uint8_t frame[5] = {'w', (uint8_t)(size.ws_row >> 8), (uint8_t)size.ws_row, (uint8_t)(size.ws_col >> 8), (uint8_t)size.ws_col};
        enqueue(&out, frame, sizeof frame);
      }
    }
    if (f[0].revents & (POLLIN | POLLHUP | POLLERR)) {
      ssize_t n = read(fd, bytes, sizeof bytes);
      if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
      if (n <= 0 || !write_all(1, bytes, (size_t)n)) break;
    }
    if (f[1].revents) {
      ssize_t n = read(0, bytes + 3, sizeof bytes - 3);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) break;
      bytes[0] = 'i'; bytes[1] = (uint8_t)(n >> 8); bytes[2] = (uint8_t)n;
      enqueue(&out, bytes, (size_t)n + 3);
    }
  }
  return 0;
}

// MARK: - Remote

/// The shell keeps one path for the ssh agent; each connection brings its own socket.
static void link_agent(const char *agent) {
  char next[sizeof socket_path + 40];
  if (!agent) return;
  snprintf(next, sizeof next, "%s.%d", note_path("agent"), (int)getpid());
  if (symlink(agent, next) || rename(next, note_path("agent"))) unlink(next);
}

static void sweep_notes(const char *directory) {
  DIR *files = opendir(directory);
  for (struct dirent *file; files && (file = readdir(files));) {
    const char *kind = strrchr(file->d_name, '.');
    struct stat s;
    if (kind && (!strcmp(kind, ".closed") || !strcmp(kind, ".exited"))
        && !fstatat(dirfd(files), file->d_name, &s, AT_SYMLINK_NOFOLLOW) && s.st_mtime < time(NULL) - NOTE_DAYS * 86400)
      unlinkat(dirfd(files), file->d_name, 0);
  }
  if (files) closedir(files);
}

/// Copies both ways until either end is gone. Neither way may wait for the
/// other: a program that isn't reading still has things to say.
static int splice_pipes(int fd) {
  static uint8_t bytes[65536];
  Queue in = {0}, out = {0};
  double deadline = 0;   // set once the holder has hung up: its last words, but not for ever
  fcntl(0, F_SETFL, O_NONBLOCK); fcntl(1, F_SETFL, O_NONBLOCK); fcntl(fd, F_SETFL, O_NONBLOCK);
  while (true) {
    if (!flush_queue(&out, 1)) return 0;
    if (fd >= 0 && !flush_queue(&in, fd)) clear(&in);
    if (fd < 0 && (!queued(&out) || now() > deadline)) return 0;
    struct pollfd f[3] = {{.fd = queued(&in) < QUEUE ? 0 : -1, .events = POLLIN},
                          {.fd = fd, .events = (short)((queued(&out) < QUEUE ? POLLIN : 0) | (queued(&in) ? POLLOUT : 0))},
                          {.fd = queued(&out) ? 1 : -1, .events = POLLOUT}};
    if (!f[1].events) f[1].fd = -1;   // a hangup would spin
    if (poll(f, 3, fd < 0 ? 1000 : -1) < 0) { if (errno == EINTR) continue; return 1; }
    if (f[0].revents) {
      ssize_t n = read(0, bytes, sizeof bytes);
      if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) return 0;
      if (n > 0 && fd >= 0) enqueue(&in, bytes, (size_t)n);
    }
    if (f[1].revents & (POLLIN | POLLHUP | POLLERR)) {
      ssize_t n = read(fd, bytes, sizeof bytes);
      if (n > 0) enqueue(&out, bytes, (size_t)n);
      else if (n == 0 || (errno != EAGAIN && errno != EINTR)) { close(fd); fd = -1; deadline = now() + SILENCE_SECONDS; }
    }
  }
}

static int answer_remote(char type) { return write_frame(1, type, "", 0) ? 0 : 1; }

static int open_remote(const char *directory, const char *id) {
  static const char ready[] = "\n__CODESPARK_REMOTE__ ready\n";
  speaks_frames = true;
  signal(SIGPIPE, SIG_IGN);
  if (!write_all(1, ready, sizeof ready - 1)) return 1;
  set_paths(directory, id);
  sweep_notes(directory);
  uint8_t head[FRAME];
  if (!read_all(0, head, sizeof head)) return 0;
  size_t length = frame_length(head);
  uint8_t *hello = head[0] == 'H' && length >= 1 && length <= LONGEST_FRAME ? malloc(length) : NULL;
  if (!hello) quit(1, "not a hello");
  if (!read_all(0, hello, length)) return 0;

  const char *given = getenv("SSH_AUTH_SOCK");
  char *agent = given && *given && strlen(note_path("agent")) < sizeof socket_path ? strdup(given) : NULL;
  if (agent) setenv("SSH_AUTH_SOCK", note_path("agent"), 1);
  double deadline = now() + 15, next_start = 0;
  pid_t started = 0;
  while (now() < deadline) {
    int fd = connect_socket();
    if (fd >= 0) {
      static const uint8_t kind[2] = {VERSION, 'R'};
      struct timeval patience = {.tv_sec = 10};
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, sizeof patience);
      uint8_t answer[FRAME];
      if (write_all(fd, kind, 2) && write_all(fd, head, sizeof head) && write_all(fd, hello, length) && read_all(fd, answer, sizeof answer)) {
        if (answer[0] == 'A') link_agent(agent);
        if (!write_all(1, answer, sizeof answer)) return 1;
        return splice_pipes(fd);
      }
      close(fd);
    }
    Holder holder = find_holder();
    if (holder == UNKNOWN) quit(1, "cannot ask for the shell: %s", strerror(errno));
    if (holder == NOBODY) {
      if (hello[0] != REVISION) return answer_remote('V');
      if (has_note("closed") || has_note("exited")) return answer_remote('E');
      if (length < HELLO) quit(1, "not a hello");
      if (hello[1] != 'n') return answer_remote('N');
      if (now() >= next_start && (!started || waitpid(started, NULL, WNOHANG))) {
        link_agent(agent);
        started = start_holder(directory, id, NULL);
        next_start = now() + 1;
      }
    }
    usleep(10000);
  }
  quit(1, "the session holder does not answer");
}

/// Never by pid: it may have become anyone's. Not confirmed means failed.
static int end_shells(const char *directory, char **ids) {
  int count = 0, left = 0, failures = 0;
  while (ids[count]) count++;
  bool *settled = calloc((size_t)count, sizeof *settled), *asked = calloc((size_t)count, sizeof *asked);
  if (!settled || !asked) fail("end");
  signal(SIGPIPE, SIG_IGN);
  // First, so a shell that is only now starting finds it.
  for (int i = 0; i < count; i++) {
    set_paths(directory, ids[i]);
    if (leave_note("closed")) left++;
    else { settled[i] = true; failures++; perror(note_path("closed")); }
  }
  for (double deadline = now() + LINGER_SECONDS + 5; left && now() < deadline; usleep(10000)) {
    for (int i = 0; i < count; i++) if (!settled[i]) {
      set_paths(directory, ids[i]);
      Holder holder = find_holder();
      if (holder == NOBODY) { puts(ids[i]); settled[i] = true; left--; }
      else if (holder == UNKNOWN) { perror(lock_path); settled[i] = true; left--; failures++; }
      else if (holder == ALIVE && !asked[i]) {
        static const uint8_t request[3] = {VERSION, 'C', 'E'};
        int fd = connect_socket();
        if (fd >= 0) { asked[i] = write_all(fd, request, sizeof request); close(fd); }
      }
    }
  }
  return left || failures ? 1 : 0;
}

static int list_shells(const char *directory) {
  DIR *files = opendir(directory);
  if (!files) { if (errno == ENOENT) return 0; fail(directory); }
  int status = 0;
  for (struct dirent *file; (file = readdir(files));) {
    char *kind = strrchr(file->d_name, '.');
    if (!kind || strcmp(kind, ".lock")) continue;
    *kind = 0;
    set_paths(directory, file->d_name);
    Holder holder = find_holder();
    if (holder == ALIVE) puts(file->d_name);
    if (holder == UNKNOWN) { perror(lock_path); status = 1; }
  }
  closedir(files);
  return status;
}

int main(int count, char **arguments) {
  char **a = arguments + 1;
  bool holds = *a && !strcmp(*a, "hold"), attach_only = false;
  if (count == 5 && !strcmp(a[0], "open") && !strcmp(a[1], "--remote")) return open_remote(a[2], a[3]);
  if (count > 3 && !strcmp(a[0], "end")) return end_shells(a[1], a + 2);
  if (count == 3 && !strcmp(a[0], "list")) return list_shells(a[1]);
  if (count > 1 && (holds || !strcmp(*a, "open"))) {
    a++;
    if (!holds && *a && !strcmp(*a, "--attach-only")) { attach_only = true; a++; }
    if (holds && *a && !strcmp(*a, "--remote")) { remote = true; a++; }
    if (a[0] && a[1] && (!a[2] || (!strcmp(a[2], "--") && a[3]))) {
      set_paths(a[0], a[1]);
      char **command = a[2] ? a + 3 : NULL;
      return holds ? hold(command) : relay(a[0], a[1], attach_only, command);
    }
  }
  fprintf(stderr, "usage: open [--attach-only | --remote] <directory> <id> [-- command...]\n       end <directory> <id>...\n       list <directory>\n");
  return 2;
}
