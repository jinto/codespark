// What is on a held tab's screen, kept by the same parser that draws it.
//
// A hand-written tracker was tried first. Two reviews found six ways it read
// bytes differently from Ghostty, and each one was a wrong screen or a reply
// typed into the user's program.
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct State State;
typedef struct { uint8_t *bytes; size_t count; } Bytes;   // free(bytes)

/// `reply` gets the answers to queries (DA, cursor position, ...) the program sends.
State *state_new(uint16_t cols, uint16_t rows, void (*reply)(const uint8_t *, size_t));
void state_free(State *);
void state_feed(State *, const void *bytes, size_t count);
void state_resize(State *, uint16_t cols, uint16_t rows);

/// VT bytes that put this screen, its scrollback and its modes on a fresh terminal.
/// Not carried: a cursor the program saved with ESC 7, and all but the top of a
/// screen's stack of kitty keyboard flags.
Bytes state_paint(State *);
