#!/usr/bin/env python3
"""EMULATOR ONLY. Live progress view of a desk test (scripts/desk-test.sh): reads the wireless test's logs inside the
native emulated radio over the UART2 command channel every few seconds, mirrors them to <out>/live/, shows a check
list, and at the end (the test's "== DONE", Ctrl-C, or the emulator gone) copies every log to <out>.

usage: monitor.py <out dir> [--sock /tmp/rcd330-cmd.sock] [--dongle VID:PID] [--boot-timeout s]
Only reads in the radio (cat, ls, dmesg, base64 of the test's own log files); writes only on the Mac."""
import base64, binascii, os, re, shutil, signal, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from guest import Guest  # noqa: E402

B = '/opt/dbg/busybox'   # the emulator layer's full busybox (tail, base64, head); not part of any package
CARD = '/mnt/sdcard'
FOLLOW = [   # (name in <out>/live, file in the radio)
    ('wcp-result.txt', '/tmp/wcp/result.log'),   # run.sh's log in RAM (since W004 the card copy lags up to 2 min)
    ('wcp-wifi-password.txt', f'{CARD}/wcp-wifi-password.txt'),
    ('wcpd.log', '/tmp/wcp/wcpd.log'),
    ('hostapd.log', '/tmp/wcp/hostapd.log'),
    ('udhcpd.log', '/tmp/wcp/udhcpd.log'),
    ('probe.log', '/tmp/wcp/probe.log'),
    ('boot.log', '/tmp/wcp/boot.log'),
    ('ssh.log', '/tmp/wcp/ssh.log'),
]
CHUNK = 49152   # at most this many new bytes per file and poll

# (key, text, file, pattern); "{1}" in the text is replaced by the first group of the match
STEPS = [
    ('run', 'card test running (test boot, {1} test)', 'wcp-result.txt', r'== wcp test 8, boot 2 \(test\), mode (\w+)'),
    ('usb', 'dongle seen on the radio\'s USB ({1})', '@usb', None),
    ('drv', 'Wi-Fi driver 8821cu loaded', 'wcp-result.txt', r'loading 8821cu\s*\n(?:\(card copy[^\n]*\n)?\s*result 0'),
    ('wlan', 'wlan0 (Wi-Fi) present', '@net', None),
    ('hci', 'hci0 (Bluetooth) present', '@bt', None),
    ('btfw', 'Bluetooth firmware loaded into the dongle', 'wcp-result.txt', r'== Bluetooth firmware\s*\n(?:.*\n)*?\s*exit 0'),
    ('ap', 'Wi-Fi access point up: RCD330-TEST, mode {1}', 'wcp-result.txt', r'access point up: (mode \S+ channel \d+)'),
    ('name', 'Bluetooth visible as "{1}"', 'wcpd.log', r'discoverable as (.+)'),
    ('pair', 'iPhone paired (Bluetooth)', 'wcpd.log', r'saved pairing|auto-confirming pairing request'),
    ('rfc', 'iPhone connected to the iAP2 channel (RFCOMM)', 'wcpd.log', r'phone connected over RFCOMM|opened iAP2 to known phone'),
    ('link', 'iAP2 link up', 'wcpd.log', r'\[iap2\] link up'),
    ('cert', 'iAP2: iPhone asks for the car\'s Apple certificate', 'wcpd.log', r'rx 0xAA00'),
    ('chip', 'Apple chip: none in the emulator, so iAP2 stops here (expected)', 'wcpd.log', r'certificate failed'),
    ('ident', 'identification accepted (needs the real chip)', 'wcpd.log', r'identification accepted'),
    ('wifi', 'Wi-Fi details sent to the iPhone (needs the real chip)', 'wcpd.log', r'tx 0x5703'),
    ('nomon', 'hostapd in driver-SME mode, no monitor interface (seen only with --hostapd-debug)', 'hostapd.log',
     r'monitor interface type - try to run without it'),
    ('wassoc', 'Wi-Fi: hostapd saw a device associate ({1})', 'hostapd.log', r'STA (\S+) IEEE 802\.11: associated'),
    ('wpa', 'Wi-Fi: WPA2 handshake done ({1}) (not shown for an open network)', 'hostapd.log',
     r'STA (\S+) WPA: pairwise key handshake completed'),
    ('join', 'a device joined the Wi-Fi ({1})', 'hostapd.log', r'AP-STA-CONNECTED (\S+)'),
    ('mdns', 'AirPlay stand-in announced on the Wi-Fi (mDNS)', 'probe.log', r'mDNS: announced'),
    ('air', 'first AirPlay request from a device', 'probe.log', r'connection from|request 1\b'),
]
BAD = [   # shown in the list when seen
    ('wcp-result.txt', r'== no wlan0, access point skipped', 'no wlan0: the access point was skipped (no dongle?)'),
    ('wcp-result.txt', r'== no hci0, pairing skipped', 'no hci0: Bluetooth pairing was skipped (no dongle?)'),
    ('wcp-result.txt', r'access point failed: mode a channel 36', 'access point on channel 36 failed (2.4 GHz tried next)'),
    ('wcp-result.txt', r'nothing to pair', 'nothing to pair: the test now only runs its load log'),
    ('wcpd.log', r'Bluetooth bring-up failed: .*', None),
    ('wcpd.log', r'authentication rejected by phone', None),
    ('hostapd.log', r'STA 00:c0:ca:\S+ IEEE 802\.11: disassociated',
     'hostapd got a join/leave in the old (broken) way: this driver is the one from W008 or older'),
]
HELP = """iPhone: 1. Settings > General > CarPlay > Available Cars (or Settings > Bluetooth): tap "RCD330 AIR".
 2. Expected end here: paired, then iAP2 stops at the Apple chip (the emulator has none; the car has one).
 3. Optional: join Wi-Fi RCD330-TEST by hand (password above; "Forget This Network" first if the iPhone knows it:
    the password is new every run). With --airplay appletv, Screen Mirroring
    may list "RCD330 AIR"; tapping it logs real AirPlay requests (it will not mirror).
 4. Afterwards forget "RCD330 AIR" and the RCD330-TEST Wi-Fi on the iPhone.
Ctrl-C: stop and copy the logs to build/desk-test/ (the test ends by itself after 5 min, or wcp-minutes.txt)."""


class Monitor:
    def __init__(self, out, sock, dongle):
        self.out, self.g, self.dongle = out, Guest(sock), (dongle or '').lower()
        self.off = {n: 0 for n, _ in FOLLOW}
        self.text = {n: '' for n, _ in FOLLOW}
        self.state = {'net': '', 'bt': '', 'usb': '', 'up': '?'}
        self.seen = {}      # step key -> (time, detail)
        self.bad = {}
        self.lines = []     # last interesting lines
        self.dmesg_last = -1.0
        self.tty = sys.stdout.isatty()
        self.t0 = time.time()
        os.makedirs(os.path.join(out, 'live'), exist_ok=True)

    def poll(self):
        parts = [f'B={B}',
                 'echo "@@up $(cat /proc/uptime)"',
                 'echo "@@net $($B ls /sys/class/net 2>/dev/null | $B tr \'\\n\' \' \')"',
                 'echo "@@bt $($B ls /sys/class/bluetooth 2>/dev/null | $B tr \'\\n\' \' \')"',
                 'u=; for d in /sys/bus/usb/devices/*; do [ -f $d/idVendor ] && u="$u $(cat $d/idVendor):$(cat $d/idProduct)"; done; echo "@@usb $u"']
        for n, f in FOLLOW:
            parts.append(f'if [ -f {f} ]; then echo "@@file {n} $($B stat -c %s {f})"; '
                         f'$B tail -c +{self.off[n] + 1} {f} | $B head -c {CHUNK} | $B base64; echo "@@end"; fi')
        parts.append('echo "@@dmesg"; $B dmesg | $B tail -n 80 | $B base64; echo "@@end"')
        rc, out = self.g.run('\n'.join(parts), timeout=40)
        self.parse(out.decode(errors='replace'))

    def parse(self, out):
        cur, size, b64 = None, 0, []
        for l in out.split('\n'):
            if l.startswith('@@file '):
                _, cur, size = l.split(' ', 2)
                size, b64 = int(size or 0), []
            elif l == '@@dmesg':
                cur, b64 = '@dmesg', []
            elif l == '@@end' and cur:
                data = base64.b64decode(''.join(b64)) if b64 else b''
                if cur == '@dmesg':
                    self.dmesg(data.decode(errors='replace'))
                else:
                    self.add(cur, size, data)
                cur = None
            elif cur:
                b64.append(l.strip())
            elif l.startswith('@@up '):
                self.state['up'] = l.split()[1] if len(l.split()) > 1 else '?'
            elif l.startswith(('@@net', '@@bt', '@@usb')):
                k, _, v = l.partition(' ')
                self.state[k[2:]] = v.strip()

    def add(self, name, size, data):
        if size < self.off[name]:   # the file was started again (run.sh empties wcp-result.txt at its start)
            self.off[name], self.text[name] = 0, ''
            with open(os.path.join(self.out, 'live', name), 'ab') as f:
                f.write(b'\n==== (the file was emptied in the radio and started again) ====\n')
            return
        if not data:
            return
        self.off[name] += len(data)
        with open(os.path.join(self.out, 'live', name), 'ab') as f:
            f.write(data)
        t = data.decode(errors='replace')
        self.text[name] += t
        for l in t.split('\n'):
            l = l.strip()
            if l and self.interesting(name, l):
                self.lines.append(f'{name.split(".")[0][:7]:7} {l[:150]}')
        self.lines = self.lines[-14:]

    @staticmethod
    def interesting(name, l):
        if name == 'probe.log':
            return not l.split(' ', 1)[-1].startswith('pkt ')
        if name == 'hostapd.log':
            return 'AP-' in l or 'STA' in l or 'fail' in l.lower()
        return name != 'wcp-wifi-password.txt'

    def dmesg(self, t):
        new = []
        for l in t.split('\n'):
            m = re.match(r'\[\s*(\d+\.\d+)\]', l)
            if m and float(m.group(1)) > self.dmesg_last:
                self.dmesg_last = float(m.group(1))
                new.append(l)
        if new:
            with open(os.path.join(self.out, 'live', 'dmesg.txt'), 'a') as f:
                f.write('\n'.join(new) + '\n')
            for l in new:
                if re.search(r'usb \d|rtl|RTW|8821|Bluetooth|btusb|hci0|wlan0|firmware', l, re.I):
                    self.lines.append(f'kernel  {l[:150]}')
            self.lines = self.lines[-14:]

    def check(self):
        now = time.strftime('%H:%M:%S')
        for key, label, src, pat in STEPS:
            if key in self.seen:
                continue
            detail = None
            if src == '@usb':
                ids = self.state['usb'].split()
                hit = [i for i in ids if i == self.dongle] if self.dongle else []
                detail = hit[0] if hit else None
            elif src == '@net':
                detail = 'wlan0' if 'wlan0' in self.state['net'].split() else None
            elif src == '@bt':
                detail = 'hci0' if 'hci0' in self.state['bt'].split() else None
            else:
                m = re.search(pat, self.text.get(src, ''))
                detail = (m.group(1) if m.groups() else m.group(0)) if m else None
            if detail:
                self.seen[key] = (now, label.replace('{1}', detail.strip()))
                if not self.tty:
                    print(f'{now} [x] {self.seen[key][1]}', flush=True)
        if (self.dongle and 'usb' not in self.seen and 'lost' not in self.bad
                and re.search(r'== no wlan0|== no hci0', self.text['wcp-result.txt'])):
            self.bad['lost'] = (now, 'the dongle never reached the radio: Ctrl-C, unplug and replug it, run again '
                                     '(details: boot.out and qemu-usb.txt in the log folder)')
            if not self.tty:
                print(f'{now} [!] {self.bad["lost"][1]}', flush=True)
        for src, pat, text in BAD:
            m = re.search(pat, self.text.get(src, ''))
            if m and pat not in self.bad:
                self.bad[pat] = (now, text or m.group(0))
                if not self.tty:
                    print(f'{now} [!] {self.bad[pat][1]}', flush=True)

    def password(self):
        p = self.text.get('wcp-wifi-password.txt', '').strip()
        if p:
            return p
        m = re.search(r'Wi-Fi RCD330-TEST password: (\S+)', self.text.get('wcp-result.txt', ''))
        return m.group(1) if m else '(not made yet)'

    def show(self):
        if not self.tty:
            return
        cols, rows = shutil.get_terminal_size((100, 40))
        o = ['\033[H\033[2J',
             f'RCD330 desk test (emulator)  radio uptime {self.state["up"]} s  dongle: {self.dongle or "none passed"}',
             f'Wi-Fi: RCD330-TEST  password: {self.password()}   Bluetooth: RCD330 AIR', '']
        help_ = HELP.split('\n')
        done = [f'  [x] {self.seen[k][0]}  {self.seen[k][1]}' for k, _, _, _ in STEPS if k in self.seen]
        todo = [f'  [ ]           {l.replace(" ({1})", "").replace("{1}", "...")}' for k, l, _, _ in STEPS
                if k not in self.seen]
        bad = [f'  [!] {t}  {text}' for t, text in self.bad.values()]
        # a small window: the next two open steps only, then the help shortened, so the top never scrolls away
        if len(o) + len(done) + len(todo) + len(bad) + len(help_) + 4 > rows and len(todo) > 2:
            todo = todo[:2] + [f'  [ ]           ... and {len(todo) - 2} more']
        if len(o) + len(done) + len(todo) + len(bad) + len(help_) + 4 > rows:
            help_ = help_[:2] + help_[-1:]
        o += done + todo + bad
        room = rows - len(o) - len(help_) - 3   # latest lines only as far as the window allows
        o += ['', 'Latest log lines:'] + [f'  {l}' for l in (self.lines[-room:] if room > 0 else [])] + [''] + help_
        sys.stdout.write('\n'.join(l[:cols - 1] for l in o) + '\n')
        sys.stdout.flush()

    def done(self):
        return '== DONE' in self.text['wcp-result.txt']

    def final(self):
        """Copy every log of the test (card, /tmp/wcp, dmesg, processes) to <out>."""
        print('copying the logs from the radio ...', flush=True)
        got = []
        try:
            rc, out = self.g.run(f'B={B}; for f in {CARD}/wcp-* /tmp/wcp/*.log /tmp/wcp/*.conf; do [ -f "$f" ] && echo "$f"; done',
                                 timeout=30)
            for f in out.decode(errors='replace').split():
                rc, b = self.g.run(f'{B} base64 "{f}"', timeout=120)
                if rc == 0:
                    sub = 'card' if f.startswith(CARD) else 'tmp-wcp'
                    os.makedirs(os.path.join(self.out, sub), exist_ok=True)
                    with open(os.path.join(self.out, sub, os.path.basename(f)), 'wb') as h:
                        h.write(base64.b64decode(b))
                    got.append(f'{sub}/{os.path.basename(f)}')
            for name, cmd in (('dmesg.txt', f'{B} dmesg'), ('processes.txt', f'{B} ps w'),
                              ('usb-in-radio.txt', 'for d in /sys/bus/usb/devices/*; do [ -f $d/idVendor ] && '
                               'echo "$d $(cat $d/idVendor):$(cat $d/idProduct) $(cat $d/speed 2>/dev/null) Mb/s"; done'),
                              ('network.txt', f'{B} ifconfig -a; ls -l /sys/class/net /sys/class/bluetooth')):
                rc, b = self.g.run(cmd, timeout=60)
                with open(os.path.join(self.out, name), 'wb') as h:
                    h.write(b + b'\n')
                got.append(name)
        except (OSError, TimeoutError, ConnectionError, RuntimeError, ValueError, binascii.Error) as e:
            print(f'  stopped copying: {e} (the live copies in {self.out}/live are kept)')
        print(f'  copied: {" ".join(got) if got else "nothing"}', flush=True)
        with open(os.path.join(self.out, 'steps.txt'), 'w') as h:
            for key, label, _, _ in STEPS:
                h.write(f'[x] {self.seen[key][0]} {self.seen[key][1]}\n' if key in self.seen else f'[ ] {label}\n')
            for t, text in self.bad.values():
                h.write(f'[!] {t} {text}\n')
        return got


def main(a):
    if not a or a[0].startswith('-'):
        sys.exit(__doc__)
    out, sock, dongle, boot_to = a[0], '/tmp/rcd330-cmd.sock', None, 300.0
    i = 1
    while i < len(a):
        if a[i] == '--sock':
            sock = a[i + 1]
        elif a[i] == '--dongle':
            dongle = a[i + 1]
        elif a[i] == '--boot-timeout':
            boot_to = float(a[i + 1])
        else:
            sys.exit(f'unknown argument {a[i]}')
        i += 2
    m = Monitor(out, sock, dongle)
    MON.append(m)
    stop = {'now': False}
    signal.signal(signal.SIGINT, lambda *_: stop.update(now=True))
    signal.signal(signal.SIGTERM, lambda *_: stop.update(now=True))
    print('waiting for the emulated radio to boot (its command channel) ...', flush=True)
    end = time.time() + boot_to
    while not stop['now']:
        try:
            if m.g.run('echo ok', timeout=5)[1].strip() == b'ok':
                break
        except (OSError, TimeoutError, ConnectionError):
            m.g.close()
        if time.time() > end:
            print('the radio did not answer on its command channel: is the emulator running?')
            return 1
        time.sleep(2)
    print('radio answers; the wireless test starts about 10-30 s after power-on', flush=True)
    fails = 0
    while not stop['now']:
        try:
            m.poll()
            fails = 0
        except (OSError, TimeoutError, ConnectionError, ValueError, binascii.Error) as e:   # ValueError: garbled
            fails += 1
            m.g.close()
            if fails >= 5:
                print(f'the radio stopped answering ({e}); is the emulator still running?')
                break
        m.check()
        m.show()
        if m.done():
            print('the test in the radio has ended (== DONE)', flush=True)
            break
        for _ in range(6):
            if stop['now']:
                break
            time.sleep(0.5)
    return 0


def run(a):
    try:
        return main(a)
    finally:
        signal.signal(signal.SIGINT, signal.SIG_IGN)   # a second Ctrl-C must not cut the copy short
        if MON:
            MON[0].final()


MON = []   # the running monitor, for the final copy whatever happens

if __name__ == '__main__':
    sys.exit(run(sys.argv[1:]))
