#!/usr/bin/env python3
"""Presses a faceplate hard key of the emulated radio through the VIP control port (127.0.0.1:4444), the way the
upstream rcd330_gui does: "BTN <KEY> 1", wait, "BTN <KEY> 0" (rcd330-vip in dmaniaa's QEMU fork).

usage: emulator-key.py <key> [hold-seconds]      key: SETUP RADIO MEDIA PHONE APP VOICE TUNE_OK EJECT POWER MUTE
       emulator-key.py --cmd "<control line>"     send one raw control line (e.g. "PING"), print the answer
Hold the key down the whole time on one connection: the VIP releases held keys when the connection closes.
Default hold 0.2 s. Example (owner's update entry, hold Setup 5-6 s): emulator-key.py SETUP 6
Port: $RCD330_VIP_PORT (default 4444)."""
import os, socket, sys, time

port = int(os.environ.get('RCD330_VIP_PORT', '4444'))
if len(sys.argv) < 2 or sys.argv[1] in ('-h', '--help'):
    sys.exit(__doc__)
s = socket.create_connection(('127.0.0.1', port), timeout=5)


def send(line):
    s.sendall((line + '\n').encode())
    s.settimeout(0.3)   # the VIP answers "OK BTN" only on some builds; never wait long (it would stretch a hold)
    out = b''
    try:
        while not out.endswith(b'\n'):
            d = s.recv(4096)
            if not d:
                break
            out += d
    except socket.timeout:
        pass
    ans = out.decode(errors='replace').strip()
    print(f'> {line}' + (f'   < {ans}' if ans else ''))
    return ans


if sys.argv[1] == '--cmd':
    send(' '.join(sys.argv[2:]))
else:
    key = sys.argv[1].upper()
    hold = float(sys.argv[2]) if len(sys.argv) > 2 else 0.2
    t0 = time.time()
    send(f'BTN {key} 1')
    time.sleep(max(0.0, hold - (time.time() - t0)))
    send(f'BTN {key} 0')
s.close()
