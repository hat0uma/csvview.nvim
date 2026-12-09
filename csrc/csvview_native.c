#ifndef _WIN32
#define _POSIX_C_SOURCE 200112L
#endif

#ifdef _WIN32
#define _WIN32_WINNT 0x0602
#include <windows.h>
#define API __declspec(dllexport)
#else
#include <pthread.h>
#define API __attribute__((visibility("default")))
#endif

#if (defined(__x86_64__) || defined(_M_X64)) && (defined(__GNUC__) || defined(__clang__))
#define CSVVIEW_CAN_AVX2 1
#define CSVVIEW_AVX2_TARGET __attribute__((target("avx2,pclmul")))
#include <immintrin.h>
#else
#define CSVVIEW_CAN_AVX2 0
#define CSVVIEW_AVX2_TARGET
#endif

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define CSVVIEW_ABI_VERSION 2u

#define ROWS 1024u
#define WORDS (ROWS / 32u)
#define SLOTS 16u
#define SLOT_INIT_BYTES (256u * 1024u)
#define SLOT_MAX_BYTES (32u * 1024u * 1024u)
#define MAX_WORKERS 8u
#define LOCAL_COLS 32u
#define STACK_COLS 256u
#define FULL UINT32_MAX
#define OFFLINE UINT32_MAX

#define KIND_COMMENT 0u
#define KIND_SINGLE 1u
#define KIND_ML_START 2u
#define KIND_ML_CONT 3u
#define FLAG_TERMINATED 1u

typedef const unsigned char *(*GetLine)(void *, int32_t);
typedef int (*UtfFn)(const unsigned char *);
typedef int (*WidthFn)(int, const unsigned char *);

/* Lazily allocated ONLY for blocks that are non-uniform (comments, multiline, varying nf). */
typedef struct {
  uint32_t nf[ROWS];
  int32_t aux[ROWS];
  int32_t skipped[ROWS];
  uint8_t kind[ROWS];
  uint8_t flags[ROWS];
} BlockLines;

/* Compact hot block (~300 bytes) — stays hot in L1/L2 cache. */
typedef struct {
  int32_t *max;
  uint32_t cap;
  uint32_t nc;
  int32_t small[LOCAL_COLS];
  uint32_t holders[WORDS];
  uint32_t uniform_nf;
  uint32_t nslow;
  uint16_t *slow;
  BlockLines *lines;
  uint8_t uniform;
  uint8_t seam;
  uint8_t oom;
} Block;

typedef struct {
  _Alignas(64) _Atomic uint32_t busy;
  uint32_t block;
  uint32_t cap;
  uint8_t owned;
  uint32_t offsets[ROWS];
  unsigned char *data;
} Slot;

typedef struct {
  Block *blocks;
  uint32_t blocks_cap;
  uint32_t start_lnum;
  uint32_t nrows;
  uint32_t total_lines;
  uint32_t nblocks;
  void *buf;
  GetLine get;
  UtfFn cells;
  UtfFn composed;
  WidthFn width;
  uint8_t *cw;
  const unsigned char *delim;
  uint32_t dlen;
  uint32_t lookahead;
  uint32_t comment_lines;
  const unsigned char *const *comment_prefixes;
  const uint32_t *comment_lens;
  uint32_t ncomments;
  uint8_t has_empty_comment;
  uint8_t comment_first[256];
  unsigned char quote;
  uint8_t use_avx2;
  unsigned char *scratch;
  uint32_t scratch_cap;
  Slot slots[SLOTS];
  _Atomic uint32_t queue[SLOTS];
  unsigned char *ring;
  uint32_t workers;
#ifdef _WIN32
  HANDLE threads[MAX_WORKERS];
  _Alignas(64) _Atomic uint32_t submitted;
  _Alignas(64) _Atomic uint32_t next;
  _Atomic uint32_t ready;
  _Atomic uint32_t stop;
#else
  pthread_t threads[MAX_WORKERS];
  pthread_mutex_t mu;
  pthread_cond_t cv_work;
  pthread_cond_t cv_slot;
  uint32_t submitted;
  uint32_t next;
  uint32_t stop;
#endif
} Engine;

#ifdef _WIN32
_Static_assert(sizeof(_Atomic uint32_t) == sizeof(uint32_t), "WaitOnAddress size");

static inline void wait_value(_Atomic uint32_t *addr, uint32_t old) {
  WaitOnAddress((volatile void *)addr, &old, sizeof(old), INFINITE);
}
#endif

static inline uint32_t low_bits(unsigned count) {
  return count >= 32u ? FULL : (UINT32_C(1) << count) - 1u;
}

static inline unsigned char logical_byte(unsigned char c) {
  return c == 10 ? 0 : c;
}

static inline unsigned decode_bmp(const unsigned char *s, unsigned left, unsigned *cp) {
  unsigned a = s[0];
  if (a >= 0xc2 && a <= 0xdf && left >= 2 && (s[1] & 0xc0) == 0x80) {
    *cp = ((a & 0x1fu) << 6) | (s[1] & 0x3fu);
    return 2;
  }
  if (a >= 0xe0 && a <= 0xef && left >= 3 && (s[1] & 0xc0) == 0x80 && (s[2] & 0xc0) == 0x80) {
    unsigned value = ((a & 0x0fu) << 12) | ((s[1] & 0x3fu) << 6) | (s[2] & 0x3fu);
    if (value >= 0x800u && (value < 0xd800u || value > 0xdfffu)) {
      *cp = value;
      return 3;
    }
  }
  return 0;
}

static inline bool is_safe_bmp_range(unsigned cp) {
  if (cp < 0xA0u) return false;
  if (cp >= 0x1100u && cp <= 0x11FFu) return false;
  if (cp >= 0x2000u && cp <= 0x206Fu) return false;
  if (cp >= 0xA960u && cp <= 0xA97Fu) return false;
  if (cp >= 0xD7B0u && cp <= 0xD7FFu) return false;
  if (cp >= 0xFE00u && cp <= 0xFE0Fu) return false;
  if (cp == 0xFEFFu || cp >= 0xFFF0u) return false;
  return true;
}

static uint8_t learn_bmp(Engine *e, unsigned cp, const unsigned char *seq, unsigned size) {
  uint8_t v = 255;
  if (is_safe_bmp_range(cp)) {
    unsigned char probe[8];
    probe[0] = 'a';
    memcpy(probe + 1, seq, size);
    probe[1 + size] = 'a';
    probe[2 + size] = 0;
    int cells = e->cells(probe + 1);
    if (cells > 0 && cells <= 4 && e->composed(probe) == 1 &&
        e->composed(probe + 1) == (int)size) {
      probe[1 + size] = 0;
      if (e->width(0, probe + 1) == cells) {
        v = (uint8_t)(cells + 1);
      }
    }
  }
  e->cw[cp] = v;
  return v;
}

static void prewarm_line(Engine *e, const unsigned char *s, uint32_t n) {
  for (uint32_t i = 0; i < n;) {
    if (s[i] < 128) {
      ++i;
      continue;
    }
    unsigned cp;
    unsigned size = decode_bmp(s + i, n - i, &cp);
    if (!size) {
      ++i;
      continue;
    }
    if (e->cw[cp] == 0) {
      learn_bmp(e, cp, s + i, size);
    }
    i += size;
  }
}

static inline bool is_comment_line(const Engine *e, uint32_t lnum, const unsigned char *s) {
  if (e->comment_lines && lnum <= e->comment_lines) {
    return true;
  }
  if (!e->ncomments) {
    return false;
  }
  if (e->has_empty_comment) {
    return true;
  }
  unsigned char b0 = s[0];
  if (!b0 || !e->comment_first[b0]) {
    return false;
  }
  for (uint32_t k = 0; k < e->ncomments; ++k) {
    const unsigned char *pfx = e->comment_prefixes[k];
    uint32_t plen = e->comment_lens[k];
    if (pfx[0] != b0) {
      continue;
    }
    uint32_t j = 1;
    while (j < plen && s[j] == pfx[j]) {
      ++j;
    }
    if (j == plen) {
      return true;
    }
  }
  return false;
}

static bool ensure_cols(Block *b, uint32_t need) {
  if (need <= b->cap) {
    return true;
  }
  uint64_t cap = (uint64_t)b->cap * 2u;
  if (cap < need) {
    cap = need;
  }
  if (cap > UINT32_MAX || cap > SIZE_MAX / sizeof(int32_t)) {
    b->oom = 1;
    return false;
  }
  int32_t *next = malloc((size_t)cap * sizeof(*next));
  if (!next) {
    b->oom = 1;
    return false;
  }
  memcpy(next, b->max, b->cap * sizeof(*next));
  for (uint32_t k = b->cap; k < (uint32_t)cap; ++k) {
    next[k] = -1;
  }
  if (b->max != b->small) {
    free(b->max);
  }
  b->max = next;
  b->cap = (uint32_t)cap;
  return true;
}

static bool ensure_block_lines(Block *b, uint32_t filled_uniform_rows) {
  if (!b->lines) {
    b->lines = malloc(sizeof(BlockLines));
    if (!b->lines) {
      b->oom = 1;
      return false;
    }
  }
  if (b->uniform && filled_uniform_rows > 0) {
    BlockLines *bl = b->lines;
    uint32_t unf = b->uniform_nf;
    for (uint32_t r = 0; r < filled_uniform_rows; ++r) {
      bl->nf[r] = unf;
      bl->aux[r] = 0;
      bl->skipped[r] = 0;
      bl->kind[r] = KIND_SINGLE;
      bl->flags[r] = FLAG_TERMINATED;
    }
  }
  b->uniform = 0;
  return true;
}

static inline void record_slow(Block *b, uint32_t row) {
  if (!b->slow) {
    b->slow = malloc(ROWS * sizeof(uint16_t));
    if (!b->slow) {
      b->oom = 1;
      return;
    }
  }
  b->slow[b->nslow++] = (uint16_t)row;
}

static void reset_block(Block *b) {
  memset(b->max, 0xFF, (size_t)b->cap * sizeof(*b->max));
  memset(b->holders, 0, sizeof(b->holders));
  b->nc = 0;
  b->nslow = 0;
  b->uniform = 1;
  b->uniform_nf = 0;
  b->seam = 0;
  b->oom = 0;
}

static inline void update_width(Block *b, uint32_t col, int32_t value, bool *holder) {
  int32_t old = b->max[col];
  *holder |= (value >= old);
  if (value > old) {
    b->max[col] = value;
  }
}

static inline bool finish_row_single(Block *b, uint32_t row, uint32_t nf, bool holder) {
  b->holders[row / 32u] |= (uint32_t)holder << (row % 32u);
  if (nf > b->nc) {
    b->nc = nf;
  }
  if (b->uniform) {
    if (row == 0) {
      b->uniform_nf = nf;
      return true;
    }
    if (nf == b->uniform_nf) {
      return true;
    }
    if (!ensure_block_lines(b, row)) {
      return false;
    }
  }
  BlockLines *bl = b->lines;
  bl->nf[row] = nf;
  bl->aux[row] = 0;
  bl->skipped[row] = 0;
  bl->kind[row] = KIND_SINGLE;
  bl->flags[row] = FLAG_TERMINATED;
  return true;
}

static inline bool finish_row_general(Block *b, uint32_t row, uint32_t base, uint32_t nf,
                                      uint8_t kind, int32_t aux, uint8_t flags, bool holder) {
  if (kind == KIND_SINGLE && flags == FLAG_TERMINATED && base == 0 && aux == 0) {
    return finish_row_single(b, row, nf, holder);
  }
  b->holders[row / 32u] |= (uint32_t)holder << (row % 32u);
  if (nf > 0) {
    uint32_t end = base + nf;
    if (end > b->nc) {
      b->nc = end;
    }
  }
  if (!ensure_block_lines(b, row)) {
    return false;
  }
  BlockLines *bl = b->lines;
  bl->nf[row] = nf;
  bl->aux[row] = aux;
  bl->skipped[row] = (int32_t)base;
  bl->kind[row] = kind;
  bl->flags[row] = flags;
  return true;
}

enum { FAST_OK, FAST_SLOW, FAST_SEAM };

static inline uint32_t block_count(const Engine *e, uint32_t block) {
  uint32_t left = e->nrows - block * ROWS;
  return left < ROWS ? left : ROWS;
}

/* Worker-safe BMP width calculation for a field containing non-ASCII bytes.
 * Returns FULL if any control byte, tab, invalid/4-byte UTF-8, or unknown/unsafe codepoint. */
static inline uint32_t field_width_worker(const unsigned char *s, uint32_t start, uint32_t end,
                                          const uint8_t *cw) {
  uint32_t w = 0;
  uint32_t i = start;
  while (i < end) {
    unsigned char b = s[i];
    if (b < 0x80u) {
      if (b < 0x20u || b == 0x7Fu) {
        return FULL;
      }
      ++w;
      ++i;
    } else {
      unsigned cp;
      unsigned size = decode_bmp(s + i, end - i, &cp);
      if (!size) {
        return FULL;
      }
      uint8_t tag = cw[cp];
      if (!tag || tag == 255) {
        return FULL;
      }
      w += (uint32_t)(tag - 1u);
      i += size;
    }
  }
  return w;
}

/* =========================================================================
 * AVX2 + PCLMULQDQ functions — strictly isolated with target("avx2,pclmul")
 * so NO YMM/AVX2 instructions are emitted into baseline fallback code.
 * Supports UNLIMITED line lengths and UNLIMITED column counts!
 * ========================================================================= */
#if CSVVIEW_CAN_AVX2
static inline const unsigned char *align_down32(const unsigned char *p) {
  return (const unsigned char *)((uintptr_t)p & ~(uintptr_t)31);
}

static inline void copy_small(unsigned char *dst, const unsigned char *src, unsigned n) {
  if (n >= 16) {
    memcpy(dst, src, 16);
    memcpy(dst + n - 16, src + n - 16, 16);
  } else if (n >= 8) {
    memcpy(dst, src, 8);
    memcpy(dst + n - 8, src + n - 8, 8);
  } else if (n >= 4) {
    memcpy(dst, src, 4);
    memcpy(dst + n - 4, src + n - 4, 4);
  } else if (n >= 2) {
    memcpy(dst, src, 2);
    memcpy(dst + n - 2, src + n - 2, 2);
  } else {
    *dst = *src;
  }
}

CSVVIEW_AVX2_TARGET
static uint32_t copy_line_avx2(unsigned char *dst, uint32_t capacity, const unsigned char *src) {
  const unsigned char *p = align_down32(src);
  unsigned lead = (unsigned)(src - p);
  const __m256i zero = _mm256_setzero_si256();
  __m256i v = _mm256_load_si256((const __m256i *)p);
  uint32_t nul = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, zero)) & ~low_bits(lead);
  unsigned count = (nul ? (unsigned)__builtin_ctz(nul) + 1u : 32u) - lead;
  if (count > capacity) {
    return 0;
  }
  copy_small(dst, src, count);
  if (nul) {
    return count;
  }

  uint32_t used = count;
  for (p += 32;; p += 32) {
    v = _mm256_load_si256((const __m256i *)p);
    nul = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, zero));
    count = nul ? (unsigned)__builtin_ctz(nul) + 1u : 32u;
    if (count > capacity - used) {
      return 0;
    }
    if (nul) {
      copy_small(dst + used, p, count);
      return used + count;
    }
    _mm256_storeu_si256((__m256i *)(dst + used), v);
    used += 32u;
  }
}

CSVVIEW_AVX2_TARGET
static unsigned scan_vec_avx2(const Engine *e, Block *b, uint32_t row, const unsigned char *line) {
  const unsigned char *a = align_down32(line);
  uint32_t line_start = (uint32_t)(line - a);
  uint32_t live = ~low_bits(line_start);
  uint32_t carry = 0;

  const __m256i zero = _mm256_setzero_si256();
  const __m256i vdelim = _mm256_set1_epi8((char)e->delim[0]);
  const __m256i vquote = _mm256_set1_epi8((char)e->quote);
  const __m256i min_ascii = _mm256_set1_epi8(32);
  const __m256i del_ascii = _mm256_set1_epi8(127);
  const __m128i ones = _mm_set1_epi8(-1);

  uint32_t stack_widths[STACK_COLS];
  uint32_t nf = 0;
  uint32_t field_start = line_start;
  bool field_bad = false;
  bool holder = false;
  bool flushed_to_block = false;
  uint32_t vec_base = 0;

  for (;; vec_base += 32u) {
    __m256i bytes = _mm256_load_si256((const __m256i *)(a + vec_base));
    uint32_t nul = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(bytes, zero)) & live;
    uint32_t end_in_vec = 32u;
    if (nul) {
      end_in_vec = (unsigned)__builtin_ctz(nul);
      live &= low_bits(end_in_vec);
    }

    uint32_t quotes = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(bytes, vquote)) & live;
    uint32_t inside = carry;
    if (quotes) {
      __m128i input = _mm_cvtsi32_si128((int)quotes);
      inside ^= (uint32_t)_mm_cvtsi128_si32(_mm_clmulepi64_si128(input, ones, 0));
    }
    carry = 0u - (inside >> 31);

    uint32_t delim_mask =
        (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(bytes, vdelim)) & live & ~inside;
    __m256i abnormal =
        _mm256_or_si256(_mm256_cmpgt_epi8(min_ascii, bytes), _mm256_cmpeq_epi8(del_ascii, bytes));
    uint32_t bad_mask = (uint32_t)_mm256_movemask_epi8(abnormal) & live;

    while (delim_mask) {
      unsigned dpos = (unsigned)__builtin_ctz(delim_mask);
      uint32_t field_end = vec_base + dpos;
      unsigned cur_in_vec = field_start > vec_base ? (field_start - vec_base) : 0u;
      uint32_t seg_bad = bad_mask & (low_bits(dpos) & ~low_bits(cur_in_vec));
      uint32_t w;
      if (field_bad || seg_bad) {
        w = field_width_worker(a, field_start, field_end, e->cw);
        if (w == FULL) {
          return FAST_SLOW;
        }
      } else {
        w = field_end - field_start;
      }

      if (!flushed_to_block) {
        if (nf < STACK_COLS) {
          stack_widths[nf++] = w;
        } else {
          if (!ensure_cols(b, nf + 1u)) {
            return FAST_SLOW;
          }
          for (uint32_t c = 0; c < nf; ++c) {
            update_width(b, c, (int32_t)stack_widths[c], &holder);
          }
          update_width(b, nf, (int32_t)w, &holder);
          ++nf;
          flushed_to_block = true;
        }
      } else {
        if (!ensure_cols(b, nf + 1u)) {
          return FAST_SLOW;
        }
        update_width(b, nf, (int32_t)w, &holder);
        ++nf;
      }

      field_start = field_end + 1u;
      field_bad = false;
      delim_mask &= delim_mask - 1u;
    }

    if (nul) {
      if (carry) {
        return FAST_SEAM;
      }
      uint32_t length = vec_base + end_in_vec;
      if (line_start == length) {
        finish_row_single(b, row, 0, false);
        return FAST_OK;
      }
      unsigned cur_in_vec = field_start > vec_base ? (field_start - vec_base) : 0u;
      uint32_t seg_bad =
          cur_in_vec < end_in_vec ? (bad_mask & (low_bits(end_in_vec) & ~low_bits(cur_in_vec))) : 0u;
      uint32_t w;
      if (field_bad || seg_bad) {
        w = field_width_worker(a, field_start, length, e->cw);
        if (w == FULL) {
          return FAST_SLOW;
        }
      } else {
        w = length - field_start;
      }

      if (!flushed_to_block) {
        if (!ensure_cols(b, nf + 1u)) {
          return FAST_SLOW;
        }
        for (uint32_t c = 0; c < nf; ++c) {
          update_width(b, c, (int32_t)stack_widths[c], &holder);
        }
        update_width(b, nf, (int32_t)w, &holder);
        ++nf;
      } else {
        if (!ensure_cols(b, nf + 1u)) {
          return FAST_SLOW;
        }
        update_width(b, nf, (int32_t)w, &holder);
        ++nf;
      }
      finish_row_single(b, row, nf, holder);
      return FAST_OK;
    }

    unsigned cur_in_vec = field_start > vec_base ? (field_start - vec_base) : 0u;
    if (cur_in_vec < 32u && (bad_mask & ~low_bits(cur_in_vec))) {
      field_bad = true;
    }
    live = FULL;
  }
}
#endif

/* =========================================================================
 * Portable scalar baseline code (zero AVX2 instructions!)
 * ========================================================================= */
static uint32_t copy_line_scalar(unsigned char *dst, uint32_t capacity, const unsigned char *src) {
  size_t len = strlen((const char *)src);
  if (len + 1 > capacity) {
    return 0;
  }
  memcpy(dst, src, len + 1);
  return (uint32_t)(len + 1);
}

static inline uint32_t copy_line(const Engine *e, unsigned char *dst, uint32_t cap,
                                 const unsigned char *src) {
#if CSVVIEW_CAN_AVX2
  if (e->use_avx2) {
    return copy_line_avx2(dst, cap, src);
  }
#endif
  (void)e;
  return copy_line_scalar(dst, cap, src);
}

static bool grow_slot(Slot *slot, uint32_t min_cap) {
  if (min_cap > SLOT_MAX_BYTES) {
    return false;
  }
  uint64_t cap = (uint64_t)slot->cap * 2u;
  if (cap < min_cap) {
    cap = min_cap;
  }
  if (cap > SLOT_MAX_BYTES) {
    cap = SLOT_MAX_BYTES;
  }
  unsigned char *buf = malloc((size_t)cap);
  if (!buf) {
    return false;
  }
  memcpy(buf, slot->data, slot->cap);
  if (slot->owned) {
    free(slot->data);
  }
  slot->data = buf;
  slot->cap = (uint32_t)cap;
  slot->owned = 1;
  return true;
}

static void pack_slot_block(const Engine *e, Slot *slot, uint32_t block_idx) {
  slot->block = block_idx;
  uint32_t n = block_count(e, block_idx);
  uint32_t used = 0;
  uint32_t base_lnum = e->start_lnum + block_idx * ROWS;
  for (uint32_t row = 0; row < n; ++row) {
    const unsigned char *s = e->get(e->buf, (int32_t)(base_lnum + row));
    uint32_t copied = copy_line(e, slot->data + used, slot->cap - used, s);
    if (!copied) {
      size_t need = strlen((const char *)s) + 1u;
      if (need <= SLOT_MAX_BYTES - used && grow_slot(slot, (uint32_t)(used + need))) {
        copied = copy_line(e, slot->data + used, slot->cap - used, s);
      }
    }
    slot->offsets[row] = copied ? used : OFFLINE;
    used += copied;
  }
}

static void prewarm(Engine *e) {
  uint32_t count = e->nrows < 32u ? e->nrows : 32u;
  for (uint32_t r = 0; r < count; ++r) {
    const unsigned char *s = e->get(e->buf, (int32_t)(e->start_lnum + r));
    uint32_t n = (uint32_t)strlen((const char *)s);
    prewarm_line(e, s, n);
  }
}

static uint32_t fallback_width(Engine *e, const unsigned char *line, uint32_t start, uint32_t end) {
  uint32_t n = end - start;
  if (end > INT32_MAX || n == UINT32_MAX) {
    return FULL;
  }
  if (n >= e->scratch_cap) {
    uint64_t cap = (uint64_t)n + 1u;
    if (cap < (uint64_t)e->scratch_cap * 2u) {
      cap = (uint64_t)e->scratch_cap * 2u;
    }
    if (cap > UINT32_MAX) {
      return FULL;
    }
    unsigned char *scratch = realloc(e->scratch, (size_t)cap);
    if (!scratch) {
      return FULL;
    }
    e->scratch = scratch;
    e->scratch_cap = (uint32_t)cap;
  }
  memcpy(e->scratch, line + start, n);
  unsigned char *embedded_nul = memchr(e->scratch, 10, n);
  if (embedded_nul) {
    *embedded_nul = 0;
  }
  e->scratch[n] = 0;
  int cells = e->width((int)start, e->scratch);
  return cells >= (int)start ? (uint32_t)(cells - (int)start) : FULL;
}

static uint32_t scalar_field_width(Engine *e, const unsigned char *line, uint32_t start,
                                   uint32_t end, bool can_call_nvim) {
  uint32_t w = 0;
  uint32_t i = start;
  while (i < end) {
    unsigned char b = line[i];
    if (b < 0x80u) {
      if (b < 0x20u || b == 0x7Fu) {
        return can_call_nvim ? fallback_width(e, line, start, end) : FULL;
      }
      ++w;
      ++i;
    } else {
      unsigned cp;
      unsigned size = decode_bmp(line + i, end - i, &cp);
      if (!size) {
        return can_call_nvim ? fallback_width(e, line, start, end) : FULL;
      }
      uint8_t tag = e->cw[cp];
      if (!tag) {
        if (!can_call_nvim) {
          return FULL;
        }
        tag = learn_bmp(e, cp, line + i, size);
      }
      if (tag == 255) {
        return can_call_nvim ? fallback_width(e, line, start, end) : FULL;
      }
      w += (uint32_t)(tag - 1u);
      i += size;
    }
  }
  return w;
}

static bool scalar_field(Engine *e, Block *b, const unsigned char *line, uint32_t start,
                         uint32_t end, uint32_t col, bool *holder) {
  uint32_t w = scalar_field_width(e, line, start, end, true);
  if (w == FULL || col == FULL || !ensure_cols(b, col + 1u)) {
    return false;
  }
  update_width(b, col, (int32_t)w, holder);
  return true;
}

static bool scan_scalar_line(Engine *e, Block *b, const unsigned char *line, uint32_t base,
                             bool *in_quote, uint32_t *nf, bool *holder) {
  uint32_t n = (uint32_t)strlen((const char *)line);
  uint32_t start = 0, pos = 0;
  bool quoted = *in_quote;
  *nf = 0;
  *holder = false;
  if (n == 0 && !quoted) {
    return true;
  }
  while (pos < n) {
    unsigned char c = logical_byte(line[pos]);
    if (c == e->quote) {
      if (quoted && pos + 1u < n && logical_byte(line[pos + 1u]) == c) {
        pos += 2u;
        continue;
      }
      quoted = !quoted;
    } else if (!quoted && c == e->delim[0] && e->dlen <= n - pos) {
      uint32_t j = 1;
      while (j < e->dlen && logical_byte(line[pos + j]) == e->delim[j]) {
        ++j;
      }
      if (j == e->dlen) {
        if (base >= FULL - *nf || !scalar_field(e, b, line, start, pos, base + *nf, holder)) {
          return false;
        }
        ++*nf;
        pos += j;
        start = pos;
        continue;
      }
    }
    ++pos;
  }
  if (base >= FULL - *nf || !scalar_field(e, b, line, start, n, base + *nf, holder)) {
    return false;
  }
  ++*nf;
  *in_quote = quoted;
  return true;
}

static unsigned scan_row_worker_scalar(const Engine *e, Block *b, uint32_t row,
                                       const unsigned char *line) {
  uint32_t n = (uint32_t)strlen((const char *)line);
  if (n == 0) {
    finish_row_single(b, row, 0, false);
    return FAST_OK;
  }
  uint32_t widths[STACK_COLS];
  uint32_t nf = 0, start = 0, pos = 0;
  bool quoted = false, holder = false, flushed = false;
  unsigned char d0 = e->delim[0], q = e->quote;
  while (pos < n) {
    unsigned char c = line[pos];
    if (c == q) {
      if (quoted && pos + 1u < n && line[pos + 1u] == q) {
        pos += 2u;
        continue;
      }
      quoted = !quoted;
    } else if (!quoted && c == d0) {
      uint32_t w = field_width_worker(line, start, pos, e->cw);
      if (w == FULL) return FAST_SLOW;
      if (!flushed) {
        if (nf < STACK_COLS) {
          widths[nf++] = w;
        } else {
          if (!ensure_cols(b, nf + 1u)) return FAST_SLOW;
          for (uint32_t col = 0; col < nf; ++col) update_width(b, col, (int32_t)widths[col], &holder);
          update_width(b, nf++, (int32_t)w, &holder);
          flushed = true;
        }
      } else {
        if (!ensure_cols(b, nf + 1u)) return FAST_SLOW;
        update_width(b, nf++, (int32_t)w, &holder);
      }
      start = pos + 1u;
    }
    ++pos;
  }
  if (quoted) return FAST_SEAM;
  uint32_t w = field_width_worker(line, start, n, e->cw);
  if (w == FULL) return FAST_SLOW;
  if (!flushed) {
    if (!ensure_cols(b, nf + 1u)) return FAST_SLOW;
    for (uint32_t col = 0; col < nf; ++col) update_width(b, col, (int32_t)widths[col], &holder);
    update_width(b, nf++, (int32_t)w, &holder);
  } else {
    if (!ensure_cols(b, nf + 1u)) return FAST_SLOW;
    update_width(b, nf++, (int32_t)w, &holder);
  }
  finish_row_single(b, row, nf, holder);
  return FAST_OK;
}

static void scan_block(const Engine *e, uint32_t index, const Slot *slot) {
  Block *b = &e->blocks[index];
  reset_block(b);
  uint32_t n = block_count(e, index);
  uint32_t base_lnum = e->start_lnum + index * ROWS;
  bool check_comments = (e->comment_lines != 0 || e->ncomments != 0);

  for (uint32_t row = 0; row < n; ++row) {
    const unsigned char *s = NULL;
    if (!slot) {
      s = e->get(e->buf, (int32_t)(base_lnum + row));
    } else if (slot->offsets[row] != OFFLINE) {
      s = slot->data + slot->offsets[row];
    }
    if (!s) {
      record_slow(b, row);
      continue;
    }
    if (check_comments && is_comment_line(e, base_lnum + row, s)) {
      if (!finish_row_general(b, row, 0, 0, KIND_COMMENT, 0, 0, false)) {
        return;
      }
      continue;
    }
    unsigned result;
#if CSVVIEW_CAN_AVX2
    if (e->use_avx2) {
      result = scan_vec_avx2(e, b, row, s);
    } else {
      result = scan_row_worker_scalar(e, b, row, s);
    }
#else
    result = scan_row_worker_scalar(e, b, row, s);
#endif
    if (b->oom) {
      return;
    }
    if (result != FAST_OK) {
      record_slow(b, row);
      if (result == FAST_SEAM) {
        b->seam = 1;
      }
    }
  }
}

static bool repair_block(Engine *e, uint32_t index) {
  Block *b = &e->blocks[index];
  if (b->oom) {
    return false;
  }
  uint32_t slow_mask[WORDS] = {0};
  uint32_t base_lnum = e->start_lnum + index * ROWS;
  for (uint32_t k = 0; k < b->nslow; ++k) {
    unsigned i = b->slow[k];
    slow_mask[i / 32u] |= UINT32_C(1) << (i % 32u);
    const unsigned char *s = e->get(e->buf, (int32_t)(base_lnum + i));
    prewarm_line(e, s, (uint32_t)strlen((const char *)s));
  }
  reset_block(b);
  uint32_t n = block_count(e, index);
  bool check_comments = (e->comment_lines != 0 || e->ncomments != 0);
  for (uint32_t row = 0; row < n; ++row) {
    const unsigned char *s = e->get(e->buf, (int32_t)(base_lnum + row));
    if (check_comments && is_comment_line(e, base_lnum + row, s)) {
      if (!finish_row_general(b, row, 0, 0, KIND_COMMENT, 0, 0, false)) {
        return false;
      }
      continue;
    }
#if CSVVIEW_CAN_AVX2
    if (e->use_avx2 && !(slow_mask[row / 32u] & (UINT32_C(1) << (row % 32u))) &&
        scan_vec_avx2(e, b, row, s) == FAST_OK) {
      if (b->oom) return false;
      continue;
    }
#endif
    bool quoted = false, holder = false;
    uint32_t nf = 0;
    if (!scan_scalar_line(e, b, s, 0, &quoted, &nf, &holder)) {
      return false;
    }
    if (quoted) {
      b->seam = 1;
      return true;
    }
    if (!finish_row_single(b, row, nf, holder)) {
      return false;
    }
  }
  return !b->oom;
}

/* Localized serial record scan starting at `start_block` (row 0, quoted = false).
 * If `can_rejoin` is true, stops as soon as `quoted == false` at a clean block boundary
 * so already-computed parallel AVX2 blocks after the multiline seam are preserved!
 * Sets `*out_next_block` to the next unverified block, and `*out_scanned` to total valid rows
 * if a multiline record stayed open across a non-EOF slice boundary. */
static bool scan_records_from(Engine *e, uint32_t start_block, bool can_rejoin,
                              uint32_t *out_next_block, uint32_t *out_scanned) {
  bool quoted = false;
  uint32_t first = start_block * ROWS;
  uint32_t base = 0;
  bool check_comments = (e->comment_lines != 0 || e->ncomments != 0);
  uint32_t start_row = start_block * ROWS;

  for (uint32_t i = start_row; i < e->nrows; ++i) {
    uint32_t bidx = i / ROWS;
    uint32_t row = i % ROWS;
    if (row == 0) {
      if (can_rejoin && bidx > start_block && !quoted) {
        *out_next_block = bidx;
        return true;
      }
      reset_block(&e->blocks[bidx]);
    }
    Block *b = &e->blocks[bidx];
    uint32_t lnum = e->start_lnum + i;
    const unsigned char *s = e->get(e->buf, (int32_t)lnum);
    bool incoming = quoted;
    if (!incoming) {
      if (check_comments && is_comment_line(e, lnum, s)) {
        if (!finish_row_general(b, row, 0, 0, KIND_COMMENT, 0, 0, false)) {
          return false;
        }
        continue;
      }
      first = i;
      base = 0;
    }
    bool holder = false;
    uint32_t nf = 0;
    if (!scan_scalar_line(e, b, s, base, &quoted, &nf, &holder)) {
      return false;
    }
    if (!incoming && !quoted) {
      if (!finish_row_single(b, row, nf, holder)) {
        return false;
      }
      continue;
    }

    bool at_eof = (lnum >= e->total_lines);
    bool hit_limit = quoted && (at_eof || (i - first >= e->lookahead));
    bool still_open = quoted && !hit_limit;

    /* If a multiline record stays open past the end of a non-EOF slice, stop cleanly at the
     * block boundary before `first` so the caller hands that seam to Lua's record scanner. */
    if (still_open && i + 1u >= e->nrows) {
      *out_scanned = (first / ROWS) * ROWS;
      *out_next_block = e->nblocks;
      return true;
    }

    if (!still_open) {
      uint8_t flags = hit_limit ? 0u : FLAG_TERMINATED;
      uint32_t span = i - first;
      if (span == 0) {
        if (!finish_row_general(b, row, 0, nf, KIND_SINGLE, 0, flags, holder)) {
          return false;
        }
      } else {
        Block *fb = &e->blocks[first / ROWS];
        uint32_t frow = first % ROWS;
        if (!fb->lines) {
          return false;
        }
        fb->lines->aux[frow] = (int32_t)span;
        fb->lines->flags[frow] = flags;
        for (uint32_t k = first + 1u; k < i; ++k) {
          Block *kb = &e->blocks[k / ROWS];
          if (!kb->lines) {
            return false;
          }
          kb->lines->flags[k % ROWS] = flags;
        }
        if (!finish_row_general(b, row, base, nf, KIND_ML_CONT, (int32_t)span, flags, holder)) {
          return false;
        }
      }
      quoted = false;
      base = 0;
    } else {
      uint8_t kind = incoming ? KIND_ML_CONT : KIND_ML_START;
      int32_t aux = incoming ? (int32_t)(i - first) : 0;
      if (!finish_row_general(b, row, base, nf, kind, aux, FLAG_TERMINATED, holder)) {
        return false;
      }
      base = base + (nf > 0 ? nf - 1u : 0u);
    }
  }
  *out_next_block = e->nblocks;
  return true;
}

#ifdef _WIN32
static DWORD WINAPI worker_main(void *arg) {
  Engine *e = (Engine *)arg;
  atomic_fetch_add_explicit(&e->ready, 1, memory_order_release);
  WakeByAddressSingle((void *)&e->ready);
  for (;;) {
    uint32_t next = atomic_load_explicit(&e->next, memory_order_acquire);
    uint32_t tail = atomic_load_explicit(&e->submitted, memory_order_acquire);
    if (atomic_load_explicit(&e->stop, memory_order_acquire)) {
      break;
    }
    if (next == tail) {
      wait_value(&e->submitted, tail);
      continue;
    }
    uint32_t slot_idx = atomic_load_explicit(&e->queue[next % SLOTS], memory_order_acquire);
    if (!atomic_compare_exchange_weak_explicit(&e->next, &next, next + 1u, memory_order_acq_rel,
                                               memory_order_relaxed)) {
      continue;
    }
    Slot *slot = &e->slots[slot_idx];
    scan_block(e, slot->block, slot);
    atomic_store_explicit(&slot->busy, 0, memory_order_release);
    WakeByAddressSingle((void *)&slot->busy);
  }
  return 0;
}

static inline void wait_slot(Slot *s) {
  while (atomic_load_explicit(&s->busy, memory_order_acquire)) {
    wait_value(&s->busy, 1);
  }
}

static inline uint32_t acquire_free_slot(Engine *e, uint32_t *hint) {
  for (;;) {
    uint32_t h = *hint;
    for (uint32_t k = 0; k < SLOTS; ++k) {
      uint32_t idx = (h + k) % SLOTS;
      if (!atomic_load_explicit(&e->slots[idx].busy, memory_order_acquire)) {
        *hint = (idx + 1u) % SLOTS;
        return idx;
      }
    }
    wait_slot(&e->slots[h]);
  }
}

static void run_pipeline(Engine *e) {
  uint32_t ticket = atomic_load_explicit(&e->submitted, memory_order_relaxed);
  uint32_t hint = 0;
  for (uint32_t i = 0; i < e->nblocks; ++i) {
    uint32_t slot_idx = acquire_free_slot(e, &hint);
    Slot *slot = &e->slots[slot_idx];
    pack_slot_block(e, slot, i);
    atomic_store_explicit(&slot->busy, 1, memory_order_relaxed);
    atomic_store_explicit(&e->queue[ticket % SLOTS], slot_idx, memory_order_release);
    atomic_store_explicit(&e->submitted, ++ticket, memory_order_release);
    WakeByAddressSingle((void *)&e->submitted);
  }
  for (unsigned i = 0; i < SLOTS; ++i) {
    wait_slot(&e->slots[i]);
  }
}
#else
static void *worker_main(void *arg) {
  Engine *e = (Engine *)arg;
  for (;;) {
    pthread_mutex_lock(&e->mu);
    while (e->next == e->submitted && !e->stop) {
      pthread_cond_wait(&e->cv_work, &e->mu);
    }
    if (e->stop && e->next == e->submitted) {
      pthread_mutex_unlock(&e->mu);
      break;
    }
    uint32_t ticket = e->next++;
    uint32_t slot_idx = atomic_load_explicit(&e->queue[ticket % SLOTS], memory_order_relaxed);
    Slot *slot = &e->slots[slot_idx];
    pthread_mutex_unlock(&e->mu);

    scan_block(e, slot->block, slot);

    pthread_mutex_lock(&e->mu);
    atomic_store_explicit(&slot->busy, 0, memory_order_release);
    pthread_cond_signal(&e->cv_slot);
    pthread_mutex_unlock(&e->mu);
  }
  return NULL;
}

static void run_pipeline(Engine *e) {
  uint32_t hint = 0;
  for (uint32_t i = 0; i < e->nblocks; ++i) {
    pthread_mutex_lock(&e->mu);
    uint32_t slot_idx = SLOTS;
    while (slot_idx == SLOTS) {
      for (uint32_t k = 0; k < SLOTS; ++k) {
        uint32_t idx = (hint + k) % SLOTS;
        if (!atomic_load_explicit(&e->slots[idx].busy, memory_order_acquire)) {
          slot_idx = idx;
          hint = (idx + 1u) % SLOTS;
          break;
        }
      }
      if (slot_idx == SLOTS) {
        pthread_cond_wait(&e->cv_slot, &e->mu);
      }
    }
    pthread_mutex_unlock(&e->mu);

    Slot *slot = &e->slots[slot_idx];
    pack_slot_block(e, slot, i);

    pthread_mutex_lock(&e->mu);
    atomic_store_explicit(&slot->busy, 1, memory_order_release);
    uint32_t ticket = e->submitted;
    atomic_store_explicit(&e->queue[ticket % SLOTS], slot_idx, memory_order_relaxed);
    e->submitted = ticket + 1u;
    pthread_cond_signal(&e->cv_work);
    pthread_mutex_unlock(&e->mu);
  }

  pthread_mutex_lock(&e->mu);
  for (unsigned i = 0; i < SLOTS; ++i) {
    while (atomic_load_explicit(&e->slots[i].busy, memory_order_acquire)) {
      pthread_cond_wait(&e->cv_slot, &e->mu);
    }
  }
  pthread_mutex_unlock(&e->mu);
}
#endif

static void free_blocks(Engine *e) {
  if (!e->blocks) {
    return;
  }
  for (uint32_t i = 0; i < e->blocks_cap; ++i) {
    if (e->blocks[i].max != e->blocks[i].small) {
      free(e->blocks[i].max);
    }
    free(e->blocks[i].slow);
    free(e->blocks[i].lines);
  }
  free(e->blocks);
  e->blocks = NULL;
  e->blocks_cap = 0;
}

static bool ensure_blocks(Engine *e, uint32_t nblocks) {
  if (nblocks <= e->blocks_cap) {
    return true;
  }
  uint32_t new_cap = e->blocks_cap ? e->blocks_cap : 256u;
  while (new_cap < nblocks) {
    new_cap *= 2u;
  }
  Block *nb = calloc(new_cap, sizeof(*nb));
  if (!nb) {
    return false;
  }
  free_blocks(e);
  for (uint32_t i = 0; i < new_cap; ++i) {
    nb[i].max = nb[i].small;
    nb[i].cap = LOCAL_COLS;
  }
  e->blocks = nb;
  e->blocks_cap = new_cap;
  return true;
}

API uint32_t csvview_engine_abi_version(void) {
  return CSVVIEW_ABI_VERSION;
}

API void csvview_engine_free(Engine *e) {
  if (!e) {
    return;
  }
#ifdef _WIN32
  atomic_store_explicit(&e->stop, 1, memory_order_release);
  atomic_fetch_add_explicit(&e->submitted, 1, memory_order_release);
  WakeByAddressAll((void *)&e->submitted);
  if (e->workers) {
    WaitForMultipleObjects(e->workers, e->threads, TRUE, INFINITE);
  }
  for (uint32_t i = 0; i < e->workers; ++i) {
    CloseHandle(e->threads[i]);
  }
  for (unsigned i = 0; i < SLOTS; ++i) {
    if (e->slots[i].owned) {
      free(e->slots[i].data);
    }
  }
  if (e->ring) {
    VirtualFree(e->ring, 0, MEM_RELEASE);
  }
#else
  if (e->workers) {
    pthread_mutex_lock(&e->mu);
    e->stop = 1;
    pthread_cond_broadcast(&e->cv_work);
    pthread_mutex_unlock(&e->mu);
    for (uint32_t i = 0; i < e->workers; ++i) {
      pthread_join(e->threads[i], NULL);
    }
  }
  pthread_mutex_destroy(&e->mu);
  pthread_cond_destroy(&e->cv_work);
  pthread_cond_destroy(&e->cv_slot);
  for (unsigned i = 0; i < SLOTS; ++i) {
    if (e->slots[i].owned) {
      free(e->slots[i].data);
    }
  }
  free(e->ring);
#endif
  free_blocks(e);
  free(e->scratch);
#ifdef _WIN32
  _aligned_free(e);
#else
  free(e);
#endif
}

API Engine *csvview_engine_new(uint32_t workers) {
  if (workers > MAX_WORKERS) {
    workers = MAX_WORKERS;
  }
#ifdef _WIN32
  Engine *e = _aligned_malloc(sizeof(*e), 64);
#else
  Engine *e = NULL;
  if (posix_memalign((void **)&e, 64, sizeof(*e)) != 0) {
    e = NULL;
  }
#endif
  if (!e) {
    return NULL;
  }
  memset(e, 0, sizeof(*e));
#if CSVVIEW_CAN_AVX2
  e->use_avx2 = (__builtin_cpu_supports("avx2") && __builtin_cpu_supports("pclmul")) ? 1u : 0u;
#else
  e->use_avx2 = 0u;
#endif

  for (unsigned i = 0; i < SLOTS; ++i) {
    atomic_init(&e->queue[i], 0);
  }

#ifdef _WIN32
  atomic_init(&e->submitted, 0);
  atomic_init(&e->next, 0);
  atomic_init(&e->ready, 0);
  atomic_init(&e->stop, 0);
#else
  pthread_mutex_init(&e->mu, NULL);
  pthread_cond_init(&e->cv_work, NULL);
  pthread_cond_init(&e->cv_slot, NULL);
#endif

  if (workers > 0) {
#ifdef _WIN32
    e->ring = VirtualAlloc(NULL, SLOTS * SLOT_INIT_BYTES, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
#else
    if (posix_memalign((void **)&e->ring, 64, SLOTS * SLOT_INIT_BYTES) != 0) {
      e->ring = NULL;
    }
#endif
    if (!e->ring) {
      goto fail;
    }
    for (unsigned i = 0; i < SLOTS; ++i) {
      atomic_init(&e->slots[i].busy, 0);
      e->slots[i].data = e->ring + i * SLOT_INIT_BYTES;
      e->slots[i].cap = SLOT_INIT_BYTES;
      e->slots[i].owned = 0;
    }
    for (uint32_t i = 0; i < workers; ++i) {
#ifdef _WIN32
      HANDLE thread = CreateThread(NULL, 0, worker_main, e, 0, NULL);
      if (!thread) {
        goto fail;
      }
      e->threads[e->workers++] = thread;
#else
      if (pthread_create(&e->threads[e->workers], NULL, worker_main, e) != 0) {
        goto fail;
      }
      e->workers++;
#endif
    }
#ifdef _WIN32
    for (;;) {
      uint32_t ready = atomic_load_explicit(&e->ready, memory_order_acquire);
      if (ready == workers) {
        break;
      }
      wait_value(&e->ready, ready);
    }
#endif
  }
  return e;
fail:
  csvview_engine_free(e);
  return NULL;
}

API int csvview_engine_scan(Engine *e, void *buf, GetLine get, UtfFn cells, UtfFn composed,
                            WidthFn width, uint8_t *cw, uint32_t start_lnum, uint32_t nrows,
                            uint32_t total_lines, const unsigned char *delim, uint32_t dlen,
                            unsigned char quote, uint32_t lookahead, uint32_t comment_lines,
                            const unsigned char *const *comment_prefixes,
                            const uint32_t *comment_lens, uint32_t ncomments,
                            uint32_t *out_scanned) {
  if (!e || !buf || !get || !cells || !composed || !width || !cw || !delim || !dlen || !nrows ||
      !out_scanned || nrows > INT32_MAX) {
    return 0;
  }
  uint32_t nblocks = (nrows + ROWS - 1u) / ROWS;
  if (!ensure_blocks(e, nblocks)) {
    return 0;
  }

  e->buf = buf;
  e->get = get;
  e->cells = cells;
  e->composed = composed;
  e->width = width;
  e->cw = cw;
  e->start_lnum = start_lnum;
  e->nrows = nrows;
  e->total_lines = total_lines;
  e->nblocks = nblocks;
  e->delim = delim;
  e->dlen = dlen;
  e->quote = quote;
  e->lookahead = lookahead;
  e->comment_lines = comment_lines;
  e->comment_prefixes = comment_prefixes;
  e->comment_lens = comment_lens;
  e->ncomments = ncomments;
  e->has_empty_comment = 0;
  if (ncomments > 0) {
    memset(e->comment_first, 0, sizeof(e->comment_first));
    for (uint32_t k = 0; k < ncomments; ++k) {
      if (comment_lens[k] == 0) {
        e->has_empty_comment = 1;
      } else {
        e->comment_first[comment_prefixes[k][0]] = 1;
      }
    }
  }

  *out_scanned = nrows;
  if (start_lnum == 1u) {
    prewarm(e);
  }

  if (dlen != 1u || delim[0] == quote || delim[0] == 0 || delim[0] == 10 || quote == 0 ||
      quote == 10) {
    uint32_t next_block = 0;
    return scan_records_from(e, 0, false, &next_block, out_scanned) ? 1 : 0;
  }

  if (e->workers > 0 && nrows >= ROWS * 4u) {
    run_pipeline(e);
  } else {
    for (uint32_t i = 0; i < nblocks; ++i) {
      scan_block(e, i, NULL);
    }
  }

  uint32_t i = 0;
  while (i < nblocks) {
    Block *block = &e->blocks[i];
    if (block->oom) {
      return 0;
    }
    if (!block->seam && block->nslow > 0) {
      if (!repair_block(e, i)) {
        return 0;
      }
    }
    if (block->seam) {
      uint32_t next_block = nblocks;
      if (!scan_records_from(e, i, true, &next_block, out_scanned)) {
        return 0;
      }
      i = next_block;
    } else {
      ++i;
    }
  }
  return 1;
}

API uint32_t csvview_engine_block(const Engine *e, uint32_t i, const int32_t **bmax,
                                  const uint32_t **holders, const uint32_t **nf,
                                  const int32_t **aux, const int32_t **skipped,
                                  const uint8_t **kind, const uint8_t **flags, uint8_t *uniform,
                                  uint32_t *uniform_nf) {
  if (!e || i >= e->nblocks) {
    return 0;
  }
  const Block *b = &e->blocks[i];
  *bmax = b->max;
  *holders = b->holders;
  *uniform = b->uniform;
  *uniform_nf = b->uniform_nf;
  if (b->uniform) {
    *nf = NULL;
    *aux = NULL;
    *skipped = NULL;
    *kind = NULL;
    *flags = NULL;
  } else {
    const BlockLines *bl = b->lines;
    *nf = bl->nf;
    *aux = bl->aux;
    *skipped = bl->skipped;
    *kind = bl->kind;
    *flags = bl->flags;
  }
  return b->nc;
}

API int csvview_engine_has_avx2(const Engine *e) {
  return e ? (int)e->use_avx2 : 0;
}
