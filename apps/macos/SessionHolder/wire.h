// What a tab's screen (remote.c) and a holder on another machine (holder.c) say to
// each other through ssh, and the byte handling both need.
//
// The server speaks first, in a line of its own; startup files may have printed
// anything before it. SIGN "ready", or "machine" (not the one we know) or
// "failed <reason>". After "ready" both sides speak in frames: <type> <u32 length> <content>.
//   sends 'H' <revision> <mode> <rows> <cols> <16 byte token> <old screen>
//         mode 'n' may start a shell, on whose screen the old one is painted first
//              'a' attaches only; 'r' too, and only while its token is the newest
//         'i' <bytes> | 'w' <rows> <cols> | 'h' heartbeat
//   hears one answer: 'A' <1 if the shell is new>, 'E' the shell has ended,
//         'N' no such shell (another hello may follow), 'V' another revision,
//         'T' taken by another screen, 'F' <reason>. After 'A': 'o' <output>, 'h', and 'E' or 'T' at its end.
#pragma once
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define SIGN "__CODESPARK_REMOTE__ "
#ifndef BEAT_SECONDS
#define BEAT_SECONDS 5
#define SILENCE_SECONDS 15   // a remote screen not heard for this long is gone
#endif
enum { QUEUE = 1 << 20, REVISION = 1, TOKEN = 16, HELLO = 6 + TOKEN, FRAME = 5, LONGEST_FRAME = 8 << 20 };

static inline double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }

static inline bool write_all(int fd, const void *bytes, size_t count) {
  for (const char *p = bytes; count;) {
    ssize_t n = write(fd, p, count);
    if (n > 0) { p += n; count -= (size_t)n; }
    else if (n < 0 && errno == EAGAIN) { struct pollfd f = {.fd = fd, .events = POLLOUT}; if (poll(&f, 1, 2000) <= 0) return false; }
    else if (n == 0 || errno != EINTR) return false;
  }
  return true;
}

static inline bool read_all(int fd, void *bytes, size_t count) {
  for (char *p = bytes; count;) {
    ssize_t n = read(fd, p, count);
    if (n > 0) { p += n; count -= (size_t)n; }
    else if (n == 0 || errno != EINTR) return false;
  }
  return true;
}

typedef struct { char *bytes; size_t start, end, capacity; } Queue;
static inline size_t queued(const Queue *q) { return q->end - q->start; }
static inline void clear(Queue *q) { q->start = q->end = 0; }

static inline void enqueue(Queue *q, const void *bytes, size_t count) {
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

static inline void frame_head(uint8_t head[FRAME], char type, size_t length) {
  head[0] = (uint8_t)type;
  for (int i = 0; i < 4; i++) head[1 + i] = (uint8_t)(length >> (24 - 8 * i));
}
static inline size_t frame_length(const uint8_t *head) { return (size_t)head[1] << 24 | (size_t)head[2] << 16 | (size_t)head[3] << 8 | head[4]; }

static inline void enqueue_frame(Queue *q, char type, const void *bytes, size_t count) {
  uint8_t head[FRAME];
  frame_head(head, type, count);
  enqueue(q, head, sizeof head);
  enqueue(q, bytes, count);
}

static inline bool write_frame(int fd, char type, const void *bytes, size_t count) {
  uint8_t head[FRAME];
  frame_head(head, type, count);
  return write_all(fd, head, sizeof head) && write_all(fd, bytes, count);
}

/// False when the other end is gone.
static inline bool flush_queue(Queue *q, int fd) {
  while (queued(q)) {
    ssize_t n = write(fd, q->bytes + q->start, queued(q));
    if (n > 0) q->start += (size_t)n;
    else if (n < 0 && errno == EINTR) continue;
    else return n < 0 && errno == EAGAIN;
  }
  clear(q);
  return true;
}
