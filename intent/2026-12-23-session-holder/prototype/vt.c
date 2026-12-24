#include <ghostty/vt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/resource.h>
typedef struct { uint8_t *p; size_t n; } Buf;
static void add(Buf *b, const void *p, size_t n) { b->p = realloc(b->p, b->n + n + 1); memcpy(b->p + b->n, p, n); b->n += n; b->p[b->n] = 0; }
#define S(b, s) add(b, s, sizeof(s) - 1)
static void put(GhosttyTerminal t, const void *p, size_t n) { ghostty_terminal_vt_write(t, p, n); }
static GhosttyTerminal mk(void) { GhosttyTerminal t = NULL; if (ghostty_terminal_new(NULL, &t, 120, 40)) { puts("new failed"); exit(1); } size_t m = 10u << 20; if (ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &m)) puts("limit not set"); return t; }
static Buf fmt(GhosttyTerminal t) {
  GhosttyFormatterTerminalOptions o = {.size = sizeof o, .emit = GHOSTTY_FORMATTER_FORMAT_VT, .unwrap = 1};
  o.extra = (GhosttyFormatterTerminalExtra){.size = sizeof o.extra, .modes = 1, .scrolling_region = 1, .tabstops = 0, .pwd = 1, .keyboard = 1,
    .screen = {.size = sizeof o.extra.screen, .cursor = 1, .style = 1, .hyperlink = 1, .protection = 1, .kitty_keyboard = 1, .charsets = 1}};
  GhosttyFormatter f; Buf b = {0}; uint8_t *p = NULL; size_t n = 0;
  if (ghostty_formatter_terminal_new(NULL, &f, t, o) || ghostty_formatter_format_alloc(f, NULL, &p, &n)) { puts("fmt failed"); exit(1); }
  add(&b, p ? p : (uint8_t *)"", n); ghostty_free(NULL, p, n); ghostty_formatter_free(f); return b;
}
static int alt(GhosttyTerminal t) { GhosttyTerminalScreen s = 0; ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &s); return s == GHOSTTY_TERMINAL_SCREEN_ALTERNATE; }
static GhosttyTerminal hidden(GhosttyTerminal t) {          // a copy that has left alt screen
  uint8_t *p; size_t n; GhosttySnapshotDecoder d; GhosttyTerminal c = NULL;
  if (ghostty_snapshot_encode_alloc(t, NULL, &p, &n) || ghostty_snapshot_decoder_new_buf(NULL, &d, p, n) || ghostty_snapshot_decoder_decode(d, &c)) { puts("snapshot failed"); exit(1); }
  ghostty_snapshot_decoder_free(d); ghostty_free(NULL, p, n); put(c, "\x18\x1b[?1049l", 9); return c;
}
static void strip(Buf *b, const char *s) { size_t k = strlen(s); for (uint8_t *q; (q = memmem(b->p, b->n, s, k));) { memmove(q, q + k, b->n - (q - b->p) - k); b->n -= k; } }
static Buf paint(GhosttyTerminal t) {
  Buf o = {0};
  if (alt(t)) { GhosttyTerminal h = hidden(t); o = fmt(h); ghostty_terminal_free(h); strip(&o, "\x1b[?2048h"); S(&o, "\x1b[?1049h\x1b[!p\x1b[H"); }
  Buf s = fmt(t); const char *no[] = {"\x1b[?2026h", "\x1b[?47h", "\x1b[?1047h", "\x1b[?1049h", "\x1b[?2048h"};
  for (int i = 0; i < 5; i++) strip(&s, no[i]);
  add(&o, s.p, s.n); return o;
}
static size_t replies; static void onReply(GhosttyTerminal t, void *u, const uint8_t *d, size_t n) { (void)t; (void)u; (void)d; replies += n; }
static int check(const char *name, const void *p, size_t n) {
  GhosttyTerminal a = mk(), b = mk(); put(a, p, n); Buf o = paint(a);
  ghostty_terminal_set(b, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)onReply); replies = 0;
  put(b, o.p, o.n); size_t clean = replies; GhosttyTerminal r = mk(); ghostty_terminal_set(r, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)onReply); replies = 0; put(r, p, n); size_t raw = replies; ghostty_terminal_free(r);
  Buf x = paint(a), y = paint(b); int same = x.n == y.n && !memcmp(x.p, y.p, x.n);
  printf("%-34s restored=%s alt=%d/%d replies raw/painted=%zu/%zu  in=%zu out=%zu\n", name, same ? "SAME" : "DIFFERENT", alt(a), alt(b), raw, clean, n, o.n);
  if (!same) { size_t i = 0; while (i < x.n && i < y.n && x.p[i] == y.p[i]) i++; size_t s = i > 30 ? i - 30 : 0;
    for (int k = 0; k < 2; k++) { Buf *z = k ? &y : &x; printf("   %s: ", k ? "copy" : "orig"); for (size_t j = s; j < z->n && j < i + 50; j++) printf(z->p[j] < 32 ? "\\x%02x" : "%c", z->p[j]); puts(""); } }
  return !same;
}
#define C(name, s) bad += check(name, s, sizeof(s) - 1)
int main(int c, char **v) {
  int bad = 0;
  C("shell text + style", "one\r\n\x1b[31mred\x1b[0m\r\n$ echo hi");
  C("query hidden in a title", "\x1b]2;title\x1b[6n\a$ ");
  C("DECID, OSC 21, OSC 52", "a\x1bZ\x1b]21;foreground=?\a\x1b]52;c;aGk=\a\x1b]11;?\ab");
  C("1049h then 47l", "main\r\n\x1b[?1049halt\x1b[?47lback");
  C("1002h then 1000l", "\x1b[?1002h\x1b[?1000l$ ");
  C("kitty 0 pushed, hostile pop", "\x1b[>5u\x1b[>0u\x1b[<-100u\x1b[=5u\x1b[>1u$ ");
  C("kitty differs per screen", "\x1b[>1umain\x1b[?1049h\x1b[>5ualt");
  C("alt that never redraws", "shell\r\n\x1b[?1049h\x1b[Hpress any key\x1b[?1000;1006;2004h");
  C("RIS", "old\r\nold\r\n\x1b" "cnew$ ");
  C("origin mode + margins", "\x1b[5;10r\x1b[?6h\x1b[3;4Hx");
  C("soft-wrapped long line", "$ 0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789 end\r\n$ ");
  C("wrapped with wide chars at the edge", "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890\xed\x95\x9c\xea\xb8\x80 x\r\n");
  C("exactly full line then newline", "012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789\r\nnext");
  C("trailing colored blanks", "\x1b[44mab   \x1b[K\x1b[0m\r\nnext");
  C("in-band size reports", "\x1b[?2048h$ ");
  { Buf b = {0}; char l[64]; for (int i = 0; i < 3000; i++) { int k = snprintf(l, 64, "line %d\r\n", i); add(&b, l, k); } S(&b, "$ "); bad += check("3000 lines of scrollback", b.p, b.n); S(&b, "\x1b[?1049hTUI"); bad += check("scrollback hidden under a TUI", b.p, b.n); }
  for (int i = 1; i < c; i++) { FILE *f = fopen(v[i], "rb"); Buf b = {0}; char k[65536]; size_t n; while ((n = fread(k, 1, sizeof k, f))) add(&b, k, n); fclose(f); const char *s = strrchr(v[i], '/'); bad += check(s ? s + 1 : v[i], b.p, b.n); }
  // cost
  Buf b = {0}; char l[160]; while (b.n < (20u << 20)) { int k = snprintf(l, 160, "\x1b[3%dm%zu\x1b[0m the quick brown fox jumps over the lazy dog, again and again\r\n", (int)(b.n % 8), b.n); add(&b, l, k); }
  struct rusage r0, r1; getrusage(RUSAGE_SELF, &r0); GhosttyTerminal t = mk(); clock_t t0 = clock();
  for (size_t i = 0; i < b.n; i += 16384) put(t, b.p + i, b.n - i < 16384 ? b.n - i : 16384);
  double w = (double)(clock() - t0) / CLOCKS_PER_SEC; getrusage(RUSAGE_SELF, &r1); t0 = clock(); Buf o = paint(t);
  printf("cost: 20MB parsed in %.0f ms, memory +%ld MB, repaint %zu KB in %.1f ms\n", w * 1e3, (r1.ru_maxrss - r0.ru_maxrss) >> 20, o.n >> 10, (double)(clock() - t0) / CLOCKS_PER_SEC * 1e3);
  printf("%d different\n", bad); return bad != 0;
}
