/* EMULATOR ONLY. Stands in for wcpd's /tmp/run/wcp/ui.sock (wcpd/src/ui.rs) so the Phones add-on can be tested
 * without Bluetooth: same one-line requests (list, select <addr>, pair, forget <addr>) and the same answers
 * (wcpd/src/phones.rs ui_state + "end"). Every request other than list is printed ("uisock: ..."). */
#include <stdio.h>
#include <string.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

static struct { char addr[18]; char name[65]; int there; } ph[8] = {
    { "A4:C1:38:11:22:33", "Anna's iPhone", 1 }, { "F0:99:B6:44:55:66", "iPhone von Jürgen", 1 },
    { "5C:1B:F4:77:88:99", "Work phone with a very long name that will not fit the row", 1 },
};
static int active = 0, pairing;

/* /tmp/run/wcp/ui-state, as wcpd's phones::ui_state writes it */
static int state_text(char *out)
{
    int o = sprintf(out, "state=%s\n", active >= 0 ? "connected" : "idle");
    if (active >= 0) o += sprintf(out + o, "addr=%s\nname=%s\n", ph[active].addr, ph[active].name);
    for (int i = 0; i < 8; i++) if (ph[i].there) { o += sprintf(out + o, "last=%s\n", ph[i].name); break; }
    if (active >= 0) o += sprintf(out + o, "phone=%s|1|%s\n", ph[active].addr, ph[active].name);   /* most recent first */
    for (int i = 0; i < 8; i++) if (ph[i].there && i != active) o += sprintf(out + o, "phone=%s|0|%s\n", ph[i].addr, ph[i].name);
    return o;
}

static void write_state(void)
{
    char out[2048];
    int o = state_text(out);
    FILE *f = fopen("/tmp/run/wcp/ui-state.tmp", "w");
    if (!f) return;
    fwrite(out, 1, (size_t)o, f); fclose(f);
    rename("/tmp/run/wcp/ui-state.tmp", "/tmp/run/wcp/ui-state");
}

int main(int argc, char **argv)
{
    struct sockaddr_un a;
    signal(SIGPIPE, SIG_IGN);
    mkdir("/tmp/run", 0755); mkdir("/tmp/run/wcp", 0755);
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    strcpy(a.sun_path, "/tmp/run/wcp/ui.sock");
    unlink(a.sun_path);
    int l = socket(AF_UNIX, SOCK_STREAM, 0);
    if (l < 0 || bind(l, (struct sockaddr *)&a, sizeof a) || listen(l, 4)) { perror("uisock"); return 1; }
    for (int i = 3; i < argc - 1 + 3 && i < 8; i++) {       /* extra phones: one name per argument */
        sprintf(ph[i].addr, "00:11:22:33:44:%02d", i); strncpy(ph[i].name, argv[i - 2], 64); ph[i].there = 1;
    }
    if (argc > 1 && !strcmp(argv[1], "none")) { for (int i = 0; i < 8; i++) ph[i].there = 0; active = -1; }
    write_state();
    fprintf(stderr, "uisock: stand-in listening\n");
    for (;;) {
        int c = accept(l, 0, 0);
        if (c < 0) continue;
        char line[128]; size_t n = 0;
        while (n < sizeof line - 1) { char ch; if (read(c, &ch, 1) != 1 || ch == '\n') break; line[n++] = ch; }
        line[n] = 0;
        char out[2048]; int o = 0;
        if (!n) { close(c); continue; }         /* a connect with nothing sent: the add-on's "are you there" */
        if (!strcmp(line, "list")) {
            o = state_text(out);
            o += sprintf(out + o, "end\n");
        } else {
            int hit = -1;
            char *sp = strchr(line, ' ');
            for (int i = 0; sp && i < 8; i++) if (ph[i].there && !strcmp(sp + 1, ph[i].addr)) hit = i;
            if (!strcmp(line, "pair")) { pairing++; o = sprintf(out, "ok\n"); }
            else if (!strncmp(line, "select ", 7) && hit >= 0) { active = hit; o = sprintf(out, "ok\n"); }
            else if (!strncmp(line, "forget ", 7) && hit >= 0) { ph[hit].there = 0; if (active == hit) active = -1; o = sprintf(out, "ok\n"); }
            else o = sprintf(out, "err unknown\n");
            fprintf(stderr, "uisock: request \"%s\" -> %s", line, out);
            write_state();
        }
        if (write(c, out, (size_t)o) < 0) { }
        close(c);
    }
}
