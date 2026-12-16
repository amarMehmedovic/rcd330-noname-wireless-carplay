#!/usr/bin/env python3
"""Saves the emulated radio's screen as a PNG, through the QEMU monitor socket.
Start the emulator with --monitor /tmp/mon.sock first (scripts/emulator/run-emulator.sh does).
usage: emulator-screenshot.py <out.png> [monitor socket]
Needs only the Python standard library (the build container has no Pillow)."""
import os, socket, struct, sys, time, zlib


def read_ppm(path):
    data = open(path, 'rb').read()
    fields, pos = [], 0
    while len(fields) < 4:                     # magic, width, height, maxval (with # comments)
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b'#':
            pos = data.index(b'\n', pos) + 1
            continue
        end = pos
        while not data[end:end + 1].isspace():
            end += 1
        fields.append(data[pos:end])
        pos = end
    if fields[0] != b'P6' or fields[3] != b'255':
        raise SystemExit(f'unexpected screendump format {fields}')
    w, h = int(fields[1]), int(fields[2])
    return w, h, data[pos + 1:pos + 1 + w * h * 3]


def write_png(path, w, h, rgb):
    def chunk(kind, body):
        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body))
    rows = b''.join(b'\0' + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    with open(path, 'wb') as f:
        f.write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
                + chunk(b'IDAT', zlib.compress(rows, 6)) + chunk(b'IEND', b''))


out = sys.argv[1]
sock = sys.argv[2] if len(sys.argv) > 2 else '/tmp/mon.sock'
ppm = out + '.ppm'
if os.path.exists(ppm):
    os.remove(ppm)
s = socket.socket(socket.AF_UNIX)
s.connect(sock)
time.sleep(0.3)
s.recv(4096)
s.send(f'screendump {ppm}\n'.encode())
for _ in range(50):                            # wait until QEMU has written the whole file
    time.sleep(0.2)
    try:
        w, h, rgb = read_ppm(ppm)
        if len(rgb) == w * h * 3:
            break
    except (OSError, ValueError, IndexError):
        pass
else:
    raise SystemExit('no screendump from QEMU')
s.close()
write_png(out, w, h, rgb)
os.remove(ppm)
print(out)
