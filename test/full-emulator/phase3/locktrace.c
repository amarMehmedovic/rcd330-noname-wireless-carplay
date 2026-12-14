/*
 * Emulator only. Preloaded into carplayd by phase3.sh: when glibc's pthread_mutex_lock assertion
 * fires ("mutex->__data.__owner == 0"), print which code locked which mutex, plus the code mappings,
 * so the address can be turned into library + offset. libSegFault prints no backtrace on this ARM build.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static __thread void *last_caller;
static __thread pthread_mutex_t *last_mutex;
static __thread int last_ret_valid;

int pthread_mutex_lock(pthread_mutex_t *m)
{
    static int (*real)(pthread_mutex_t *);
    if (!real)
        real = (int (*)(pthread_mutex_t *))dlsym(RTLD_NEXT, "pthread_mutex_lock");
    last_caller = __builtin_return_address(0);
    last_mutex = m;
    last_ret_valid = 1;
    return real(m);
}

void __assert_fail(const char *expr, const char *file, unsigned int line, const char *fn)
{
    fprintf(stderr, "locktrace: assert '%s' %s:%u %s\n", expr, file, line, fn ? fn : "");
    if (last_ret_valid) {
        unsigned int *w = (unsigned int *)last_mutex;
        fprintf(stderr, "locktrace: last pthread_mutex_lock in this thread: mutex=%p called from %p\n",
                (void *)last_mutex, last_caller);
        if (w)
            fprintf(stderr, "locktrace: mutex words: %08x %08x %08x %08x %08x %08x\n",
                    w[0], w[1], w[2], w[3], w[4], w[5]);
    }
    FILE *f = fopen("/proc/self/maps", "r");
    char l[256];
    while (f && fgets(l, sizeof l, f))
        if (strstr(l, " r-xp ") || strstr(l, " rw-p ") && strchr(l, '/'))
            fprintf(stderr, "locktrace: map %s", l);
    if (f)
        fclose(f);
    abort();
}
