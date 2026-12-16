#!/usr/bin/env python3
"""Test helper (native emulator): run a command on a new pty, append its output to a log, and forward bytes
written to a fifo as keyboard input. usage: ptyrun.py <log> <fifo> <command> [args...]
boot.sh uses it; type.py writes to the fifo."""
import os, pty, select, sys, time
log, fifo, cmd = sys.argv[1], sys.argv[2], sys.argv[3:]
if os.path.exists(fifo):
    os.remove(fifo)
os.mkfifo(fifo)
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
inp = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)   # RDWR: never sees EOF
with open(log, 'ab', buffering=0) as out:
    out.write(f'=== start {time.time():.3f}\n'.encode())
    while True:
        r, _, _ = select.select([fd, inp], [], [])
        if fd in r:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            out.write(data)
        if inp in r:
            data = os.read(inp, 4096)
            if data:
                os.write(fd, data)
    _, st = os.waitpid(pid, 0)
    out.write(f'\n=== exit {st} {time.time():.3f}\n'.encode())
