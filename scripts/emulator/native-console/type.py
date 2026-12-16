#!/usr/bin/env python3
"""Type a line into the running native emulator's console (through ptyrun.py's fifo), one character at a time,
then Enter. usage: type.py <words...>   (no words: just Enter)
Fifo: $RCD330_FIFO, else ${RCD330_NATIVE_DIR:-~/rcd330-native-emu}/run/in.fifo. TYPE_DELAY = seconds per character."""
import os, sys, time
d = os.environ.get('RCD330_NATIVE_DIR', os.path.expanduser('~/rcd330-native-emu'))
fifo = os.environ.get('RCD330_FIFO', os.path.join(d, 'run', 'in.fifo'))
if not os.path.exists(fifo):
    sys.exit(f'no {fifo}: start the emulator with scripts/emulator/native-console/boot.sh')
delay = float(os.environ.get('TYPE_DELAY', '0.03'))
fd = os.open(fifo, os.O_WRONLY)
for ch in (' '.join(sys.argv[1:]) + '\r'):
    os.write(fd, ch.encode()); time.sleep(delay)
os.close(fd)
