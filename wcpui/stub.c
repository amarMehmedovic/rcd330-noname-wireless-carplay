/* libwcpui.so: the only file named in LD_PRELOAD (on the pwr_agent line of launch.sh, so every program pwr_agent
 * starts loads it). It needs nothing but the C library and libdl, exports nothing, and does nothing at all unless
 * the program is /opt/hmi. There it loads the real add-on with every symbol resolved at once: if the add-on (or a
 * function it needs) is missing, the load just fails and hmi runs as stock. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dlfcn.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

__attribute__((constructor)) static void wcpui_stub(void)
{
    char exe[32];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe);
    if (n != 8 || memcmp(exe, "/opt/hmi", 8)) return;
    if (access("/pss2/wcpui/disabled", F_OK) == 0) return;
    if (dlopen("/opt/wcpui/libwcpui-hmi.so", RTLD_NOW | RTLD_LOCAL)) return;
    /* Not loaded: hmi runs as stock. Leave the reason for the next look at the radio. The start marker stays, so
     * check.sh counts this as a failed start. */
    const char *e = dlerror();
    int fd = open("/pss2/wcpui/why", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    if (e && write(fd, e, strlen(e)) < 0) { }
    if (write(fd, "\n", 1) < 0) { }
    close(fd);
}
