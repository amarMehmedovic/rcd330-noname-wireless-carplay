#!/usr/bin/env python3
"""Taps the emulated radio's touch screen at x y (screen pixels, 800x480), through QEMU's QMP socket.
usage: emulator-tap.py <x> <y> [qmp socket]   (default /tmp/qmp.sock: scripts/emulator/run-native-emulator.sh opens it;
inside Docker, emu3.sh run does)."""
import json, socket, sys, time
if len(sys.argv) < 3:
    sys.exit(__doc__)
x, y = int(sys.argv[1]), int(sys.argv[2])
sock = sys.argv[3] if len(sys.argv) > 3 else '/tmp/qmp.sock'
s = socket.socket(socket.AF_UNIX)
s.settimeout(10)
s.connect(sock)
f = s.makefile('rw')
f.readline()                                   # greeting


def cmd(c, a=None):
    m = {'execute': c}
    if a:
        m['arguments'] = a
    f.write(json.dumps(m) + '\n'); f.flush()
    while True:
        r = json.loads(f.readline())
        if 'return' in r or 'error' in r:
            if 'error' in r:
                sys.exit(f'{c}: {r["error"]}')
            return r


def ax(a, v):
    return {'type': 'abs', 'data': {'axis': a, 'value': v}}


cmd('qmp_capabilities')
cmd('input-send-event', {'events': [ax('x', x * 32767 // 799), ax('y', y * 32767 // 479)]})
cmd('input-send-event', {'events': [{'type': 'btn', 'data': {'down': True, 'button': 'left'}}]})
time.sleep(0.15)
cmd('input-send-event', {'events': [{'type': 'btn', 'data': {'down': False, 'button': 'left'}}]})
print(f'tap {x},{y}')
