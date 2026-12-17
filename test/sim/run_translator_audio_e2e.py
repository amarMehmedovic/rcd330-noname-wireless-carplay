#!/usr/bin/env python3
"""End-to-end test of the translator's audio presets (wcpd/src/translate/audio.rs, transcode.rs) on the build
machine, no radio, no emulator:

    fake-iphone (Rust, --audio-plan)  --Wi-Fi side-->  wcpd --translate lo  --radio side-->  mock_radio_airplay.py

One translator per preset (the preset is read at start), chosen like on the car: `wcp-audio.txt` in WCP_CARD_DIR.
  pcm-default   no wcp-audio.txt: /info audio is the radio's own, audio relayed as before, no codec fields
  pcm-file      wcp-audio.txt = pcm: the same
  unknown       wcp-audio.txt = an unknown name: falls back to pcm, says so in the log
  pcm-typed     /info split per audioType, still PCM only; audio relayed as before
  opus          102 AAC-LC media -> radio 100 PCM 48 kHz stereo (big-endian, paced); 100 Opus voice + microphone
                -> radio 100 PCM 16 kHz; 101 Opus alerts -> radio 101 PCM 48 kHz stereo; TEARDOWN 100+101 gives the
                radio's 100 back to media; TEARDOWN 102 ends it; the microphone tone comes back as Opus
  opus-rates2   W008's other offered rates: 102 AAC-LC 44.1 kHz -> radio 100 PCM 44.1 kHz stereo (0x800, paced at
                44.1 kHz), 100 Opus 24 kHz + microphone -> radio 100 PCM 24 kHz mono (0x40); the microphone at 24 kHz
                comes back as Opus; no resampling anywhere
  opus-garbage  the same with broken packets mixed in: counted, the session goes on
`opus` needs a wcpd built with `--features codecs` (scripts/build/build-all.sh codecs wcpd_audio); with any other wcpd
only the pcm scenarios run (and the opus ones are reported as skipped, not passed).

usage (inside the rcd330-build image, from the repo root; ffmpeg from the distribution decodes the microphone):
  FAKE_IPHONE_BIN=<fake-iphone> python3 test/sim/run_translator_audio_e2e.py <wcpd> <scratch dir> [runner prefix]
"""
import json, math, os, re, shutil, signal, struct, subprocess, sys, time, zlib

HERE = os.path.dirname(os.path.abspath(__file__))
wcpd, work = sys.argv[1], os.path.abspath(sys.argv[2])
prefix = sys.argv[3:]
FAKE = os.environ.get('FAKE_IPHONE_BIN')
if not FAKE: sys.exit('FAKE_IPHONE_BIN must name the Rust fake iPhone (test/sim/fake-iphone-rs)')
AUDIO = os.path.join(HERE, 'audio')
IFACE = 'lo'
shutil.rmtree(work, ignore_errors=True)
root = os.path.join(work, 'guard-root')
for d in (f'sys/class/net/{IFACE}', 'sys/bus/usb/devices/1-1', 'proc/net'):
    os.makedirs(os.path.join(root, d), exist_ok=True)
open(os.path.join(root, 'sys/bus/usb/devices/1-1/idVendor'), 'w').write('0bda\n')
for t in ('tcp', 'tcp6'):
    os.symlink(f'/proc/net/{t}', os.path.join(root, 'proc/net', t))
MOCK_INFO_AUDIO = {'audioFormats': [{'type': 100, 'audioInputFormats': 0x54, 'audioOutputFormats': 0x8854}, {'type': 101, 'audioOutputFormats': 0x8800}],
                   'audioLatencies': [{'inputLatencyMicros': 0, 'outputLatencyMicros': 0}]}

failures, summary, skipped = [], [], []
RUNNING = []
def check(name, cond, what):
    (summary if cond else failures).append(f'{name}: {"ok" if cond else "FAILED"}: {what}')

# ---------- signal helpers (no numpy in the build image) ----------
def s16(b, big=True):
    n = len(b) // 2
    return list(struct.unpack(('>' if big else '<') + f'{n}h', b[:n * 2]))

def power(x, f, rate):
    """Goertzel: relative power of frequency f in x."""
    if not x: return 0.0
    k = 2 * math.cos(2 * math.pi * f / rate); a = b = 0.0
    for v in x: a, b = v + k * a - b, a
    return (a * a + b * b - k * a * b) / len(x) ** 2

def tone_ok(x, rate, want, others):
    """`want` (list of Hz) each stronger than every frequency in `others` by 10x."""
    if len(x) < rate // 10: return False, 'too short'
    pw = {f: power(x, f, rate) for f in want + others}
    floor = max(pw[f] for f in others) if others else 0
    ok = all(pw[f] > 10 * floor and pw[f] > 1e3 for f in want)
    return ok, ', '.join(f'{f} Hz {pw[f]:.3g}' for f in want + others)

def rms(x): return math.sqrt(sum(v * v for v in x) / max(1, len(x)))

def ogg_opus(packets, rate, path):
    """Packets -> an Ogg Opus file (one packet a page), so ffmpeg can decode the microphone."""
    def crc(data):
        c = 0
        for byte in data:
            c ^= byte << 24
            for _ in range(8): c = ((c << 1) ^ 0x04C11DB7) & 0xffffffff if c & 0x80000000 else (c << 1) & 0xffffffff
        return c
    def page(data, gran, seq, flags):
        segs = [255] * (len(data) // 255) + [len(data) % 255]
        h = b'OggS' + struct.pack('<BBqIII', 0, flags, gran, 0x5743, seq, 0) + bytes([len(segs)]) + bytes(segs)
        p = h + data
        return p[:22] + struct.pack('<I', crc(p)) + p[26:]
    out = page(b'OpusHead' + struct.pack('<BBHIhB', 1, 1, 312, rate, 0, 0), 0, 0, 2)
    out += page(b'OpusTags' + struct.pack('<I', 4) + b'test' + struct.pack('<I', 0), 0, 1, 0)
    g = 0
    for i, p in enumerate(packets):
        g += 960
        out += page(p, g, i + 2, 4 if i == len(packets) - 1 else 0)
    open(path, 'wb').write(out)

def toc_ms(p):
    """Duration of an Opus packet from its TOC byte (RFC 6716 §3.1); None if it is not a single-frame packet."""
    if not p or p[0] & 3 != 0: return None
    c = p[0] >> 3
    if c < 12: return [10, 20, 40, 60][c % 4]
    if c < 16: return [10, 20][c % 2]
    return [2.5, 5, 10, 20][c % 4]

def read_au(path):
    b = open(path, 'rb').read(); v = []; i = 0
    while i + 2 <= len(b):
        n = struct.unpack('>H', b[i:i + 2])[0]; v.append(b[i + 2:i + 2 + n]); i += 2 + n
    return v

# ---------- one translator per preset ----------
class Translator:
    def __init__(s, name, audio_file):
        s.dir = os.path.join(work, name); os.makedirs(s.dir)
        card = os.path.join(s.dir, 'card'); os.makedirs(card)
        if audio_file is not None: open(os.path.join(card, 'wcp-audio.txt'), 'w').write(audio_file)
        state = os.path.join(s.dir, 'state'); os.makedirs(state)
        env = dict(os.environ, WCP_STATE_DIR=state, WCP_GUARD_ROOT=root, WCP_RADIO='127.0.0.1:5000', WCP_TRANSLATE_PORT='7000',
                   WCP_PIN='3939', WCP_STAT_SECS='1', WCP_CARD_DIR=card)
        s.log = os.path.join(s.dir, 'translate.log'); s.out = os.path.join(s.dir, 'translator.out')
        s.p = subprocess.Popen(prefix + [wcpd, '--translate', IFACE, s.log], env=env, stdout=open(s.out, 'w'), stderr=subprocess.STDOUT)
        RUNNING.append(s)
        t0 = time.time()
        while time.time() - t0 < 30 and 'listening on port' not in open(s.out).read(): time.sleep(0.1)
        time.sleep(0.2)
    def text(s):
        return open(s.log, errors='replace').read() if os.path.exists(s.log) else ''
    def stop(s):
        alive = s.p.poll() is None
        s.p.send_signal(signal.SIGTERM)
        try: s.p.wait(timeout=5)
        except subprocess.TimeoutExpired: s.p.kill()
        return alive

def session(tr, name, fake_args=(), mock_args=(), mock_timeout=40):
    mres, fres = os.path.join(tr.dir, f'{name}-radio.json'), os.path.join(tr.dir, f'{name}-iphone.json')
    mock = subprocess.Popen([sys.executable, '-I', os.path.join(HERE, 'mock_radio_airplay.py'), mres, '--timeout', str(mock_timeout), *mock_args],
                            stdout=open(os.path.join(tr.dir, f'{name}-radio.out'), 'w'), stderr=subprocess.STDOUT)
    while not os.path.exists(mres + '.ready'): time.sleep(0.05)
    fake = subprocess.Popen(prefix + [FAKE, '127.0.0.1', '7000', fres, *fake_args], stdout=open(os.path.join(tr.dir, f'{name}-iphone.out'), 'w'),
                            stderr=subprocess.STDOUT, env=dict(os.environ, FAKE_IPHONE_STATE=tr.dir))
    fake.wait(timeout=120); mock.wait(timeout=mock_timeout + 10)
    t = time.time()
    while 'stat end:' not in tr.text() and time.time() - t < 5: time.sleep(0.2)
    return json.load(open(mres)), json.load(open(fres)), fake.returncode, mres, fres

def relay_checks(name, m, f, rc, tr):
    check(name, rc == 0 and not f['errors'], f'fake iPhone finished without errors {f["errors"]}')
    check(name, not m['errors'], f'mock radio saw nothing wrong {m["errors"]}')
    for t in ('100', '101'):
        got = m['audio'].get(t, {})
        check(name, got.get('sha256') and got.get('sha256') == f['audio_sent_sha256'].get(t), f'audio {t}: relayed as before, every payload intact ({len(got.get("sha256", []))} packets)')
    check(name, len(m['mic_sent_sha256']) == 5 and f['mic_got_sha256'] == m['mic_sent_sha256'], 'microphone relayed as before')
    check(name, not any(s.get('type') == 102 for s in m['stream_setups']), 'stream 102 left out')
    log = tr.text()
    check(name, ' dec=' not in log and 'audio decoder' not in log, 'no codec fields in the stat lines (no decoder ran)')
    check(name, 'stat end:' in log, 'stat end summary written')

def pcm_info_check(name, f):
    ia = json.loads(json.dumps(f.get('info_audio')))
    check(name, ia == MOCK_INFO_AUDIO, f'/info audioFormats and audioLatencies are the radio\'s own, unchanged: {json.dumps(ia)[:160]}')

try:
    # ----- pcm: default and from the card -----
    for name, file in (('pcm-default', None), ('pcm-file', 'pcm\r\n'), ('unknown', 'flac-hd\n')):
        tr = Translator(name, file)
        m, f, rc, _, _ = session(tr, 'session', ['--check-mock-signature'])
        relay_checks(name, m, f, rc, tr); pcm_info_check(name, f)
        if name == 'unknown':
            check(name, 'unknown audio preset' in open(tr.out).read() + tr.text(), 'the unknown name is reported, pcm used')
        if name == 'pcm-default':
            check(name, 'audio preset' not in tr.text(), 'nothing about audio presets logged (as before)')
        check(name, tr.stop(), 'translator still running at the end')

    # ----- pcm-typed -----
    tr = Translator('pcm-typed', 'pcm-typed\n')
    m, f, rc, _, _ = session(tr, 'session', ['--check-mock-signature'])
    relay_checks('pcm-typed', m, f, rc, tr)
    fm = f['info_audio']['audioFormats']
    check('pcm-typed', len(fm) == 8 and all('audioType' in e for e in fm), f'/info lists 8 typed entries: {[(e["type"], e["audioType"]) for e in fm]}')
    check('pcm-typed', all(e['audioOutputFormats'] & 0x3FFFC == e['audioOutputFormats'] for e in fm), 'all of them PCM only')
    check('pcm-typed', f['info_audio']['audioLatencies'] == MOCK_INFO_AUDIO['audioLatencies'], 'latencies unchanged')
    check('pcm-typed', tr.stop(), 'translator still running at the end')

    # ----- opus -----
    tr = Translator('opus', 'opus\n')
    started = open(tr.out).read()
    if 'needs the decoders' in started + tr.text():
        skipped.append('opus scenarios: this wcpd was built without the decoders (--features codecs)')
        tr.stop()
    else:
        m, f, rc, mres, fres = session(tr, 'session', ['--streams', 'screen', '--audio-plan', AUDIO, '--frames', '10'],
                                       ['--pcm-only', '--record-audio', '--mic-tone', '500'])
        N = 'opus'
        check(N, rc == 0 and not f['errors'], f'fake iPhone finished without errors {f["errors"]}')
        check(N, not m['errors'], f'mock radio saw nothing wrong (every audio SETUP is PCM) {m["errors"]}')
        fm = {(e['type'], e.get('audioType')): e for e in f['info_audio']['audioFormats']}
        check(N, fm.get((102, 'media'), {}).get('audioOutputFormats') == 0xC00000 and fm.get((100, 'telephony'), {}).get('audioInputFormats') == 0x30000000
              and fm.get((100, 'telephony'), {}).get('audioOutputFormats') == 0x30000000 and fm.get((100, 'speechRecognition'), {}).get('audioOutputFormats') == 0x30000000
              and fm.get((101, 'default'), {}).get('audioOutputFormats') == 0x40000000 and fm.get((100, 'alert'), {}).get('audioOutputFormats') == 0x40000000,
              '/info offers AAC-LC 44.1k + 48k on 102, Opus 16k + 24k in/out on 100 voice, Opus 48k on alerts (W008)')
        check(N, any(l.get('type') == 102 for l in f['info_audio']['audioLatencies']), '/info latencies cover 102')
        plan = f.get('audio_plan') or {}
        s0 = plan.get('setups', [{}])[0].get('streams', [{}])[0] if plan.get('setups') else {}
        check(N, s0.get('type') == 102 and isinstance(s0.get('dataPort'), int) and isinstance(s0.get('controlPort'), int) and s0.get('streamConnectionID') == 4234567890123,
              f'102 SETUP answered with dataPort, controlPort and streamConnectionID: {s0}')
        check(N, plan.get('teardown_status') == [200, 200], f'partial TEARDOWNs answered 200 {plan.get("teardown_status")}')
        runs = m['audio_runs']
        desc = [(r['type'], r['audioFormat'], r['audioType'], r['input']) for r in runs]
        want = [(100, 0x8000, 'media', False), (100, 0x10, 'speechRecognition', True), (101, 0x8000, 'default', False), (100, 0x8000, 'media', False)]
        check(N, desc == want, f'radio stream SETUPs in order: media 100 PCM 48k stereo, voice 100 PCM 16k + mic, alert 101 PCM 48k, media 100 again: {desc}')
        check(N, m['stream_teardowns'] == [[100], [100, 101], [100]], f'radio stream TEARDOWNs: 100 (for voice), 100+101, 100 (media end): {m["stream_teardowns"]}')
        check(N, not any(s.get('type') == 102 for s in m['stream_setups']), 'no 102 reached the radio')
        check(N, all(r['max_payload'] <= 1460 for r in runs), f'every packet to the radio fits its 1472-byte read (payload <= 1460): {[r["max_payload"] for r in runs]}')
        check(N, all(r.get('min_payload') == r['max_payload'] for r in runs), f'one packet size per stream (as a wired iPhone sends): {[(r.get("min_payload"), r["max_payload"]) for r in runs]}')
        check(N, all(r['seq_breaks'] == 0 and r['ts_breaks'] == 0 for r in runs), f'continuous RTP sequence and timestamps per stream: {[(r["seq_breaks"], r["ts_breaks"]) for r in runs]}')
        raw = lambda r: open(f'{mres}.audio-{r["n"]}-{r["type"]}.raw', 'rb').read()
        if len(runs) == 4:
            # media: stereo 48k BE, left 440 Hz, right 1 kHz
            b = raw(runs[0]); x = s16(b); L, R = x[0::2], x[1::2]
            okl, dl = tone_ok(L[4800:], 48000, [440], [1000, 2000]); okr, dr = tone_ok(R[4800:], 48000, [1000], [440, 2000])
            check(N, okl and okr, f'media PCM read big-endian: left 440 Hz ({dl}), right 1 kHz ({dr})')
            xl = s16(b, big=False); okw, dw = tone_ok(xl[0::2][4800:], 48000, [440], [1000, 2000])
            check(N, not okw, f'read little-endian it is noise (the byte order matters): {dw}')
            r0 = runs[0]; secs = r0['last'] - r0['first']; frames = r0['bytes'] / 4
            check(N, 0.93 < frames / 48000 / max(secs, 0.01) < 1.07 and secs > 2, f'media paced in real time: {frames / 48000:.2f} s of audio over {secs:.2f} s, longest gap {r0["max_gap_ms"]} ms')
            okm, dm = tone_ok(s16(raw(runs[3]))[0::2][4800:], 48000, [440], [1000, 2000])
            check(N, okm and runs[3]['bytes'] > 48000 * 4, f'media came back on the radio\'s 100 after voice: {runs[3]["bytes"] / 192000:.2f} s ({dm})')
            # voice: 16k mono, 300 Hz + 1.2 kHz
            v = s16(raw(runs[1]))
            okv, dv = tone_ok(v[1600:], 16000, [300, 1200], [700, 2500])
            check(N, okv and runs[1]['max_payload'] == 640, f'voice PCM 16 kHz mono in 640-byte packets: {dv}')
            # alert: 48k stereo, L == R, 880 Hz
            a = s16(raw(runs[2])); al, ar = a[0::2], a[1::2]
            oka, da = tone_ok(al[2400:], 48000, [880], [440, 2000])
            check(N, oka and al == ar, f'alert PCM 48 kHz, mono duplicated to both channels: {da}')
        # microphone: the mock's 500 Hz tone, sent big-endian, comes back to the iPhone as Opus
        mic = read_au(fres + '.mic.au') if os.path.exists(fres + '.mic.au') else []
        ok_mic, dmic = False, 'no packets'
        if mic:
            ogg_opus(mic, 16000, os.path.join(tr.dir, 'mic.opus'))
            subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', os.path.join(tr.dir, 'mic.opus'), '-f', 's16le', '-ac', '1', '-ar', '16000', os.path.join(tr.dir, 'mic.raw')], check=False)
            if os.path.exists(os.path.join(tr.dir, 'mic.raw')):
                y = s16(open(os.path.join(tr.dir, 'mic.raw'), 'rb').read(), big=False)
                ok_mic, dmic = tone_ok(y[1600:], 16000, [500], [250, 1000, 3000])
        check(N, len(mic) >= 80 and f['mic_bad'] == 0, f'{len(mic)} Opus microphone packets reached the iPhone, sealed with the Input key ({runs[1]["mic_sent"] if len(runs) > 1 else 0} PCM packets sent by the radio)')
        check(N, ok_mic, f'they decode (ffmpeg) to the 500 Hz tone: {dmic}')
        check(N, mic and all(toc_ms(p) == 20.0 for p in mic), f'every microphone packet is one whole 20 ms Opus frame (shorter ones the iPhone rejects: mofman\'s Desay docs): {sorted(set(toc_ms(p) for p in mic))}')
        log = tr.text()
        ticks = [l for l in log.splitlines() if '] stat t=' in l and ' dec=' in l]
        check(N, ticks and all(re.search(r' dec=\d+/\d+ dec_us=\S+ enc=\d+/\d+ enc_us=\S+ plc=\d+ under=\d+ rtcp=\d+ tot=', l) for l in ticks),
              f'{len(ticks)} stat lines with the codec fields, e.g. {ticks[-1][ticks[-1].find("dec="):] if ticks else "-"}')
        end = next((l for l in log.splitlines() if 'stat end:' in l), '')
        mm = re.search(r'audio decoder (\d+) packets, (\d+) failed, avg (\S+) us max (\d+) us; encoder (\d+) packets, (\d+) failed.*RTCP (\d+)', end)
        check(N, mm and int(mm.group(1)) > 200 and mm.group(2) == '0' and int(mm.group(5)) >= 80 and mm.group(7) == '2', f'summary: {end[end.find("audio decoder"):] if mm else end[-200:]}')
        check(N, 'audio: FLUSH: queued media dropped' in log and 'FLUSH: 200' in f['steps'], 'the iPhone\'s FLUSH drops the queued media and is answered 200 here (the radio answers 501)')
        check(N, re.search(r'audio preset: opus \(from file .*wcp-audio.txt\): 102 AAC-LC', log) is not None, 'preset, formats and library versions logged once at session start')
        check(N, tr.stop(), 'translator still running at the end')

        # ----- opus, the other rates (W008): AAC-LC 44.1 kHz media, Opus 24 kHz voice + microphone -----
        tr = Translator('opus-rates2', 'opus\n')
        m, f, rc, mres, fres = session(tr, 'session', ['--streams', 'screen', '--audio-plan', AUDIO, '--audio-rates2', '--frames', '10'],
                                       ['--pcm-only', '--record-audio', '--mic-tone', '500'])
        N = 'opus-rates2'
        check(N, rc == 0 and not f['errors'] and not m['errors'], f'the session ran to its end, every radio SETUP PCM {f["errors"]} {m["errors"]}')
        runs = m['audio_runs']
        desc = [(r['type'], r['audioFormat'], r['audioType'], r['input']) for r in runs]
        want = [(100, 0x800, 'media', False), (100, 0x40, 'speechRecognition', True), (101, 0x8000, 'default', False), (100, 0x800, 'media', False)]
        check(N, desc == want, f'radio stream SETUPs: media 100 PCM 44.1k stereo, voice 100 PCM 24k mono + mic, alert 101 PCM 48k, media 100 again at 44.1k: {desc}')
        check(N, all(r['max_payload'] <= 1460 and r.get('min_payload') == r['max_payload'] and r['seq_breaks'] == 0 and r['ts_breaks'] == 0 for r in runs),
              f'packets fit, one size per stream, continuous RTP: {[(r.get("min_payload"), r["max_payload"], r["seq_breaks"], r["ts_breaks"]) for r in runs]}')
        if len(runs) == 4:
            b = raw(runs[0]); x = s16(b); L, R = x[0::2], x[1::2]
            okl, dl = tone_ok(L[4410:], 44100, [440], [1000, 2000]); okr, dr = tone_ok(R[4410:], 44100, [1000], [440, 2000])
            check(N, okl and okr, f'media PCM at 44.1 kHz (read at 44.1 kHz the tones are exact, so no resampling and no rate mix-up): left 440 Hz ({dl}), right 1 kHz ({dr})')
            r0 = runs[0]; secs = r0['last'] - r0['first']; frames = r0['bytes'] / 4
            check(N, 0.93 < frames / 44100 / max(secs, 0.01) < 1.07 and secs > 2, f'media paced at 44.1 kHz: {frames / 44100:.2f} s of audio over {secs:.2f} s')
            v = s16(raw(runs[1]))
            okv, dv = tone_ok(v[2400:], 24000, [300, 1200], [700, 2500])
            check(N, okv and runs[1]['max_payload'] == 960, f'voice PCM 24 kHz mono in 960-byte (480-sample) packets: {dv}')
            okm, dm = tone_ok(s16(raw(runs[3]))[0::2][4410:], 44100, [440], [1000, 2000])
            check(N, okm, f'media back on the radio\'s 100 after voice, again at 44.1 kHz: {dm}')
        mic = read_au(fres + '.mic.au') if os.path.exists(fres + '.mic.au') else []
        ok_mic, dmic = False, 'no packets'
        if mic:
            ogg_opus(mic, 24000, os.path.join(tr.dir, 'mic.opus'))
            subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', os.path.join(tr.dir, 'mic.opus'), '-f', 's16le', '-ac', '1', '-ar', '24000', os.path.join(tr.dir, 'mic.raw')], check=False)
            if os.path.exists(os.path.join(tr.dir, 'mic.raw')):
                y = s16(open(os.path.join(tr.dir, 'mic.raw'), 'rb').read(), big=False)
                ok_mic, dmic = tone_ok(y[2400:], 24000, [500], [250, 1000, 3000])
        check(N, len(mic) >= 80 and f['mic_bad'] == 0 and all(toc_ms(p) == 20.0 for p in mic), f'{len(mic)} microphone packets (from the radio\'s 24 kHz PCM), each one whole 20 ms Opus frame')
        check(N, ok_mic, f'they decode (ffmpeg) to the 500 Hz tone: {dmic}')
        log = tr.text()
        check(N, 'AAC-LC 44100 Hz 2 ch' in log and 'Opus 24000 Hz mono + microphone -> the radio\'s 100 as PCM 0x40' in log, 'the log names the rates and the radio formats')
        check(N, tr.stop(), 'translator still running at the end')

        # ----- opus with garbage -----
        tr = Translator('opus-garbage', 'opus\n')
        m, f, rc, mres, fres = session(tr, 'session', ['--streams', 'screen', '--audio-plan', AUDIO, '--frames', '10', '--garbage'],
                                       ['--pcm-only', '--record-audio', '--mic-tone', '500'])
        N = 'opus-garbage'
        check(N, rc == 0 and not f['errors'] and not m['errors'], f'the session ran to its end {f["errors"]} {m["errors"]}')
        runs = m['audio_runs']
        check(N, len(runs) == 4 and all(r['packets'] > 0 for r in runs), f'all four radio streams got PCM: {[r["packets"] for r in runs]}')
        log = tr.text(); end = next((l for l in log.splitlines() if 'stat end:' in l), '')
        mm = re.search(r'audio in (\d+) out (\d+) bad (\d+).*audio decoder (\d+) packets, (\d+) failed.*concealed (\d+)', end)
        check(N, mm and int(mm.group(3)) > 0, f'broken tags counted as bad audio: {mm.group(3) if mm else end[-200:]}')
        check(N, mm and int(mm.group(4)) > 200, f'decoding went on: {mm.group(4) if mm else "-"} packets decoded, {mm.group(5) if mm else "-"} failed, {mm.group(6) if mm else "-"} concealed')
        check(N, tr.stop(), 'translator still running at the end (no crash)')
finally:
    for t in RUNNING:
        if t.p.poll() is None: t.p.kill()

print('\n'.join(summary))
for s in skipped: print('SKIPPED:', s)
if failures:
    print('\n'.join(failures)); sys.exit(1)
print(f'ALL {len(summary)} CHECKS PASSED{" (" + str(len(skipped)) + " skipped)" if skipped else ""}')
