// A pretend Bluetooth controller on /dev/vhci, with one pretend phone that pairs.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <time.h>
static int fd;
static const unsigned char phone[6] = {0x11,0x22,0x33,0x44,0x55,0x66};
static void event(int code, const unsigned char *p, int n) {
    unsigned char b[300] = {0x04, code, n}; memcpy(b+3, p, n);
    if (write(fd, b, n+3) < 0) perror("vhci write");
}
static void complete(int op, const unsigned char *p, int n) {
    unsigned char b[300] = {1, op, op>>8}; memcpy(b+3, p, n); event(0x0e, b, n+3);
}
static void status(int op) { unsigned char b[4] = {0, 1, op, op>>8}; event(0x0f, b, 4); }
int main(void) {
    fd = open("/dev/vhci", O_RDWR); if (fd < 0) { perror("/dev/vhci"); return 1; }
    setvbuf(stdout, 0, _IOLBF, 0);
    time_t start = 0; int stage = 0;
    for (;;) {
        struct pollfd pf = {fd, POLLIN, 0};
        if (poll(&pf, 1, 500) > 0) {
            unsigned char c[1100]; int n = read(fd, c, sizeof c);
            if (n < 4 || c[0] != 1) continue;
            int op = c[1] | c[2]<<8; unsigned char r[260] = {0}; int len = 64;
            if (stage >= 2) printf("vc: command %04x\n", op);
            if (op == 0x1003) { unsigned char f[] = {0,0xff,0xff,0x8f,0xfe,0xdb,0xff,0x5b,0x87}; memcpy(r,f,9); len=9; }
            else if (op == 0x1001) { unsigned char v[] = {0,6,0,0,6,0x5d,0,0,0}; memcpy(r,v,9); len=9; }
            else if (op == 0x1009) { unsigned char a[] = {0,6,5,4,3,2,0}; memcpy(r,a,7); len=7; }
            else if (op == 0x1005) { unsigned char s[] = {0,0xfd,3,64,8,0,8,0}; memcpy(r,s,8); len=8; }
            else if (op == 0x0c14) len = 249; else if (op == 0x0c23) len = 4; else if (op == 0x0c25) len = 3;
            if (op == 0x0c13) printf("vc: name '%s'\n", c+4);
            if (op == 0x0c24) printf("vc: class %02x%02x%02x\n", c[6], c[5], c[4]);
            if (op == 0x0c52) start = time(0);
            if (op == 0x0c52) printf("vc: inquiry response, %d name bytes, service list types %02x %02x\n", c[5]-1, c[5+c[5]+2], c[5+c[5]+2+18]);
            if (op == 0x0c1a) printf("vc: scan %d\n", c[4]);
            if (op == 0x0c56) printf("vc: simple pairing %d\n", c[4]);
            if ((op >> 10) == 1 && op != 0x042b && op != 0x042c) {
                status(op);
                if (op == 0x0419) { unsigned char e[255] = {0}; memcpy(e+1,phone,6); strcpy((char*)e+7,"Pretend iPhone"); event(0x07,e,255); }
                if (op == 0x041b) { unsigned char e[11] = {0,42,0,0xff,0xff,0x8f,0xfe,0xdb,0xff,0x5b,0x87}; event(0x0b,e,11); }
                if (op == 0x041c) { unsigned char e[13] = {0,42,0,1,1,1,0,0,0,0,0,0,0}; event(0x23,e,13); }
                if (op == 0x0409) { unsigned char e[11] = {0,42,0}; memcpy(e+3,phone,6); e[9]=1; event(0x03,e,11); printf("vc: phone connected\n"); stage = 2; }
            } else {
                if (op == 0x042b) { printf("vc: io capability reply %d\n", c[10]); unsigned char e[10]; memcpy(e,phone,6); e[6]=0x40;e[7]=0xe2;e[8]=1;e[9]=0; event(0x33,e,10); }
                if (op == 0x042c) { printf("vc: pairing confirmed by the car\n"); unsigned char e[23]; memcpy(e,phone,6); memset(e+6,0xab,16); e[22]=4; event(0x18,e,23); }
                complete(op, r, len);
            }
        }
        if (stage == 0 && start && time(0) - start >= 3) {
            unsigned char e[10]; memcpy(e,phone,6); e[6]=0x0c; e[7]=0x02; e[8]=0x7a; e[9]=1; event(0x04,e,10); stage = 1; printf("vc: phone connecting\n");
        } else if (stage == 2 && time(0) - start >= 6) { unsigned char e[9]; memcpy(e,phone,6); e[6]=1; e[7]=0; e[8]=0; event(0x32,e,9); event(0x31, phone, 6); stage = 3; }
    }
}
