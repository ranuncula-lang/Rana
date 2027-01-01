/* memcpy and memmove for musl on x86-64. Those of musl begin with `rep movs`, which costs more than the whole copy of a
   short text: programs that work with texts took twice the time. */
#include <stddef.h>
#if defined(__x86_64__) && defined(__linux__) && !defined(__GLIBC__)
#include <emmintrin.h>
#include <stdint.h>
#define LOAD(p) _mm_loadu_si128((const __m128i *)(p))
#define STORE(p, v) _mm_storeu_si128((__m128i *)(p), v)

/* everything of a short copy is read before anything is written, so the two may overlap */
void *memmove(void *to, const void *from, size_t n) {
  char *d = to;
  const char *s = from;
  if (n >= 16) {
    if (n <= 32) {
      __m128i a = LOAD(s), b = LOAD(s + n - 16);
      STORE(d, a);
      STORE(d + n - 16, b);
      return to;
    }
    if ((uintptr_t)d - (uintptr_t)s >= n) { /* forward */
      __m128i last = LOAD(s + n - 16);
      char *end = d + n - 16;
      if (n >= 2048) {
        void *d2 = d;
        const void *s2 = s;
        __asm__ volatile("rep movsb" : "+D"(d2), "+S"(s2), "+c"(n) : : "memory");
        return to;
      }
      for (; d < end; d += 16, s += 16) STORE(d, LOAD(s));
      STORE(end, last);
    } else {
      __m128i first = LOAD(s);
      for (; n > 16; n -= 16) STORE(d + n - 16, LOAD(s + n - 16));
      STORE(d, first);
    }
    return to;
  }
  if (n >= 8) {
    uint64_t a, b;
    __builtin_memcpy(&a, s, 8);
    __builtin_memcpy(&b, s + n - 8, 8);
    __builtin_memcpy(d, &a, 8);
    __builtin_memcpy(d + n - 8, &b, 8);
  } else if (n >= 4) {
    uint32_t a, b;
    __builtin_memcpy(&a, s, 4);
    __builtin_memcpy(&b, s + n - 4, 4);
    __builtin_memcpy(d, &a, 4);
    __builtin_memcpy(d + n - 4, &b, 4);
  } else if (n) {
    char a = s[0], b = s[n / 2], c = s[n - 1];
    d[0] = a;
    d[n / 2] = b;
    d[n - 1] = c;
  }
  return to;
}
void *memcpy(void *restrict to, const void *restrict from, size_t n) __attribute__((alias("memmove")));
#endif
