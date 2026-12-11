// The undo log behind Quill's transactions. Before a fallible call, the caller
// opens a transaction by noting the log's length; writes to memory from outside
// the callee save the old bytes first; if the call fails, the caller puts them
// back. Once no fallible call is in progress anywhere on the stack, nothing can
// be undone any more, so the log is emptied.

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  void *addr;
  uint64_t size;
  uint64_t at; // where the old bytes start in `saved`
} Entry;

static Entry *entries;
static uint64_t entry_count, entry_cap;
static unsigned char *saved;
static uint64_t saved_len, saved_cap;
static uint64_t open_calls;

#ifdef QUILL_CHECKS
#include <stdio.h>
// What lies just below the undoing call's frame belongs to calls that have
// returned; the window keeps heap addresses out, so this is only for tests
static void check_live(void *addr, void *frame) {
  unsigned char *a = addr, *f = frame;
  if (a < f + 2 * sizeof(void *) && a + (1 << 20) > f) {
    fprintf(
        stderr,
        "quill: undo would write into the frame of a call that has returned\n");
    abort();
  }
}

// Every transaction was closed, and the log emptied with the last one
__attribute__((destructor)) static void check_closed(void) {
  if (open_calls != 0 || entry_count != 0) {
    fprintf(
        stderr,
        "quill: %llu calls still open and %llu writes still logged at exit\n",
        (unsigned long long)open_calls, (unsigned long long)entry_count);
    abort();
  }
}
#endif

static void *grow(void *p, uint64_t *cap, uint64_t need, uint64_t item) {
  if (need <= *cap)
    return p;
  uint64_t next = *cap ? *cap * 2 : 64;
  while (next < need)
    next *= 2;
  p = realloc(p, next * item);
  if (!p)
    abort();
  *cap = next;
  return p;
}

uint64_t quill_begin(void) {
  open_calls += 1;
  return entry_count;
}

void quill_save(void *addr, uint64_t size) {
  // With no fallible call in progress, no write can be undone
  if (open_calls == 0)
    return;
  entries = grow(entries, &entry_cap, entry_count + 1, sizeof(Entry));
  saved = grow(saved, &saved_cap, saved_len + size, 1);
  memcpy(saved + saved_len, addr, size);
  entries[entry_count++] = (Entry){.addr = addr, .size = size, .at = saved_len};
  saved_len += size;
}

static void close_call(void) {
  open_calls -= 1;
  if (open_calls == 0) {
    entry_count = 0;
    saved_len = 0;
  }
}

// The call succeeded: its changes now belong to whatever transaction is still
// open around it
void quill_end(void) { close_call(); }

// The call failed: put back everything it changed, newest first
void quill_undo(uint64_t mark) {
  while (entry_count > mark) {
    Entry e = entries[--entry_count];
    if (e.size == 0)
      continue;
#ifdef QUILL_CHECKS
    check_live(e.addr, __builtin_frame_address(0));
#endif
    memcpy(e.addr, saved + e.at, e.size);
    saved_len = e.at;
  }
  close_call();
}

// A returning function's locals are gone, so no transaction still open may
// write them back
void quill_forget(void *addr, uint64_t size) {
  unsigned char *start = addr;
  for (uint64_t i = 0; i < entry_count; i++) {
    unsigned char *a = entries[i].addr;
    if (a >= start && a < start + size)
      entries[i].size = 0;
  }
}
