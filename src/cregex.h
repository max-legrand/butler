// Opaque regex_t handle owned by cregex.c.
//
// Why a C shim instead of translating <regex.h> into Zig (addTranslateC):
// glibc's regex_t is `struct re_pattern_buffer`, which contains bitfields.
// aro cannot represent those in Zig and demotes the struct to an opaque
// type with no size or alignment, so Zig code cannot allocate it. Darwin's
// regex_t has no bitfields, which is why this only failed on Linux.
// Compiling this shim with the C compiler has no such limitation, and it
// also keeps sizeof(regex_t) and REG_NOSUB correct per platform (REG_NOSUB
// is 8 on glibc/musl but 4 on Darwin/BSD).
#ifndef MESERO_CREGEX_H
#define MESERO_CREGEX_H

#include <stddef.h>

// Compiles `pattern` as an extended regex with no subexpression reporting.
// Returns an opaque handle, or NULL if compilation fails / out of memory.
void *mesero_regex_compile(const char *pattern);

// Returns nonzero if `text` matches the compiled expression.
int mesero_regex_matches(const void *expression, const char *text);

// Frees a handle from mesero_regex_compile (NULL is a no-op).
void mesero_regex_free(void *expression);

#endif
