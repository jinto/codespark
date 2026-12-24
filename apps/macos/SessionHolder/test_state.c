// A painted terminal must be the terminal it was painted from.
#include "state.h"
#include <ghostty/vt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct State { GhosttyTerminal terminal; void (*reply)(const uint8_t *, size_t); };   // to look inside
static int failures;
static size_t replies;
static void count_reply(const uint8_t *b, size_t n) { (void)b; replies += n; }
#define FAIL(...) (failures++, printf("FAIL %s: ", name), printf(__VA_ARGS__), putchar('\n'))

static void sprintf_hex(char *out, unsigned char c) { size_t n = strlen(out); snprintf(out + n, 4, "%02x", c); }
static int mode_of(State *s, int m) {
  GhosttyTerminalModeConfig q = {.mode = ghostty_mode_new((uint16_t)m, false)};
  return ghostty_terminal_get(s->terminal, GHOSTTY_TERMINAL_DATA_MODE, &q) ? -1 : q.value;
}
// What the program hears of a press, a drag, a release and a bare move.
static void clicks(State *s, char *out) {
  GhosttyMouseEncoder e; GhosttyMouseEvent v; ghostty_mouse_encoder_new(NULL, &e); ghostty_mouse_event_new(NULL, &v); *out = 0;
  GhosttyMouseEncoderSize z = {.size = sizeof z, .screen_width = 1200, .screen_height = 800, .cell_width = 10, .cell_height = 20};
  ghostty_mouse_encoder_setopt_from_terminal(e, s->terminal); ghostty_mouse_encoder_setopt(e, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &z);
  static const GhosttyMouseAction actions[] = {GHOSTTY_MOUSE_ACTION_PRESS, GHOSTTY_MOUSE_ACTION_MOTION, GHOSTTY_MOUSE_ACTION_RELEASE, GHOSTTY_MOUSE_ACTION_MOTION};
  for (int i = 0; i < 4; i++) {
    bool held = i < 3; char b[64]; size_t n = 0; ghostty_mouse_encoder_setopt(e, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &held);
    ghostty_mouse_event_set_action(v, actions[i]); ghostty_mouse_event_set_position(v, (GhosttyMousePosition){.x = 15.f + 30.f * (float)i, .y = 25});
    if (held) ghostty_mouse_event_set_button(v, GHOSTTY_MOUSE_BUTTON_LEFT); else ghostty_mouse_event_clear_button(v);
    ghostty_mouse_encoder_encode(e, v, b, sizeof b, &n);
    for (size_t k = 0; k < n; k++) sprintf_hex(out, (unsigned char)b[k]);
    strcat(out, "|");
  }
  ghostty_mouse_event_free(v); ghostty_mouse_encoder_free(e);
}
// Read from the terminals, not from what `state_paint` says about them.
static void compare(const char *name, State *a, State *b) {
  struct { GhosttyTerminalData what; const char *label; } u16[] = {
    {GHOSTTY_TERMINAL_DATA_CURSOR_X, "cursor x"}, {GHOSTTY_TERMINAL_DATA_CURSOR_Y, "cursor y"}};
  for (int i = 0; i < 2; i++) {
    uint16_t x = 0, y = 0; ghostty_terminal_get(a->terminal, u16[i].what, &x); ghostty_terminal_get(b->terminal, u16[i].what, &y);
    if (x != y) FAIL("%s %d, was %d", u16[i].label, y, x);
  }
  GhosttyTerminalScreen sa = 0, sb = 0; ghostty_terminal_get(a->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &sa); ghostty_terminal_get(b->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &sb);
  if (sa != sb) FAIL("screen %d, was %d", sb, sa);
  uint8_t ka = 0, kb = 0; ghostty_terminal_get(a->terminal, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &ka); ghostty_terminal_get(b->terminal, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &kb);
  if (ka != kb) FAIL("kitty flags %d, were %d", kb, ka);
  size_t ra = 0, rb = 0; ghostty_terminal_get(a->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &ra); ghostty_terminal_get(b->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &rb);
  if (ra != rb) FAIL("scrollback %zu rows, was %zu", rb, ra);
  GhosttyString ta = {0}, tb = {0}; ghostty_terminal_get(a->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &ta); ghostty_terminal_get(b->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &tb);
  if (ta.len != tb.len || (ta.len && memcmp(ta.ptr, tb.ptr, ta.len))) FAIL("title '%.*s', was '%.*s'", (int)tb.len, tb.ptr, (int)ta.len, ta.ptr);
  static const int modes[] = {1, 5, 6, 7, 12, 25, 45, 66, 69, 1004, 1005, 1006, 1007, 1015, 1016, 1035, 1036, 1039, 2004, 2027, 2031, 2048};
  for (size_t i = 0; i < sizeof modes / sizeof *modes; i++) if (mode_of(a, modes[i]) != mode_of(b, modes[i])) FAIL("mode %d is %d, was %d", modes[i], mode_of(b, modes[i]), mode_of(a, modes[i]));
  char ma[256], mb[256]; clicks(a, ma); clicks(b, mb);
  if (strcmp(ma, mb)) FAIL("the mouse sends [%s], sent [%s]", mb, ma);
  // Cells, colours, wrapping, and the hidden screen.
  Bytes x = state_paint(a), y = state_paint(b);
  if (x.count != y.count || memcmp(x.bytes, y.bytes, x.count)) FAIL("screens differ (%zu and %zu bytes)", x.count, y.count);
  free(x.bytes); free(y.bytes);
}

static int alternate(State *s) { GhosttyTerminalScreen x = 0; ghostty_terminal_get(s->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &x); return x == GHOSTTY_TERMINAL_SCREEN_ALTERNATE; }

static void check(const char *name, const void *bytes, size_t count) {
  State *a = state_new(120, 40, NULL), *b = state_new(120, 40, count_reply);
  state_feed(a, bytes, count);
  Bytes paint = state_paint(a);
  replies = 0;
  state_feed(b, paint.bytes, paint.count);
  // 2048 is a program asking to be told its size, now and on every change: being told again is what it wants.
  if (replies && !mode_of(a, 2048)) FAIL("the repaint asked questions: %zu bytes would be typed into the program", replies);
  compare(name, a, b);
  if (mode_of(b, 2026)) FAIL("the new terminal would freeze waiting for a frame to end");
  // Whatever comes next must land the same on both, leaving a full-screen program included.
  static const char next[] = "\r\nnext \x1b[1mline\x1b[0m\x1b[?1049l$ ";
  size_t length = sizeof next - 1 - (alternate(a) ? 0 : 10);
  state_feed(a, next, length); state_feed(b, next, length);
  char after[128]; snprintf(after, sizeof after, "%s, then more output", name);
  compare(after, a, b);
  // A folded line is one line: only another width tells it from two.
  state_resize(a, 90, 40); state_resize(b, 90, 40);
  snprintf(after, sizeof after, "%s, then a narrower window", name);
  compare(after, a, b);
  free(paint.bytes); state_free(a); state_free(b);
}
#define CASE(name, literal) check(name, literal, sizeof(literal) - 1)

static void split(const char *name, const char *whole, size_t count) {
  for (size_t cut = 1; cut < count; cut++) {
    State *a = state_new(120, 40, NULL), *b = state_new(120, 40, count_reply);
    state_feed(a, whole, cut);
    Bytes paint = state_paint(a);
    state_feed(b, paint.bytes, paint.count);
    state_feed(a, whole + cut, count - cut); state_feed(b, whole + cut, count - cut);
    char label[128]; snprintf(label, sizeof label, "%s cut at byte %zu", name, cut);
    compare(label, a, b);
    free(paint.bytes); state_free(a); state_free(b);
  }
}

int main(int argc, char **argv) {
  CASE("shell text and style", "one\r\n\x1b[31mred\x1b[0m\r\n$ echo hi");
  CASE("a question inside a title", "\x1b]2;title\x1b[6n\a$ ");
  CASE("questions and clipboard", "a\x1bZ\x1b]21;foreground=?\a\x1b]52;c;aGk=\a\x1b]11;?\a\x1b[c\x1b[6n\x1b[>q\x1b[?ub");
  CASE("1049h then 47l", "main\r\n\x1b[?1049halt\x1b[?47lback");
  CASE("alternate screen by 47", "main\r\n\x1b[?47halt");
  CASE("1002h then 1000l", "\x1b[?1002h\x1b[?1000l$ ");
  CASE("mouse, each kind", "\x1b[?9h"); CASE("mouse 1000", "\x1b[?1000;1006h"); CASE("mouse 1002", "\x1b[?1000;1002;1006h"); CASE("mouse 1003", "\x1b[?1003;1002h\x1b[?1003h");
  CASE("folded, then wrapping off", "012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789folded\x1b[?7l");
  CASE("emoji", "\xe2\x9d\xa4\xef\xb8\x8fX \xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbb" "Y");
  CASE("hostile kitty pop", "\x1b[>5u\x1b[>0u\x1b[<-100u\x1b[=5u\x1b[>1u$ ");
  CASE("kitty flags differ per screen", "\x1b[>1umain\x1b[?1049h\x1b[>5ualt");
  CASE("a full-screen program that never redraws", "shell\r\n\x1b[?1049h\x1b[Hpress any key\x1b[?1000;1006;2004;1004h\x1b[?25l");
  CASE("full reset", "old\r\nold\r\n\x1b" "cnew$ ");
  CASE("origin mode and margins", "\x1b[5;10r\x1b[?6h\x1b[3;4Hx");
  CASE("title", "\x1b]0;~/proj \xed\x95\x9c\xea\xb8\x80\a$ ");
  CASE("size reports", "\x1b[?2048h$ ");
  CASE("synchronized output left open", "\x1b[?2026h$ half a frame");
  CASE("folded line", "$ 0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789 end\r\n$ ");
  CASE("wide character at the edge", "01234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678\xed\x95\x9c\xea\xb8\x80 x\r\n");
  CASE("line that exactly fits", "012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789\r\nnext");
  CASE("coloured blanks", "\x1b[44mab   \x1b[K\x1b[0m\r\nnext");
  CASE("nothing yet", "");

  Bytes many = {0}; char line[64];
  many.bytes = malloc(1 << 20);
  for (int i = 0; i < 3000; i++) many.count += (size_t)snprintf((char *)many.bytes + many.count, 64, "\x1b[3%dmline %d\x1b[0m\r\n", i % 8, i);
  check("3000 lines", many.bytes, many.count);
  many.count += (size_t)snprintf((char *)many.bytes + many.count, 64, "$ \x1b[?1049h\x1b[HTUI");
  check("3000 lines under a full-screen program", many.bytes, many.count);
  free(many.bytes); (void)line;

  static const char pieces[] = "a\x1b[31mred\x1b[0m \xed\x95\x9c \x1b]2;t\xea\xb8\x80itle\x1b\\\x1b[?1049h\x1b[>5u\x1b[?2004hx\x1b[38;2;1;2;3my";
  split("a stream", pieces, sizeof pieces - 1);
  { // An endless unfinished string must cost the tail, not the shell.
    const char *name = "runaway OSC"; State *s = state_new(80, 24, NULL); char junk[4096]; memset(junk, 'x', sizeof junk);
    state_feed(s, "shell\x1b[?1049h\x1b]2;", 16); for (int i = 0; i < 1024; i++) state_feed(s, junk, sizeof junk);
    Bytes p = state_paint(s); if (!p.count) FAIL("painted nothing"); if (p.count > 2u << 20) FAIL("%zu bytes", p.count); free(p.bytes); state_free(s);
  }
  { const char *name = "answers when asked"; State *s = state_new(80, 24, count_reply); replies = 0; state_feed(s, "\x1b[c", 3); if (!replies) FAIL("no reply to DA1"); replies = 0; state_feed(s, "\x1b[18t", 5); if (!replies) FAIL("no reply about the size"); if (mode_of(s, 2027) != 1) FAIL("measures emoji differently from the app"); state_free(s); }

  for (int i = 1; i < argc; i++) {
    FILE *f = fopen(argv[i], "rb"); const char *name = argv[i];
    if (!f) { FAIL("cannot open"); continue; }
    fseek(f, 0, SEEK_END); size_t n = (size_t)ftell(f); rewind(f); char *b = malloc(n + 1);
    if (fread(b, 1, n, f) != n || n < 1000) FAIL("short recording, %zu bytes", n);
    fclose(f); check(strrchr(name, '/') ? strrchr(name, '/') + 1 : name, b, n); free(b);
  }
  printf(failures ? "%d failures\n" : "state: all passed\n", failures);
  return failures != 0;
}
