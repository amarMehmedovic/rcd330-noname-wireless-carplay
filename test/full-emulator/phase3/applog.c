/* EMULATOR ONLY. Preloaded into the stock carplay_App (pass E) to put its own log on stderr.
 *
 * carplay_App logs every line twice: through printlog() (libOSAL, filtered by /pss1/config/<name>.conf,
 * which never printed anything for it in run 12) and through log_optional() (also libOSAL). This
 * replaces log_optional, so carplay_App's messages ("Processing Message from HMI ...", "Event sent to
 * SM ...", "call CarPlayStart()", "call CarPlayAvailableResource() ...") reach the console.
 * Arguments as carplay_App passes them (read in its code, 5614):
 *   log_optional(const char *file, int line, const char *func, const char *severity, const char *fmt, ...)
 */
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

void log_optional(const char *file, int line, const char *func, const char *sev, const char *fmt, ...)
{
    char b[600];
    int n = snprintf(b, sizeof b, "app[%s] %s:%d: ", sev ? sev : "?", func ? func : "?", line);
    va_list ap;
    va_start(ap, fmt);
    if (fmt && n < (int)sizeof b) n += vsnprintf(b + n, sizeof b - (size_t)n, fmt, ap);
    va_end(ap);
    /* drop the once-a-second noise (HMI heartbeat 129:19, pwr_agent health check 215:217) */
    if (strstr(b, "msg id = 19,") || strstr(b, "msg id = 217,") || strstr(b, "heartbeat from stack")
        || strstr(b, "PwrInspectHealthState"))
        return;
    if (n > (int)sizeof b - 2) n = (int)sizeof b - 2;
    while (n > 0 && (b[n - 1] == '\n' || b[n - 1] == '\r')) n--;
    b[n++] = '\n';
    fwrite(b, 1, (size_t)n, stderr);
    (void)file;
}
