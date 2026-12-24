// Keeps a tab's shell alive outside the app. One process per tab.
//
//   open [--attach-only] <directory> <id> [-- command...]
//       what the tab's surface runs: relays this tty to the holder, starting
//       one if there is none. --attach-only never starts one.
//   hold <directory> <id> [-- command...]
//       the holder itself. Only `open` runs it.
//
// <directory>/<id>       unix socket
// <directory>/<id>.lock  held by fcntl for the holder's whole life. This, not the
//                        socket file, says whether a holder is alive.
//
// Wire, version 1. A client says {1, 'S', rows, cols} (big-endian u16) or
// {1, 'C'} and hears one status byte.
//   'S' screen   sends 'i' <u16 length> <bytes> | 'w' <rows> <cols>; hears terminal output.
//   'C' control  sends 'E' to end the session; hears "ready <pid>\n", "exited <status>\n".
#include "state.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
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
#include <util.h>

extern char **environ;
enum { VERSION = 1, OK = 1, OTHER_VERSION = 2, ENDED = 3 };
#ifndef START_SECONDS
#define START_SECONDS 10   // a holder nobody attaches to gives up
#endif
enum { LINGER_SECONDS = 5, CONTROLS = 8, QUEUE = 1 << 20 };

static void fail(const char *what) { perror(what); exit(1); }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }

// MARK: - Paths

static char socket_path[sizeof((struct sockaddr_un *)0)->sun_path], lock_path[1100];

static void set_paths(const char *directory, const char *id) {
  if (!*id || strlen(id) > 64 || strspn(id, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != strlen(id)) {
    fprintf(stderr, "bad session id\n"); exit(2);
  }
  if (snprintf(socket_path, sizeof socket_path, "%s/%s", directory, id) >= (int)sizeof socket_path) {
    fprintf(stderr, "socket path too long\n"); exit(2);
  }
  snprintf(lock_path, sizeof lock_path, "%s/%s.lock", directory, id);
  struct stat s;
  if (mkdir(directory, 0700) && errno != EEXIST) fail(directory);
  if (lstat(directory, &s)) fail(directory);
  if (!S_ISDIR(s.st_mode) || s.st_uid != getuid() || (s.st_mode & 077)) { fprintf(stderr, "%s must be a private directory\n", directory); exit(2); }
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

/// Asks who holds the lock without ever taking it, so asking can't get in the way of a holder starting.
static bool holder_is_alive(void) {
  int fd = open(lock_path, O_RDWR | O_CLOEXEC);
  if (fd < 0) return false;
  struct flock lock = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
  bool alive = fcntl(fd, F_GETLK, &lock) == 0 && lock.l_type != F_UNLCK;
  close(fd);
  return alive;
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
  memcpy(q->bytes + q->end, bytes, count);
  q->end += count;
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
static int child_pipe[2];

static void on_child(int signal) { (void)signal; int saved = errno; (void)!write(child_pipe[1], "", 1); errno = saved; }

/// With no screen attached nobody else can answer, and a program started
/// meanwhile would sit out its timeout.
static void answer(const uint8_t *bytes, size_t count) {
  // Not without end: a program may ask for ever and never read.
  if (screen < 0 && pty >= 0 && queued(&to_pty) < QUEUE) enqueue(&to_pty, bytes, count);
}

static void close_screen(void) { if (screen >= 0) close(screen); screen = -1; clear(&to_screen); clear(&from_screen); }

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
  signal(SIGHUP, SIG_DFL); signal(SIGPIPE, SIG_DFL); signal(SIGCHLD, SIG_DFL);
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

static void attach_screen(int fd, uint16_t rows, uint16_t cols, char **command) {
  close_screen();   // the newest one wins
  screen = fd;
  fcntl(fd, F_SETFL, O_NONBLOCK);
  if (shell) {
    set_size(rows, cols);
    // The surface runs its relay through login(1), which has printed a banner by now.
    static const char blank[] = "\x1b[H\x1b[2J\x1b[3J";
    enqueue(&to_screen, blank, sizeof blank - 1);
    Bytes paint = state_paint(state);
    enqueue(&to_screen, paint.bytes, paint.count);
    free(paint.bytes);
    return;
  }
  // The shell waits for its first screen: one started earlier asks its opening
  // questions to nobody (fish then hangs for ten seconds) and at the wrong size.
  struct winsize size = {.ws_row = rows ? rows : 24, .ws_col = cols ? cols : 80};
  state_resize(state, size.ws_col, size.ws_row);
  // With many tabs opening at once macOS now and then refuses one (measured:
  // errno -6, 2 of 324). Asking again works.
  for (int tries = 0; (shell = forkpty(&pty, NULL, NULL, &size)) < 0; tries++) {
    if (tries == 20) fail("forkpty");
    usleep(20000);
  }
  if (!shell) run_shell(command);
  fcntl(pty, F_SETFD, FD_CLOEXEC);
  fcntl(pty, F_SETFL, O_NONBLOCK);
  if (chdir("/")) {}   // don't keep a disk or a worktree busy
  tell_all("ready", shell);
}

static void accept_client(int listener, char **command) {
  int fd = accept(listener, NULL, NULL);
  if (fd < 0) return;
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  // ponytail: a client that connects and says nothing holds everyone up for a second. Queue hellos if that ever shows.
  struct timeval patience = {.tv_sec = 1};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, sizeof patience);
  uid_t uid; gid_t gid;
  uint8_t hello[2], size[4], status = OK;
  if (getpeereid(fd, &uid, &gid) || uid != getuid() || !read_all(fd, hello, 2)) { close(fd); return; }
  if (hello[0] != VERSION) { status = OTHER_VERSION; write_all(fd, &status, 1); close(fd); return; }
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
    attach_screen(fd, (uint16_t)(size[0] << 8 | size[1]), (uint16_t)(size[2] << 8 | size[3]), command);
    return;
  }
  close(fd);
}

static void read_screen(void) {
  char bytes[65536];
  ssize_t n = read(screen, bytes, sizeof bytes);
  if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;
  if (n <= 0) { close_screen(); return; }
  enqueue(&from_screen, bytes, (size_t)n);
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
  if (screen >= 0) enqueue(&to_screen, bytes, (size_t)n);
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
  bool ending = false, heard = false;
  while (true) {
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
        deadline = now() + LINGER_SECONDS;
      }
    }
    // Said before the screen closes, so an app that sees the relay end already knows why.
    if (shell_status >= 0 && !heard) heard = tell_all("exited", shell_status);
  }
done:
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
  static char path[4096], real[PATH_MAX];
  uint32_t size = sizeof path;
  if (_NSGetExecutablePath(path, &size) || !realpath(path, real)) fail("own path");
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
      || !disclaim || disclaim(&attributes, 1)) { fprintf(stderr, "cannot start a session holder on this macOS\n"); exit(4); }
  posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_addopen(&files, 1, "/dev/null", O_WRONLY, 0);
  posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0);
  int count = 0;
  while (command && command[count]) count++;
  char **arguments = calloc((size_t)count + 6, sizeof *arguments);
  if (!arguments) fail("holder");
  int n = 0;
  arguments[n++] = (char *)own_path(); arguments[n++] = "hold"; arguments[n++] = (char *)directory; arguments[n++] = (char *)id;
  if (command) { arguments[n++] = "--"; memcpy(arguments + n, command, (size_t)count * sizeof *command); }
  pid_t pid;
  errno = posix_spawn(&pid, own_path(), &files, &attributes, arguments, environ);
  if (errno) fail("holder");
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
    if (!holder_is_alive()) {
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

int main(int count, char **arguments) {
  char **a = arguments + 1;
  bool holds = *a && !strcmp(*a, "hold"), attach_only = false;
  if (count > 1 && (holds || !strcmp(*a, "open"))) {
    a++;
    if (!holds && *a && !strcmp(*a, "--attach-only")) { attach_only = true; a++; }
    if (a[0] && a[1] && (!a[2] || (!strcmp(a[2], "--") && a[3]))) {
      set_paths(a[0], a[1]);
      char **command = a[2] ? a + 3 : NULL;
      return holds ? hold(command) : relay(a[0], a[1], attach_only, command);
    }
  }
  fprintf(stderr, "usage: open [--attach-only] <directory> <id> [-- command...]\n");
  return 2;
}
