#include <regex.h>
#include <stdlib.h>

#include "cregex.h"

void *mesero_regex_compile(const char *pattern) {
    // calloc so the buffer is fully defined before regcomp reads any
    // field of it, regardless of what it expects to be pre-initialised.
    regex_t *preg = calloc(1, sizeof(regex_t));
    if (preg == NULL) {
        return NULL;
    }
    if (regcomp(preg, pattern, REG_EXTENDED | REG_NOSUB) != 0) {
        // Do not regfree on failure: the contents are undefined and
        // glibc has already released any partial allocations.
        free(preg);
        return NULL;
    }
    return preg;
}

int mesero_regex_matches(const void *expression, const char *text) {
    return regexec((const regex_t *)expression, text, 0, NULL, 0) == 0;
}

void mesero_regex_free(void *expression) {
    if (expression == NULL) {
        return;
    }
    regfree((regex_t *)expression);
    free(expression);
}
