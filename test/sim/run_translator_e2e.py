#!/usr/bin/env python3
"""End-to-end test of the translator on the build machine (no radio, no emulator):

    fake_wireless_iphone.py  --Wi-Fi side-->  wcpd --translate lo  --radio side-->  mock_radio_airplay.py

Scenarios, in order, against ONE running translator:
  1 first-pairing   pair-setup + pair-verify, full session, TEARDOWN
  2 verify-only     pair-verify only (as the captured wireless sessions), full session
  3 dongle-unplug   the Wi-Fi interface vanishes mid-session -> translator tears the radio session down
  4 cable-present   an Apple USB device is present -> translator refuses, never connects to the radio
  5 back-to-wifi    cable gone, dongle back -> a new session works
  6 hub             a cable iPhone appears mid-session -> translator tears down
  7 reconnect       a second iPhone connection (the phone came back without closing the old one)
                    ends the old session and gets its own
The wired/dongle state is simulated in a scratch tree (WCP_GUARD_ROOT; its proc/net links to the real one).

usage (inside the rcd330-build image, from the repo root):
  python3 test/sim/run_translator_e2e.py <wcpd binary> <scratch dir> [runner prefix, e.g. qemu-arm]
  FAKE_IPHONE_BIN=<fake-iphone binary> python3 test/sim/run_translator_e2e.py ...
      the same checks with the Rust fake iPhone (test/sim/fake-iphone-rs, the one that also runs inside the
      emulated radio) in place of fake_wireless_iphone.py; the runner prefix applies to it too.
ARM binaries also run with no prefix where the kernel has binfmt_misc for ARM (the Docker VM on the Mac does).
"""
import hashlib, json, os, re, shutil, signal, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
wcpd, work = sys.argv[1], os.path.abspath(sys.argv[2])
prefix = sys.argv[3:]
FAKE_BIN = os.environ.get('FAKE_IPHONE_BIN')

def fake_cmd(*args):
    if FAKE_BIN: return prefix + [FAKE_BIN, *args]
    return [sys.executable, '-I', os.path.join(HERE, 'fake_wireless_iphone.py'), *args]
IFACE = 'lo'
shutil.rmtree(work, ignore_errors=True)
root, state = os.path.join(work, 'guard-root'), os.path.join(work, 'state')
for d in (f'sys/class/net/{IFACE}', 'sys/bus/usb/devices/1-1', 'proc/net'):
    os.makedirs(os.path.join(root, d), exist_ok=True)
open(os.path.join(root, 'sys/bus/usb/devices/1-1/idVendor'), 'w').write('0bda\n')  # the RTL8821CU dongle itself
for t in ('tcp', 'tcp6'):
    os.symlink(f'/proc/net/{t}', os.path.join(root, 'proc/net', t))
os.makedirs(state)

def dongle(present):
    p = os.path.join(root, f'sys/class/net/{IFACE}')
    if present: os.makedirs(p, exist_ok=True)
    else: shutil.rmtree(p, ignore_errors=True)

def cable(present):
    p = os.path.join(root, 'sys/bus/usb/devices/1-2')
    if present:
        os.makedirs(p, exist_ok=True)
        open(os.path.join(p, 'idVendor'), 'w').write('05ac\n'); open(os.path.join(p, 'product'), 'w').write('iPhone\n')
    else: shutil.rmtree(p, ignore_errors=True)

# WCP_STAT_SECS=1: the stat lines (stats.rs) every second, so that short test sessions get some
env = dict(os.environ, WCP_STATE_DIR=state, WCP_GUARD_ROOT=root, WCP_RADIO='127.0.0.1:5000', WCP_TRANSLATE_PORT='7000', WCP_PIN='3939', WCP_STAT_SECS='1')
TLOG = os.path.join(work, 'translate.log')
tlog = open(os.path.join(work, 'translator.out'), 'w')
tr = subprocess.Popen(prefix + [wcpd, '--translate', IFACE, TLOG], env=env, stdout=tlog, stderr=subprocess.STDOUT)
t0 = time.time()   # wait until the translator listens (an emulated ARM binary starts slowly)
while time.time() - t0 < 30 and 'listening on port' not in open(os.path.join(work, 'translator.out')).read(): time.sleep(0.1)
time.sleep(0.2)

failures, summary = [], []

def check(name, cond, what):
    (summary if cond else failures).append(f'{name}: {"ok" if cond else "FAILED"}: {what}')

log_at = {}
def scenario(name, fake_args=(), during=None, mock_timeout=40, mock_args=()):
    log_at[name] = os.path.getsize(TLOG) if os.path.exists(TLOG) else 0
    mres, fres = os.path.join(work, f'{name}-radio.json'), os.path.join(work, f'{name}-iphone.json')
    mock = subprocess.Popen([sys.executable, '-I', os.path.join(HERE, 'mock_radio_airplay.py'), mres, '--timeout', str(mock_timeout), *mock_args],
                            stdout=open(os.path.join(work, f'{name}-radio.out'), 'w'), stderr=subprocess.STDOUT)
    while not os.path.exists(mres + '.ready'): time.sleep(0.05)
    fake = subprocess.Popen(fake_cmd('127.0.0.1', '7000', fres, *fake_args),
                            stdout=open(os.path.join(work, f'{name}-iphone.out'), 'w'), stderr=subprocess.STDOUT,
                            env=dict(os.environ, FAKE_IPHONE_STATE=work))
    if during:
        time.sleep(during[0]); during[1]()
    fake.wait(timeout=90)
    mock.wait(timeout=mock_timeout + 10)
    return json.load(open(mres)), json.load(open(fres)), fake.returncode

def stat_lines(name, wait=4):
    """The stat lines (stats.rs) of this scenario's session, waiting for its `stat end` summary."""
    t = time.time()
    while True:
        with open(TLOG, errors='replace') as fh:
            fh.seek(log_at[name]); new = fh.read().splitlines()
        if any('stat end:' in l for l in new) or time.time() - t > wait:
            return [l for l in new if '] stat t=' in l], next((l for l in new if 'stat end:' in l), '')

def stat_checks(name, f):
    ticks, end = stat_lines(name)
    n = len(f['screen_sent_sha256'])
    got = re.search(r'frames in (\d+) out (\d+) dropped (\d+)', end)
    check(name, got and got.groups() == (str(n), str(n), '0'), f'stat end summary counts the {n} video frames sent, all out, none dropped: {end[end.find("stat end"):][:90]}')
    fields = ('fps_in=', 'fps_out=', 'rewrap_us=', 'write_us=', 'gap_ms=', 'cpu=', 'wcpd=', 'load=', 'tot=')
    check(name, ticks and all(all(k in l for k in fields) for l in ticks), f'{len(ticks)} stat line(s) with every field, e.g. {ticks[-1][ticks[-1].find("stat t="):] if ticks else "-"}')

def full_checks(name, m, f, rc):
    check(name, rc == 0 and not f['errors'], f'fake iPhone finished without errors {f["errors"]}')
    check(name, not m['errors'], f'mock radio saw nothing wrong {m["errors"]}')
    req = m['requests']
    check(name, not any('pair' in r or 'fp-setup' in r for r in req), 'no pairing / FairPlay request reached the radio')
    check(name, 'POST /auth-setup' in req and req.index('POST /auth-setup') < next(i for i, r in enumerate(req) if r.startswith('SETUP')), '/auth-setup relayed to the radio before SETUP')
    check(name, m['session_setup'] and m['session_setup']['sessionUUID_type'] == 'bytes', 'sessionUUID sent to the radio as 16 bytes of data')
    check(name, not any(s.get('type') == 102 for s in m['stream_setups']), 'stream 102 left out')
    check(name, f['screen_sent_sha256'] and m['screen']['video_sha256'] == f['screen_sent_sha256'],
          f'all {len(f["screen_sent_sha256"])} video frames decrypt on the radio side (AES-CTR, zero key) to what the iPhone sealed')
    avcc = hashlib.sha256((hashlib.sha256(b'avcC-0').digest() + hashlib.sha256(b'avcC-1').digest())[:40]).hexdigest()
    check(name, [a['sha256'] for a in m['screen']['avcc']] == [avcc] and m['screen']['avcc'][0]['w'] == 800.0, 'opcode 1 (avcC) passed through unchanged')
    check(name, m['screen']['opcodes'].get('5', 0) == len(f['screen_sent_sha256']) // 10, 'opcode 5 keep-alives passed through')
    for t in ('100', '101'):
        got = m['audio'].get(t, {})
        check(name, got.get('sha256') == f['audio_sent_sha256'].get(t) and set(got.get('pt', [])) == {int(t)}, f'audio {t}: every packet arrives as plain RTP, payload intact')
    check(name, len(m['mic_sent_sha256']) == 5 and f['mic_got_sha256'] == m['mic_sent_sha256'], 'microphone RTP reaches the iPhone encrypted with the Input key')
    check(name, m['timing']['matched'] >= 1 and f['timing_answered'] >= 1, f'radio timing requests answered by the iPhone through the relay ({m["timing"]["matched"]} of {m["timing"]["sent"]})')
    check(name, m['events']['answered'] == ['requestUI', 'changeModes'] and f['events_got'] == ['requestUI', 'changeModes'], 'event channel: requestUI and changeModes reach the iPhone, its 200s reach the radio')
    check(name, m['teardown'], 'TEARDOWN reached the radio')
    stat_checks(name, f)

def tail():
    tlog.flush()
    print(''.join(open(os.path.join(work, 'translator.out')).readlines()[-40:]))

try:
    m, f, rc = scenario('1-first-pairing', ['--check-mock-signature'])
    full_checks('1-first-pairing', m, f, rc)
    check('1-first-pairing', any('pair-setup' in s for s in f['steps']), 'pair-setup with PIN 3939 ran')
    m, f, rc = scenario('2-verify-only', ['--check-mock-signature'])
    full_checks('2-verify-only', m, f, rc)
    check('2-verify-only', not any('pair-setup' in s for s in f['steps']), 'pair-verify only')

    m, f, rc = scenario('3-dongle-unplug', ['--expect-drop', '--frames', '200'], during=(4, lambda: dongle(False)))
    check('3-dongle-unplug', f['dropped'] and not f['errors'], f'iPhone side closed after the dongle vanished {f["errors"]}')
    check('3-dongle-unplug', m['teardown'], 'translator sent TEARDOWN to the radio')
    dongle(True); cable(True)
    m, f, rc = scenario('4-cable-present', ['--expect-refusal'], mock_timeout=8)
    check('4-cable-present', f.get('refused') and not f['errors'], f'translator refused (status {f.get("refused")}) {f["errors"]}')
    check('4-cable-present', m['connections'] == 0, 'translator never connected to the radio while a cable iPhone was present')
    cable(False)
    m, f, rc = scenario('5-back-to-wifi')
    full_checks('5-back-to-wifi', m, f, rc)
    m, f, rc = scenario('6-hub', ['--expect-drop', '--frames', '200'], during=(4, lambda: cable(True)))
    check('6-hub', f['dropped'] and not f['errors'], 'iPhone side closed after a cable iPhone appeared')
    check('6-hub', m['teardown'], 'translator sent TEARDOWN to the radio')
    cable(False)

    second = {}
    def start_b():
        fres = os.path.join(work, '7-reconnect-B-iphone.json')
        second['p'] = subprocess.Popen(fake_cmd('127.0.0.1', '7000', fres),
                                       stdout=open(os.path.join(work, '7-reconnect-B-iphone.out'), 'w'), stderr=subprocess.STDOUT,
                                       env=dict(os.environ, FAKE_IPHONE_STATE=work))
        second['res'] = fres
    m, f, rc = scenario('7-reconnect', ['--expect-drop', '--frames', '200'], during=(3, start_b), mock_args=['--teardowns', '2'])
    second['p'].wait(timeout=60)
    fb = json.load(open(second['res']))
    check('7-reconnect', f['dropped'], 'the old connection was closed when the phone came back')
    check('7-reconnect', second['p'].returncode == 0 and not fb['errors'] and fb['screen_sent_sha256'], f'the new connection ran a full session {fb["errors"]}')
    check('7-reconnect', m['teardowns'] == 2 and not m['errors'], f'the radio saw both sessions end with TEARDOWN ({m["teardowns"]}) {m["errors"]}')
finally:
    tr.send_signal(signal.SIGTERM)
    try: tr.wait(timeout=5)
    except subprocess.TimeoutExpired: tr.kill()

print('\n'.join(summary))
if failures:
    print('\n'.join(failures)); tail(); sys.exit(1)
print(f'ALL {len(summary)} CHECKS PASSED (fake iPhone: {FAKE_BIN or "fake_wireless_iphone.py"})')
