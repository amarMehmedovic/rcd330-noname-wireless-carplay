#!/usr/bin/env python3
"""End-to-end test of the translator's radio side by VMF (WCP_RADIO_HOOK=vmf) on the build machine:

    fake_wireless_iphone.py --> wcpd --translate lo --> mock_radio_airplay.py --listen-after (carplayd's :5000)
                                       |
                                       +--> mock_wcp_vmf.py (the wcp-vmf helper + a pretend connect_mgr/HMI)

The pretend HMI starts CarPlay (129:14, 129:20) the way the emulator's HMI did in runs M5/C1/R1, and only then
does the pretend carplayd listen on TCP 5000. Both stand-ins are ours: a pass shows the translator follows our
reading of the emulator runs, not that the real radio agrees.

Scenarios, in order, against ONE running translator (same iPhone, Bluetooth address AA:BB:CC:DD:EE:FF):
  1 new-phone       page 115, the pretend user presses Connect after 2 s, full session, end messages
  2 known-phone     page 113 at once (same serial), full session
  2b foreign-name   mid-session another 201:3 (no cable): the translator sends its name (201:3) once more
  3 nothing-starts  the HMI never starts CarPlay: one start, undone, refused; a second try is refused without
                    any VMF message (no loop); then the retry window (WCP_VMF_RETRY_SECS=25 here) runs out
  4 cable-mid       connect_mgr reports an iOS USB device mid-session (add, its name, its serial): teardown, and NO
                    VMF message after it (no name either)
  5 cable-before    connect_mgr's cable add before the session: refused, no VMF message, radio never contacted
  6 dongle-unplug   the Wi-Fi interface vanishes mid-session: teardown, then the end messages
  7 helper-dies     the helper exits mid-session: the session goes on; the end messages cannot be sent
  8 echo            the next session restarts the helper; VMF hands our own messages back: still no "cable"
  8b standby-mid   the power state file (power.rs, run.sh's watcher) says standby mid-session: TEARDOWN, the end
                    messages, flag removed; while in standby a new session is refused without any VMF message
  8c after-wake     the file says awake again: the next session starts at once (standby counted as no failed start)
  power-watch       `wcpd --power-watch` with the stand-in helper: 12:1 [2,...] -> state=standby, [3,...] -> awake,
                    12:4 and other groups ignored, every 12:1 logged with its raw bytes
  9 sigterm-mid     wcpd gets TERM mid-session (as run.sh stops it): TEARDOWN to the radio, the end messages, the
                    helper told to quit after it answered them, flag removed, wcpd exits 0 within 12 s
 10 sigterm-start   a second translator gets TERM while its start waits for the radio (the HMI never starts
                    CarPlay, start wait 30 s): it gives up at once, undoes (end messages), exits 0, radio untouched; this
                    translator knows no name for the phone: no 201:3 of its own
Every start: connect_mgr's 201:3 and 201:4 first, then ours in the same order (name "Anna's iPhone", from
WCP_PHONE_NAME "Anna’s iPhone": UTF-8, the curly apostrophe as ', zero-padded to 20 bytes), then 201:8 [2,1], [5,1].

usage (inside the rcd330-build image, from the repo root):
  python3 test/sim/run_translator_vmf_e2e.py <wcpd binary> <scratch dir> [runner prefix, e.g. qemu-arm]
"""
import json, os, shutil, signal, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
wcpd, work = sys.argv[1], os.path.abspath(sys.argv[2])
prefix = sys.argv[3:]
IFACE = 'lo'
shutil.rmtree(work, ignore_errors=True)
root, state, vdir = os.path.join(work, 'guard-root'), os.path.join(work, 'state'), os.path.join(work, 'vmf')
for d in (f'sys/class/net/{IFACE}', 'sys/bus/usb/devices/1-1', 'proc/net'):
    os.makedirs(os.path.join(root, d), exist_ok=True)
open(os.path.join(root, 'sys/bus/usb/devices/1-1/idVendor'), 'w').write('0bda\n')  # the RTL8821CU dongle itself
for t in ('tcp', 'tcp6'):
    os.symlink(f'/proc/net/{t}', os.path.join(root, 'proc/net', t))
os.makedirs(state); os.makedirs(vdir); os.makedirs(os.path.join(work, 'card'))
LISTEN = os.path.join(work, 'carplayd-up')
FLAG = os.path.join(work, 'tmp-wcp', 'wireless-session')
VLOG = os.path.join(work, 'card', 'wcp-vmf.txt')
EVENTS = os.path.join(vdir, 'events.jsonl')

POWER = os.path.join(work, 'power')
def power(state):
    open(POWER + '.tmp', 'w').write(f'state={state}\nmode=-\nup=0\nraw=\n'); os.rename(POWER + '.tmp', POWER)
power('awake')

def ctl(**kw):
    c = {'user': 'connect', 'user_delay': 2, 'listen_file': LISTEN}; c.update(kw)
    json.dump(c, open(os.path.join(vdir, 'control.json'), 'w'))

def inject(line):
    open(os.path.join(vdir, 'inject'), 'a').write(line + '\n')

def dongle(present):
    p = os.path.join(root, f'sys/class/net/{IFACE}')
    if present: os.makedirs(p, exist_ok=True)
    else: shutil.rmtree(p, ignore_errors=True)

ctl()
env = dict(os.environ, WCP_STATE_DIR=state, WCP_GUARD_ROOT=root, WCP_RADIO='127.0.0.1:5000', WCP_TRANSLATE_PORT='7000', WCP_PIN='3939',
           WCP_RADIO_HOOK='vmf', WCP_VMF_HELPER=os.path.join(HERE, 'mock_wcp_vmf.py'), MOCK_VMF_DIR=vdir,
           WCP_PHONE_BT='AA:BB:CC:DD:EE:FF', WCP_PHONE_NAME='Anna’s iPhone', WCP_PHONES_FILE=os.path.join(work, 'no-phones'), WCP_WIRELESS_FLAG=FLAG, WCP_VMF_LOG=VLOG, WCP_VMF_LOG_MAX='300000',
           WCP_VMF_STEP_MS='300', WCP_VMF_START_SECS='6', WCP_VMF_PORT_SECS='5', WCP_VMF_RETRY_SECS='25', WCP_VMF_CLOSE_WAIT_MS='400',
           WCP_STAT_SECS='1', WCP_POWER_FILE=os.path.join(work, 'power'))  # stat lines (stats.rs) every second, so that short test sessions get some
tout = os.path.join(work, 'translator.out')
tlog = open(tout, 'w')
tr = subprocess.Popen(prefix + [wcpd, '--translate', IFACE, os.path.join(work, 'translate.log')], env=env, stdout=tlog, stderr=subprocess.STDOUT)
t0 = time.time()
while time.time() - t0 < 30 and 'listening on port' not in open(tout).read(): time.sleep(0.1)
time.sleep(1.5)  # the helper's "ready"

failures, summary = [], []
def check(name, cond, what): (summary if cond else failures).append(f'{name}: {"ok" if cond else "FAILED"}: {what}')

def events(t_from, t_to=None):
    ev = [json.loads(l) for l in open(EVENTS)] if os.path.exists(EVENTS) else []
    return [e for e in ev if e['t'] >= t_from and (t_to is None or e['t'] <= t_to)]
def sends(ev): return [e['line'] for e in ev if e['kind'] == 'send']

SERIAL = 'WCP-AABBCCDDEEFF'
NAME = 'send 201 3 ' + ' '.join(str(b) for b in b"Anna's iPhone".ljust(20, b'\0'))
START_NONAME = ['send 200 1 0 0 1 24 0', 'send 201 4 ' + ' '.join(str(b) for b in SERIAL.encode() + b'\0'), 'send 201 8 2 1', 'send 201 8 5 1']
START = START_NONAME[:1] + [NAME] + START_NONAME[1:]
CABLE_IN = ['msg 200 1 5 00 01 01 18 00', 'msg 201 3 20 69 50 68 6f 6e 65' + ' 00' * 14, 'msg 201 4 13 44 4e 50 31 32 33 34 35 36 37 38 39 00']
END = ['send 201 8 3 0', 'send 200 1 1 1 0 24 0']

def scenario(name, fake_args=(), during=None, mock_timeout=40):
    if os.path.exists(LISTEN): os.remove(LISTEN)
    mres, fres = os.path.join(work, f'{name}-radio.json'), os.path.join(work, f'{name}-iphone.json')
    mock = subprocess.Popen([sys.executable, '-I', os.path.join(HERE, 'mock_radio_airplay.py'), mres, '--timeout', str(mock_timeout), '--listen-after', LISTEN],
                            stdout=open(os.path.join(work, f'{name}-radio.out'), 'w'), stderr=subprocess.STDOUT)
    while not os.path.exists(mres + '.ready'): time.sleep(0.05)
    t = time.time()
    fake = subprocess.Popen([sys.executable, '-I', os.path.join(HERE, 'fake_wireless_iphone.py'), '127.0.0.1', '7000', fres, *fake_args],
                            stdout=open(os.path.join(work, f'{name}-iphone.out'), 'w'), stderr=subprocess.STDOUT, env=dict(os.environ, FAKE_IPHONE_STATE=work))
    when = {}
    if during:
        time.sleep(during[0]); when['t'] = time.time(); during[1]()
    fake.wait(timeout=90)
    mock.wait(timeout=mock_timeout + 10)
    time.sleep(1.5)  # the end messages (after up to 0.4 s waiting for carplay_App's 195:2, which the mock never sends)
    return json.load(open(mres)), json.load(open(fres)), fake.returncode, t, when.get('t')

def session_ok(name, m, f, rc):
    check(name, rc == 0 and not f['errors'], f'fake iPhone finished without errors {f["errors"]}')
    check(name, not m['errors'] and m['teardown'], f'mock radio: no errors, TEARDOWN seen {m["errors"]}')
    check(name, f['screen_sent_sha256'] and m['screen']['video_sha256'] == f['screen_sent_sha256'], 'every video frame arrived re-keyed')
    # the timing log (stats.rs): the session's stat end summary counts every video frame the iPhone sent
    ends = [l for l in open(os.path.join(work, 'translate.log'), errors='replace') if 'stat end:' in l]
    n = len(f['screen_sent_sha256'])
    check(name, ends and f'frames in {n} out {n} dropped 0;' in ends[-1], f'stat end summary: {n} video frames in and out, none dropped')

def started_properly(name, m, ev):
    check(name, m['listen_at'] and m['first_connection_at'] and m['first_connection_at'] >= m['listen_at'],
          'the translator connected to :5000 only after the pretend carplayd started listening (after 129:20)')
    cm = next((e['t'] for e in ev if e['kind'] == 'emit' and e['line'] == 'msg 201 4 1 00'), None)
    ours = next((e['t'] for e in ev if e['kind'] == 'send' and e['line'].startswith('send 201 4 ')), None)
    check(name, cm and ours and cm < ours, "connect_mgr's empty serial came before ours")
    cmn = next((e['t'] for e in ev if e['kind'] == 'emit' and e['line'].startswith('msg 201 3 20 00')), None)
    oursn = next((e['t'] for e in ev if e['kind'] == 'send' and e['line'].startswith('send 201 3 ')), None)
    check(name, cmn and oursn and cmn < oursn < ours, "connect_mgr's empty name came first, then our name, then our serial")
    check(name, any(e['kind'] == 'note' and e['line'] == "tile name \"Anna's iPhone\" (20 bytes)" for e in ev), "the pretend HMI got the name (UTF-8), 20 bytes")
    check(name, not any(l.startswith('send 129') for l in sends(ev)), 'the translator sent no 129:14/129:20 itself (the HMI does)')
    check(name, any(e['kind'] == 'note' and 'flag present' in e['line'] for e in ev), "the dual-mode plug-in's flag file was there at 129:20")

def tail(path, n=40):
    print(''.join(open(path).readlines()[-n:]))

try:
    # 1 new phone: page 115, Connect after 2 s
    m, f, rc, t, _ = scenario('1-new-phone')
    ev = events(t)
    session_ok('1-new-phone', m, f, rc)
    check('1-new-phone', sends(ev) == START + END, f'VMF sends: start sequence, then the end messages {sends(ev)}')
    check('1-new-phone', any('page 115' in e['line'] for e in ev) and any('pressed Connect' in e['line'] for e in ev), 'new phone: page 115, then Connect')
    started_properly('1-new-phone', m, ev)
    check('1-new-phone', not os.path.exists(FLAG), 'plug-in flag removed after the session')

    # 2 known phone: same serial, page 113 at once
    m, f, rc, t, _ = scenario('2-known-phone')
    ev = events(t)
    session_ok('2-known-phone', m, f, rc)
    check('2-known-phone', sends(ev) == START + END, f'same serial, same sequence {sends(ev)}')
    check('2-known-phone', any('page 113 for known ' + SERIAL in e['line'] for e in ev) and not any('page 115' in e['line'] for e in ev), 'known phone: page 113, no question')
    started_properly('2-known-phone', m, ev)
    check('2-known-phone', json.load(open(os.path.join(vdir, 'hmi-list.json'))) == [SERIAL], 'one phone-list slot used in all')

    # 2b another 201:3 mid-session, no cable (as after a type-0 add): our name once more, nothing else
    m, f, rc, t, _ = scenario('2b-foreign-name', ['--frames', '200'], during=(6, lambda: inject('msg 201 3 20' + ' 00' * 20)))
    ev = events(t)
    session_ok('2b-foreign-name', m, f, rc)
    check('2b-foreign-name', sends(ev) == START + [NAME] + END, f'start, our name once more, end {sends(ev)}')
    check('2b-foreign-name', 'replaced ours in the App-Connect tile' in open(tout).read(), 'the translator logged why it sent the name again')

    # 3 the HMI never starts CarPlay
    ctl(hmi_off=True)
    m, f, rc, t, _ = scenario('3-nothing-starts', ['--expect-refusal'], mock_timeout=10)
    failed_at = time.time() - 1.5  # about when the start was given up (the radio stand-in waits 10 s in all)
    ev = events(t)
    check('3-nothing-starts', f.get('refused') and not f['errors'], f'iPhone refused (status {f.get("refused")}) {f["errors"]}')
    check('3-nothing-starts', sends(ev) == START + END, f'one start, then undone {sends(ev)}')
    check('3-nothing-starts', m['connections'] == 0, 'radio never contacted')
    t2 = time.time()
    m, f, rc, _, _ = scenario('3b-retry-refused', ['--expect-refusal'], mock_timeout=4)
    check('3-nothing-starts', f.get('refused') and sends(events(t2)) == [], f'a second try at once: refused with no VMF message {sends(events(t2))}')
    check('3-nothing-starts', 'not trying again' in open(tout).read(), 'the translator logged why it does not retry')
    ctl(); time.sleep(max(0, failed_at + 26 - time.time()))  # retry window (25 s) over

    # 4 cable mid-session (connect_mgr reports an iPhone)
    m, f, rc, t, tc = scenario('4-cable-mid', ['--expect-drop', '--frames', '200'], during=(6, lambda: inject('\n'.join(CABLE_IN))))
    ev = events(t)
    check('4-cable-mid', f['dropped'] and not f['errors'] and m['teardown'], f'session torn down after the cable add {f["errors"]}')
    check('4-cable-mid', sends(ev) == START, f'start sequence only: nothing sent after the cable add, no name either {sends(ev)}')
    check('4-cable-mid', any(e['kind'] == 'emit' and e['line'] == CABLE_IN[1] for e in ev), "connect_mgr's name for the cable iPhone was on the bus")
    check('4-cable-mid', not os.path.exists(FLAG), 'plug-in flag removed')
    # 5 the cable is still in: a new session is refused without a word on VMF
    t = time.time()
    m, f, rc, _, _ = scenario('5-cable-before', ['--expect-refusal'], mock_timeout=5)
    check('5-cable-before', f.get('refused') and m['connections'] == 0 and sends(events(t)) == [], f'refused, radio untouched, no VMF message {sends(events(t))}')
    inject('msg 200 1 5 01 01 00 18 00'); time.sleep(0.6)

    # 6 dongle unplugged mid-session
    m, f, rc, t, _ = scenario('6-dongle-unplug', ['--expect-drop', '--frames', '200'], during=(6, lambda: dongle(False)))
    ev = events(t)
    check('6-dongle-unplug', f['dropped'] and m['teardown'], 'session torn down after the dongle vanished')
    check('6-dongle-unplug', sends(ev) == START + END, f'end messages sent (the port is free) {sends(ev)}')
    check('6-dongle-unplug', not os.path.exists(FLAG), 'plug-in flag removed')
    dongle(True)

    # 7 the helper dies mid-session
    m, f, rc, t, _ = scenario('7-helper-dies', ['--frames', '200'], during=(6, lambda: open(os.path.join(vdir, 'die'), 'w').write('x')))
    ev = events(t)
    session_ok('7-helper-dies', m, f, rc)
    check('7-helper-dies', sends(ev) == START, f'no end messages possible {sends(ev)}')
    check('7-helper-dies', 'helper ended' in open(tout).read(), 'the translator logged the helper ending')

    # 8 restarted helper, VMF hands our own messages back
    ctl(echo=True)
    m, f, rc, t, _ = scenario('8-echo')
    ev = events(t)
    session_ok('8-echo', m, f, rc)
    check('8-echo', sends(ev) == START + END, f'full sequence with echo {sends(ev)}')
    check('8-echo', len(open(os.path.join(vdir, 'spawns')).read()) == 2, 'the helper was started again for this session')
    check('8-echo', 'own messages back' in open(tout).read(), 'our own messages coming back were recognised (not taken for connect_mgr\'s)')

    # the SD-card log
    vl = open(VLOG).read()
    check('vmf-log', all(x in vl for x in ('vmf -> 200:1 [0,0,1,24,0]', '"WCP-AABBCCDDEEFF"', '129:19', 'connect_mgr reports a USB iOS device',
                                           'did not start within', 'helper stderr: mock wcp-vmf: started')),
          'the VMF log holds sends, the serial, heartbeats, cable detection, timeouts and the helper\'s stderr')
    check('vmf-log', '129:19' not in open(os.path.join(work, 'translate.log')).read(), 'heartbeats only in the VMF log')

    # 8b standby mid-session: the session ends the normal way; nothing starts while in standby
    m, f, rc, t, ts = scenario('8b-standby-mid', ['--expect-drop', '--frames', '200'], during=(6, lambda: power('standby')))
    ev = events(t)
    check('8b-standby-mid', f['dropped'] and m['teardown'], 'session torn down after standby')
    check('8b-standby-mid', sends(ev) == START + END, f'start sequence, then the end messages {sends(ev)}')
    check('8b-standby-mid', not os.path.exists(FLAG), 'plug-in flag removed')
    out = open(tout).read()
    check('8b-standby-mid', 'power: the radio went to standby' in out and 'power: session' in out and 'ended after' in out, 'the translator logged the standby end')
    t = time.time()
    m, f, rc, _, _ = scenario('8b-standby-refused', ['--expect-refusal'], mock_timeout=5)
    check('8b-standby-mid', f.get('refused') and m['connections'] == 0 and sends(events(t)) == [], f'in standby: refused, radio untouched, no VMF message {sends(events(t))}')
    # 8c awake again: the next session starts at once (no retry wait)
    power('awake'); time.sleep(1.2)
    m, f, rc, t, _ = scenario('8c-after-wake')
    ev = events(t)
    session_ok('8c-after-wake', m, f, rc)
    check('8c-after-wake', sends(ev) == START + END, f'full sequence after the wake {sends(ev)}')
    check('8c-after-wake', 'power: the radio is awake again' in open(tout).read(), 'the translator logged the wake')

    # power-watch: the watcher process with the stand-in helper (its own mock folder)
    pdir = os.path.join(work, 'pw-vmf'); os.makedirs(pdir)
    pfile = os.path.join(work, 'pw-state')
    pout = os.path.join(work, 'power-watch.out')
    pw = subprocess.Popen(prefix + [wcpd, '--power-watch', pfile, os.path.join(HERE, 'mock_wcp_vmf.py')], env=dict(env, MOCK_VMF_DIR=pdir),
                          stdout=open(pout, 'w'), stderr=subprocess.STDOUT)
    def pstate():
        try: return next((l[6:].strip() for l in open(pfile) if l.startswith('state=')), None)
        except OSError: return None
    def pwait(want, secs=10):
        t0 = time.time()
        while time.time() - t0 < secs and pstate() != want: time.sleep(0.1)
        return pstate()
    try:
        check('power-watch', pwait('awake') == 'awake', 'starts as awake (no replay of the mode)')
        time.sleep(1.5)
        open(os.path.join(pdir, 'inject'), 'a').write('msg 12 4 4 05 00 00 00\nmsg 16 1 4 03 02 00 00\n'); time.sleep(1)
        check('power-watch', pstate() == 'awake', '12:4 and 16:1 change nothing')
        open(os.path.join(pdir, 'inject'), 'a').write('msg 12 1 4 02 00 00 00\n')
        check('power-watch', pwait('standby') == 'standby', '12:1 [2,0,0,0] -> standby')
        st = open(pfile).read()
        check('power-watch', 'mode=2' in st and 'raw=02 00 00 00' in st, f'mode and raw bytes in the state file {st!r}')
        open(os.path.join(pdir, 'inject'), 'a').write('msg 12 1 4 07 00 00 00\n')
        check('power-watch', pwait('awake') == 'awake', '12:1 [7,...] (power button, user off) -> awake')
        open(os.path.join(pdir, 'inject'), 'a').write('msg 12 1 4 08 00 00 00\n')
        check('power-watch', pwait('standby') == 'standby', '12:1 [8,...] (partial run) -> standby')
        open(os.path.join(pdir, 'inject'), 'a').write('msg 12 1 4 03 00 01 00\n')
        check('power-watch', pwait('awake') == 'awake', '12:1 [3,0,1,0] (run) -> awake')
        o = open(pout).read()
        check('power-watch', 'raw [02 00 00 00]: awake -> standby' in o and 'raw [03 00 01 00]: standby -> awake' in o, 'every 12:1 logged with its raw bytes')
        open(os.path.join(pdir, 'die'), 'w').write('x')
        t0 = time.time()
        while time.time() - t0 < 12 and 'start 2)' not in open(pout).read(): time.sleep(0.2)
        check('power-watch', 'start 2)' in open(pout).read() and pstate() == 'awake', 'the helper is started again after it ended; the state stays')
    finally:
        pw.kill(); pw.wait()

    # 9 TERM mid-session (last: it ends the translator)
    stopped = {}
    def term():
        stopped['t'] = time.time(); tr.send_signal(signal.SIGTERM)
        try: stopped['rc'] = tr.wait(timeout=12)
        except subprocess.TimeoutExpired: stopped['rc'] = None
        stopped['t_exit'] = time.time()
    m, f, rc, t, tt = scenario('9-sigterm-mid', ['--expect-drop', '--frames', '200'], during=(6, term))
    ev = events(t)
    check('9-sigterm-mid', stopped.get('rc') == 0, f'wcpd exited 0 after TERM (rc {stopped.get("rc")}) in {stopped.get("t_exit", 0) - stopped.get("t", 0):.1f} s')
    check('9-sigterm-mid', f['dropped'] and m['teardown'], 'the iPhone was dropped and the radio got its TEARDOWN')
    check('9-sigterm-mid', sends(ev) == START + END, f'start sequence, then the end messages {sends(ev)}')
    qt = next((e['t'] for e in ev if e['kind'] == 'note' and e['line'] == 'quit'), None)
    last = max((e['t'] for e in ev if e['kind'] == 'send'), default=None)
    check('9-sigterm-mid', qt and last and qt > last, 'the helper was told to quit only after the last end message')
    check('9-sigterm-mid', not os.path.exists(FLAG), 'plug-in flag removed')
    out = open(tout).read()
    check('9-sigterm-mid', 'stopping: session' in out and 'ended after' in out and 'stopped' in out, 'the translator logged the clean stop')

    # 10 TERM while the start waits for the radio (the radio control is busy in begin()): a second translator
    ctl(hmi_off=True)
    tout2 = os.path.join(work, 'translator2.out')
    env2 = {k: v for k, v in env.items() if k != 'WCP_PHONE_NAME'}
    tr2 = subprocess.Popen(prefix + [wcpd, '--translate', IFACE, os.path.join(work, 'translate2.log')], env=dict(env2, WCP_VMF_START_SECS='30'),
                           stdout=open(tout2, 'w'), stderr=subprocess.STDOUT)
    t0 = time.time()
    while time.time() - t0 < 30 and 'listening on port' not in open(tout2).read(): time.sleep(0.1)
    time.sleep(1.5)
    stopped2 = {}
    def term2():
        stopped2['t'] = time.time(); tr2.send_signal(signal.SIGTERM)
        try: stopped2['rc'] = tr2.wait(timeout=12)
        except subprocess.TimeoutExpired: stopped2['rc'] = None
        stopped2['t_exit'] = time.time()
    m, f, rc, t, _ = scenario('10-sigterm-start', ['--expect-refusal'], during=(9, term2), mock_timeout=20)
    ev = events(t)
    secs = stopped2.get('t_exit', 0) - stopped2.get('t', 0)
    check('10-sigterm-start', stopped2.get('rc') == 0 and secs < 6, f'wcpd exited 0 after TERM (rc {stopped2.get("rc")}) in {secs:.1f} s, not after the 30 s start wait')
    check('10-sigterm-start', any(e['kind'] == 'note' and 'HMI does not start' in e['line'] for e in ev), 'TERM came while the start waited for the HMI')
    check('10-sigterm-start', sends(ev) == START_NONAME + END and m['connections'] == 0, f'start undone (end messages), radio never contacted, no name of ours {sends(ev)}')
    check('10-sigterm-start', 'name is not known yet' in open(tout2).read(), 'the translator logged that it knows no name')
    check('10-sigterm-start', not os.path.exists(FLAG), 'plug-in flag removed')
    check('10-sigterm-start', 'wcpd is stopping' in open(tout2).read(), 'the translator logged why the start was given up')
finally:
    if 'tr2' in globals() and tr2.poll() is None: tr2.kill()
    tr.send_signal(signal.SIGTERM)
    try: tr.wait(timeout=5)
    except subprocess.TimeoutExpired: tr.kill()

print('\n'.join(summary))
if failures:
    print('\n'.join(failures)); tail(tout); sys.exit(1)
print(f'ALL {len(summary)} CHECKS PASSED')
