// Pretend iPhone on the Wi-Fi side: asks for _airplay._tcp over IPv4 mDNS, then sends one AirPlay request.
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/time.h>
int main(int argc, char **argv) {
    setvbuf(stdout, 0, _IONBF, 0);
    unsigned char q[] = {0,0,0,0,0,1,0,0,0,0,0,0, 8,'_','a','i','r','p','l','a','y',4,'_','t','c','p',5,'l','o','c','a','l',0,0,12,0,1};
    unsigned char b[2000]; struct timeval tv = {4, 0};
    int s = socket(AF_INET, SOCK_DGRAM, 0), one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one); setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, sizeof one);
    setsockopt(s, SOL_SOCKET, SO_BINDTODEVICE, argv[1], strlen(argv[1]) + 1);
    struct sockaddr_in me = {0}; me.sin_family = AF_INET; me.sin_port = htons(5353); inet_pton(AF_INET, argv[2], &me.sin_addr);
    if (bind(s, (void *)&me, sizeof me)) perror("phone: bind");
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    struct sockaddr_in d = {0}; d.sin_family = AF_INET; d.sin_port = htons(5353);
    inet_pton(AF_INET, "224.0.0.251", &d.sin_addr);
    ssize_t r = sendto(s, q, sizeof q, 0, (void *)&d, sizeof d); printf("phone: mDNS query to multicast: %zd %s\n", r, r < 0 ? strerror(errno) : "");
    if (r < 0) { inet_pton(AF_INET, "192.168.43.255", &d.sin_addr); r = sendto(s, q, sizeof q, 0, (void *)&d, sizeof d); printf("phone: mDNS query to broadcast: %zd\n", r); }
    for (int i = 0; i < 4; i++) { int n = recv(s, b, sizeof b, 0); if (n > 12 && (b[2] & 0x80)) { printf("phone: mDNS answer %d bytes, %d records, has pk: %s\n", n, b[7], memmem(b, n, "pk=", 3) ? "yes" : "no"); break; } if (n < 0) printf("phone: no answer yet\n"); }
    int t = socket(AF_INET, SOCK_STREAM, 0); struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_port = htons(7000); inet_pton(AF_INET, argv[3], &a.sin_addr);
    struct timeval tv2 = {10, 0}; setsockopt(t, SOL_SOCKET, SO_RCVTIMEO, &tv2, sizeof tv2);
    if (connect(t, (void *)&a, sizeof a)) { perror("phone: connect"); return 1; }
    const char *req = "POST /pair-verify RTSP/1.0\r\nCSeq: 1\r\nContent-Length: 4\r\nX-Apple-HKP: 3\r\n\r\nabcd";
    write(t, req, strlen(req)); int n = read(t, b, sizeof b - 1); b[n > 0 ? n : 0] = 0; printf("phone: reply: %.40s\n", b);
    return 0;
}
