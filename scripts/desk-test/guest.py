#!/usr/bin/env python3
"""EMULATOR ONLY. Runs shell commands in the native emulated radio over its UART2 root shell (boot.sh --cmd-sock
<sock>; upstream rcd330-fw's exec channel, the same framing as its tools/hmi_qemu.py exec_guest): no echo, no prompt,
output separate from the console log.

usage: guest.py [--sock /tmp/rcd330-cmd.sock] exec '<shell command>'       print the output, exit with its status
       guest.py [--sock ...] script <local file.sh> [arg ...]           copy the file to /tmp in the radio, run it
                                                                       with /bin/sh and the arguments
       guest.py [--sock ...] wait [seconds]                             wait until the shell answers
Used by scripts/desk-test.sh (monitor.py imports it) and for rehearsing tools/alps-phase0.sh in the emulator."""
import fcntl, hashlib, os, re, secrets, socket, sys, time

SOCK = '/tmp/rcd330-cmd.sock'


class Guest:
    def __init__(self, path=SOCK):
        self.path = path
        self.s = None

    def _connect(self, timeout):
        end = time.monotonic() + timeout
        while True:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.settimeout(2.0)
                s.connect(self.path)
                return s
            except OSError:
                s.close()
                if time.monotonic() > end:
                    raise
                time.sleep(0.2)

    def close(self):
        if self.s:
            try:
                self.s.close()
            except OSError:
                pass
        self.s = None

    def run(self, cmd, timeout=30.0):
        """(status, output bytes) of one shell command (a subshell, stderr included). One connection per command,
        under a lock file: QEMU's socket serves one client at a time, and several tools may share the channel."""
        with open(self.path + '.lock', 'a') as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            try:
                return self._run(cmd, timeout)
            finally:
                self.close()

    def _run(self, cmd, timeout):
        nonce = secrets.token_hex(6)
        end_re = re.compile(rb'__RCD330_RC__:(-?\d+):' + nonce.encode() + rb'\r?\n')
        payload = f"(\n{cmd}\n) 2>&1; printf '\\n__RCD330_RC__:%d:{nonce}\\n' $?\n".encode()
        deadline = time.monotonic() + timeout
        if self.s is None:
            self.s = self._connect(min(timeout, 15.0))
        s = self.s
        s.setblocking(False)   # drop what an earlier, timed-out command left
        try:
            while s.recv(65536):
                pass
        except (BlockingIOError, OSError):
            pass
        s.setblocking(True)
        # 8 bytes per 10 ms: the i.MX UART's receive FIFO must never fill (QEMU hands over a whole write at once)
        for i in range(0, len(payload), 8):
            s.sendall(payload[i:i + 8])
            time.sleep(0.01)
        buf = b''
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                self.close()
                raise TimeoutError(f'no answer within {timeout} s')
            s.settimeout(min(left, 1.0))
            try:
                d = s.recv(65536)
            except socket.timeout:
                continue
            if not d:
                self.close()
                raise ConnectionError('the radio closed the command channel')
            buf += d
            m = end_re.search(buf)
            if m:
                body = buf[:m.start()].replace(b'\r\n', b'\n')
                if body.endswith(b'\n'):
                    body = body[:-1]
                return int(m.group(1)), body

    def put(self, data, remote, timeout=120.0):
        """Write bytes to a file in the radio (text with a quoted here-document; the text must not hold the end word)."""
        word = '__WCP_EOF_' + secrets.token_hex(4)
        text = data.decode()
        assert word not in text and '\r' not in text
        rc, out = self.run(f"cat > {remote} <<'{word}'\n{text}{'' if text.endswith(chr(10)) else chr(10)}{word}",
                           timeout=timeout)
        if rc != 0:
            raise RuntimeError(f'writing {remote} failed: {out.decode(errors="replace")}')

    def wait(self, timeout=180.0):
        end = time.monotonic() + timeout
        while True:
            try:
                if self.run('echo ok', timeout=5)[1].strip() == b'ok':
                    return True
            except (OSError, TimeoutError, ConnectionError):
                self.close()
            if time.monotonic() > end:
                return False
            time.sleep(2)


def main(a):
    sock = SOCK
    if a[:1] == ['--sock']:
        sock, a = a[1], a[2:]
    g = Guest(sock)
    if a[:1] == ['exec'] and len(a) == 2:
        rc, out = g.run(a[1], timeout=float(os.environ.get('GUEST_TIMEOUT', '60')))
        sys.stdout.buffer.write(out)   # exactly what the command printed
        return rc
    if a[:1] == ['script'] and len(a) >= 2:
        with open(a[1], 'rb') as f:
            data = f.read()
        remote = f'/tmp/guest-{hashlib.sha256(data).hexdigest()[:12]}.sh'   # copied once per version of the file
        if g.run(f'[ -s {remote} ]', timeout=15)[0] != 0:
            g.put(data, remote + '.part')
            g.run(f'mv {remote}.part {remote}', timeout=15)
        args = ' '.join("'" + x.replace("'", "'\\''") + "'" for x in a[2:])
        rc, out = g.run(f'/bin/sh {remote} {args}', timeout=float(os.environ.get('GUEST_TIMEOUT', '60')))
        sys.stdout.buffer.write(out)   # exactly what the command printed
        return rc
    if a[:1] == ['wait']:
        return 0 if g.wait(float(a[1]) if len(a) > 1 else 180.0) else 1
    sys.exit(__doc__)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
