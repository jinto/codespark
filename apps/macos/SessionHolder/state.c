#include "state.h"
#include <ghostty/vt.h>
#include <stdlib.h>
#include <string.h>

struct State {
  GhosttyTerminal terminal;
  void (*reply)(const uint8_t *, size_t);
};

static void append(Bytes *to, const void *bytes, size_t count) {
  if (!count) return;
  uint8_t *grown = realloc(to->bytes, to->count + count);
  if (!grown) return;   // a shorter screen beats a dead shell
  memcpy(grown + to->count, bytes, count);
  to->bytes = grown;
  to->count += count;
}
#define APPEND(to, literal) append(to, literal, sizeof(literal) - 1)

static void drop(Bytes *from, const char *sequence) {
  size_t length = strlen(sequence);
  for (uint8_t *at; from->count && (at = memmem(from->bytes, from->count, sequence, length));) {
    from->count -= length;
    memmove(at, at + length, from->count - (size_t)(at - from->bytes));
  }
}

static void on_reply(GhosttyTerminal terminal, void *state, const uint8_t *bytes, size_t count) {
  (void)terminal;
  ((State *)state)->reply(bytes, count);
}

static bool on_size(GhosttyTerminal terminal, void *state, GhosttySizeReportSize *size) {
  (void)state;
  *size = (GhosttySizeReportSize){0};   // cells only: nobody here knows how big one is drawn
  return !ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLS, &size->columns)
      && !ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ROWS, &size->rows);
}

State *state_new(uint16_t cols, uint16_t rows, void (*reply)(const uint8_t *, size_t)) {
  State *state = calloc(1, sizeof *state);
  if (!state || ghostty_terminal_new(NULL, &state->terminal, cols, rows)) { free(state); return NULL; }
  size_t scrollback = 10u << 20;    // what the app's own surfaces keep
  size_t unfinished = 1u << 20;     // off by default, and a snapshot taken mid-sequence needs it
  ghostty_terminal_set(state->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &scrollback);
  ghostty_terminal_set(state->terminal, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &unfinished);
  // The app's surfaces start with this on (grapheme-width-method = unicode).
  // Without it an emoji is a cell narrower here than there, and so is the cursor.
  GhosttyTerminalModeConfig graphemes = {.mode = ghostty_mode_new(2027, false), .value = true};
  ghostty_terminal_set(state->terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &graphemes);
  if (reply) {
    state->reply = reply;
    ghostty_terminal_set(state->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, state);
    ghostty_terminal_set(state->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)on_reply);
    ghostty_terminal_set(state->terminal, GHOSTTY_TERMINAL_OPT_SIZE, (const void *)on_size);
  }
  return state;
}

void state_free(State *state) {
  if (!state) return;
  ghostty_terminal_free(state->terminal);
  free(state);
}

void state_feed(State *state, const void *bytes, size_t count) { ghostty_terminal_vt_write(state->terminal, bytes, count); }
void state_resize(State *state, uint16_t cols, uint16_t rows) {
  if (cols && rows) ghostty_terminal_resize(state->terminal, cols, rows, 0, 0);
}

static int is_alternate(GhosttyTerminal terminal) {
  GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
  ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
  return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
}

static bool mode(GhosttyTerminal terminal, uint16_t number) {
  GhosttyTerminalModeConfig query = {.mode = ghostty_mode_new(number, false)};
  return !ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &query) && query.value;
}

/// Which mouse events the program really gets. Not what the mode bits say:
/// `1002h 1000l` leaves 1002 set and reports nothing. The encoder knows, so ask
/// it what it would send.
static const char *mouse_tracking(GhosttyTerminal terminal) {
  static const struct { GhosttyMouseAction action; bool held; const char *mode; } probes[] = {
    {GHOSTTY_MOUSE_ACTION_MOTION, false, "\x1b[?1003h"}, {GHOSTTY_MOUSE_ACTION_MOTION, true, "\x1b[?1002h"},
    {GHOSTTY_MOUSE_ACTION_RELEASE, true, "\x1b[?1000h"}, {GHOSTTY_MOUSE_ACTION_PRESS, true, "\x1b[?9h"}};
  const char *found = "";
  GhosttyMouseEncoder encoder = NULL;
  GhosttyMouseEvent event = NULL;
  if (!ghostty_mouse_encoder_new(NULL, &encoder) && !ghostty_mouse_event_new(NULL, &event)) {
    GhosttyMouseEncoderSize size = {.size = sizeof size, .screen_width = 800, .screen_height = 480, .cell_width = 10, .cell_height = 20};
    ghostty_mouse_encoder_setopt_from_terminal(encoder, terminal);
    ghostty_mouse_encoder_setopt(encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);
    ghostty_mouse_event_set_position(event, (GhosttyMousePosition){.x = 15, .y = 25});
    for (size_t i = 0; i < sizeof probes / sizeof *probes && !*found; i++) {
      char bytes[64];
      size_t count = 0;
      ghostty_mouse_encoder_setopt(encoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &probes[i].held);
      ghostty_mouse_event_set_action(event, probes[i].action);
      if (probes[i].held) ghostty_mouse_event_set_button(event, GHOSTTY_MOUSE_BUTTON_LEFT);
      else ghostty_mouse_event_clear_button(event);
      if (!ghostty_mouse_encoder_encode(encoder, event, bytes, sizeof bytes, &count) && count) found = probes[i].mode;
    }
  }
  ghostty_mouse_event_free(event);
  ghostty_mouse_encoder_free(encoder);
  return found;
}

/// The active screen only: that is all Ghostty's formatter offers.
static Bytes format(GhosttyTerminal terminal) {
  GhosttyFormatterTerminalOptions options = {
    .size = sizeof options, .emit = GHOSTTY_FORMATTER_FORMAT_VT,
    .unwrap = true,   // or a line folded at the edge comes back as two lines
    .extra = {.size = sizeof options.extra, .modes = true, .scrolling_region = true, .pwd = true, .keyboard = true,
              .screen = {.size = sizeof options.extra.screen, .cursor = true, .style = true, .hyperlink = true,
                         .protection = true, .kitty_keyboard = true, .charsets = true}}};
  Bytes out = {0};
  GhosttyFormatter formatter;
  if (ghostty_formatter_terminal_new(NULL, &formatter, terminal, options)) return out;
  uint8_t *bytes = NULL;
  size_t count = 0;
  if (!ghostty_formatter_format_alloc(formatter, NULL, &bytes, &count)) append(&out, bytes, count);
  ghostty_free(NULL, bytes, count);
  ghostty_formatter_free(formatter);
  // Which screen is up is said by `state_paint`. Synchronized output belongs to
  // the terminal that saw it begin; a new one would freeze waiting for the end.
  // Mouse tracking and wrapping follow at the end of `state_paint`: the first
  // needs more than the bits, and unwrapped lines can't be painted without the
  // second.
  static const char *const not_ours[] = {"\x1b[?2026h", "\x1b[?47h", "\x1b[?1047h", "\x1b[?1049h",
                                         "\x1b[?9h", "\x1b[?1000h", "\x1b[?1002h", "\x1b[?1003h", "\x1b[?7l"};
  for (size_t i = 0; i < sizeof not_ours / sizeof *not_ours; i++) drop(&out, not_ours[i]);
  return out;
}

/// The shell's screen under a full-screen program, read off a copy that has left it.
static Bytes format_hidden_primary(GhosttyTerminal terminal) {
  Bytes out = {0};
  uint8_t *snapshot = NULL;
  size_t count = 0;
  if (ghostty_snapshot_encode_alloc(terminal, NULL, &snapshot, &count)) return out;
  GhosttySnapshotDecoder decoder;
  GhosttyTerminal copy = NULL;
  if (!ghostty_snapshot_decoder_new_buf(NULL, &decoder, snapshot, count)) {
    if (!ghostty_snapshot_decoder_decode(decoder, &copy)) {
      static const char leave[] = "\x18\x1b[?1049l";   // CAN first: the copy may be mid-sequence
      ghostty_terminal_vt_write(copy, (const uint8_t *)leave, sizeof leave - 1);
      out = format(copy);
      ghostty_terminal_free(copy);
    }
    ghostty_snapshot_decoder_free(decoder);
  }
  ghostty_free(NULL, snapshot, count);
  return out;
}

Bytes state_paint(State *state) {
  Bytes out = {0};
  if (is_alternate(state->terminal)) {
    out = format_hidden_primary(state->terminal);
    APPEND(&out, "\x1b[?1049h\x1b[!p\x1b[H");
  }
  Bytes screen = format(state->terminal);
  append(&out, screen.bytes, screen.count);
  free(screen.bytes);
  const char *tracking = mouse_tracking(state->terminal);
  append(&out, tracking, strlen(tracking));
  if (!mode(state->terminal, 7)) APPEND(&out, "\x1b[?7l");

  GhosttyString title = {0};
  ghostty_terminal_get(state->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &title);
  if (title.len) {
    APPEND(&out, "\x1b]2;");
    for (size_t i = 0; i < title.len; i++) {
      uint8_t c = (uint8_t)title.ptr[i];
      if (c >= 0x20 && c != 0x7f) append(&out, &c, 1);   // the program chose this text; it may not end the string
    }
    APPEND(&out, "\x1b\\");
  }

  // The rest of a sequence cut in half is about to arrive live.
  size_t unfinished = 0;
  ghostty_terminal_continuation_buf(state->terminal, NULL, 0, &unfinished);
  uint8_t *bytes = unfinished ? malloc(unfinished) : NULL;
  if (bytes && !ghostty_terminal_continuation_buf(state->terminal, bytes, unfinished, &unfinished)) append(&out, bytes, unfinished);
  free(bytes);
  return out;
}
