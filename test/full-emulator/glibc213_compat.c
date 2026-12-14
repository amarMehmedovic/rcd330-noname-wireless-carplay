/* The radio's glibc 2.13 exports neither fstat (it lived in libc_nonshared.a then) nor the C23
   __isoc23_strtoul that newer compilers emit; route both to what 2.13 does export. */
#include <sys/stat.h>
#include <stdlib.h>
extern int __fxstat(int ver, int fd, struct stat *st);
int fstat(int fd, struct stat *st) { return __fxstat(3, fd, st); }
unsigned long __isoc23_strtoul(const char *s, char **end, int base) { return strtoul(s, end, base); }
