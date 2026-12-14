#!/usr/bin/env python3
"""Fetches the emulator screen the way a VNC viewer does (RFB, no password, raw encoding) and saves
PNGs, to check that what a viewer shows matches QEMU's own screendump.

    vnc_grab.py <out-prefix> [host:port] [seconds]

Saves <out-prefix>-0.png at once, then keeps asking for incremental updates for [seconds] (default 0)
and saves <out-prefix>-N.png whenever the server sends changed pixels. Standard library only."""
import socket, struct, sys, time, zlib


def recvn(s, n):
    b = bytearray()
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError('VNC server closed the connection')
        b += c
    return bytes(b)


def write_png(path, w, h, rgb):
    def chunk(kind, body):
        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body))
    rows = b''.join(b'\0' + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    with open(path, 'wb') as f:
        f.write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
                + chunk(b'IDAT', zlib.compress(rows, 6)) + chunk(b'IEND', b''))


prefix = sys.argv[1]
host, port = (sys.argv[2] if len(sys.argv) > 2 else '127.0.0.1:5900').rsplit(':', 1)
watch = float(sys.argv[3]) if len(sys.argv) > 3 else 0
s = socket.create_connection((host, int(port)), timeout=10)
recvn(s, 12)
s.sendall(b'RFB 003.008\n')
types = recvn(s, recvn(s, 1)[0])
if 1 not in types:
    raise SystemExit(f'server wants a password (security types {list(types)})')
s.sendall(b'\x01')
if struct.unpack('>I', recvn(s, 4))[0] != 0:
    raise SystemExit('VNC security handshake failed')
s.sendall(b'\x01')                                   # shared
w, h = struct.unpack('>HH', recvn(s, 4))
recvn(s, 16)                                         # server pixel format (we set our own)
recvn(s, struct.unpack('>I', recvn(s, 4))[0])        # desktop name
# 32 bpp, depth 24, little endian, true colour, red at bit 16, green 8, blue 0
s.sendall(struct.pack('>BxxxBBBBHHHBBBxxx', 0, 32, 24, 0, 1, 255, 255, 255, 16, 8, 0))
s.sendall(struct.pack('>BxHi', 2, 1, 0))             # encodings: raw only
fb = bytearray(w * h * 3)
n, deadline, incremental = 0, time.time() + watch, 0
while True:
    s.sendall(struct.pack('>BBHHHH', 3, incremental, 0, 0, w, h))
    s.settimeout(1.0 if incremental else 10)
    try:
        msg = recvn(s, 1)[0]
    except socket.timeout:
        if time.time() > deadline:
            break
        continue
    s.settimeout(10)
    if msg != 0:                                     # bell / colour map / cut text: skip what we can
        if msg == 2:
            continue
        if msg == 3:
            recvn(s, 3); recvn(s, struct.unpack('>I', recvn(s, 4))[0]); continue
        raise SystemExit(f'unexpected VNC message {msg}')
    recvn(s, 1)
    changed = 0
    for _ in range(struct.unpack('>H', recvn(s, 2))[0]):
        x, y, rw, rh, enc = struct.unpack('>HHHHi', recvn(s, 12))
        if enc == -223:                              # DesktopSize
            continue
        if enc != 0:
            raise SystemExit(f'unexpected encoding {enc}')
        px = recvn(s, rw * rh * 4)
        for row in range(rh):
            src = px[row * rw * 4:(row + 1) * rw * 4]
            o = ((y + row) * w + x) * 3
            fb[o:o + rw * 3] = bytes(v for i in range(rw) for v in (src[i * 4 + 2], src[i * 4 + 1], src[i * 4]))
        changed += rw * rh
    if changed:
        write_png(f'{prefix}-{n}.png', w, h, bytes(fb))
        print(f'{prefix}-{n}.png ({changed} pixels changed, t={time.time() - deadline + watch:.1f}s)', flush=True)
        n += 1
    incremental = 1
    if time.time() > deadline:
        break
s.close()
