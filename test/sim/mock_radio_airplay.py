#!/usr/bin/env python3
"""A stand-in for the radio's own AirPlay server (carplayd, 210.81, TCP 5000), for testing the translator
on the build machine. Written from what the radio's real carplayd did in our emulator
(docs/design/phase3-airplay-server.md §10-§11), independently of the Rust code, with Python's `cryptography`.

What it checks, as the real radio would see it:
  - plain RTSP only (no pairing, no FairPlay); `/auth-setup` body is 33 bytes (01 + X25519 key);
  - session SETUP carries no et/ekey/eiv (so the master key is 16 zero bytes) and a timingPort;
  - the screen stream: opcode-0 bodies decrypt with ONE continuous AES-128-CTR keystream keyed
    SHA-512("AirPlayStreamKey"/"AirPlayStreamIV" + decimal streamConnectionID | 16 zero bytes)[:16]
    (checked at start against the value the real radio derived in the emulator);
  - audio 100/101 arrives as plain RTP;
  - the radio is the timing client: it sends 80 d2 requests to the client's timingPort and counts
    matching 80 d3 replies;
  - after RECORD it sends requestUI and changeModes on the event connection and expects 200s.
Not like the radio: no HMI/resource logic, and streams SETUP after RECORD is accepted (the real radio
was only seen with streams set up before RECORD).

usage: mock_radio_airplay.py <result.json> [--port 5000] [--timeout 60] [--teardowns N (stop after N, default 1)]
         [--listen-after FILE (bind port 5000 only once FILE exists, as carplayd's server starts only after
          carplay_App's CarPlayStart; test/sim/mock_wcp_vmf.py creates it on 129:20)]
         [--pcm-only (an audio stream SETUP whose audioFormat is not one PCM bit is an error, as the radio's
          210.81 has no decoder: research §1)]
         [--record-audio (keep every audio stream's payload bytes in <result.json>.audio-<n>-<type>.raw, n = the
          order of the stream SETUPs, and arrival times in the result's `audio_runs`)]
         [--mic-tone HZ (stream 100 with input: answer the first packet with 2 s of a mono sine at the stream's rate
          (16 kHz, or 24 kHz for format 0x40), big-endian 16-bit PCM in 20 ms packets (320 or 480 samples), as the radio's microphone path sends it: research §9.4)]
A TEARDOWN with a `streams` list ends only those streams (their sockets close); only a TEARDOWN without one
counts towards --teardowns.
"""
import hashlib, json, os, plistlib, socket, struct, sys, threading, time
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives import serialization

RAW = (serialization.Encoding.Raw, serialization.PublicFormat.Raw)
R = {'requests': [], 'errors': [], 'auth_setup': None, 'session_setup': None, 'timing': {'sent': 0, 'matched': 0},
     'events': {'sent': [], 'answered': []}, 'screen': {'video_sha256': [], 'opcodes': {}, 'avcc': [], 'bad_size': 0},
     'audio': {}, 'mic_sent_sha256': [], 'stream_setups': [], 'teardown': False, 'teardowns': 0, 'connections': 0,
     'listen_at': None, 'first_connection_at': None, 'audio_runs': [], 'stream_teardowns': []}
LOCK = threading.Lock()
STOP_AFTER = int(sys.argv[sys.argv.index('--teardowns') + 1]) if '--teardowns' in sys.argv else 1
stop = threading.Event()
PCM_ONLY = '--pcm-only' in sys.argv
RECORD = '--record-audio' in sys.argv
MIC_TONE = float(sys.argv[sys.argv.index('--mic-tone') + 1]) if '--mic-tone' in sys.argv else None
OUT = sys.argv[1] if len(sys.argv) > 1 else 'mock.json'

def err(m):
    with LOCK: R['errors'].append(m)
    print('mock radio: ERROR', m, flush=True)

def note(m): print('mock radio:', m, flush=True)

def screen_key(scid, master=b'\0' * 16):
    d = lambda label: hashlib.sha512(f'{label}{scid}'.encode() + master).digest()[:16]
    return d('AirPlayStreamKey'), d('AirPlayStreamIV')

# The radio's own derivation in the emulator (phase3 §10): id 20015998341291, zero master key.
assert screen_key(20015998341291) == (bytes.fromhex('f3c38455eaa6daef6a4dbb57ae639bcd'), bytes.fromhex('8a6f14aaba037e28f23e89434edca3fd'))

def ntp_now():
    t = time.time() + 2208988800
    return (int(t) << 32) | int((t % 1) * (1 << 32))

def read_msg(sock, buf):
    while b'\r\n\r\n' not in buf[0]:
        c = sock.recv(65536)
        if not c: return None
        buf[0] += c
    head, rest = buf[0].split(b'\r\n\r\n', 1)
    lines = head.decode('latin1').split('\r\n')
    hdr = {k.strip().lower(): v.strip() for k, v in (l.split(':', 1) for l in lines[1:] if ':' in l)}
    n = int(hdr.get('content-length', 0))
    while len(rest) < n:
        c = sock.recv(65536)
        if not c: return None
        rest += c
    buf[0] = rest[n:]
    return lines[0], hdr, rest[:n]

def response(cseq, status=200, reason='OK', body=b'', ctype=None, extra=''):
    h = f'RTSP/1.0 {status} {reason}\r\nServer: AirTunes/210.81\r\nCSeq: {cseq}\r\nContent-Length: {len(body)}\r\n'
    if body and ctype: h += f'Content-Type: {ctype}\r\n'
    return (h + extra + '\r\n').encode() + body

def plist(o): return plistlib.dumps(o, fmt=plistlib.FMT_BINARY)

INFO = {  # the radio's /info in the emulator (phase3 §10), identity values made up
    'audioFormats': [{'type': 100, 'audioInputFormats': 0x54, 'audioOutputFormats': 0x8854}, {'type': 101, 'audioOutputFormats': 0x8800}],
    'audioLatencies': [{'inputLatencyMicros': 0, 'outputLatencyMicros': 0}],
    'deviceID': '00:11:22:33:44:55', 'features': 0x144440B80, 'keepAliveSendStatsAsBody': True,
    'model': 'MOCK', 'name': 'mock radio', 'sourceVersion': '210.81', 'statusFlags': 4,
}

class Radio:
    def __init__(s, port):
        s.ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.ls.bind(('127.0.0.1', port)); s.ls.listen(4); s.ls.settimeout(0.5)
        s.recorded = threading.Event(); s.ev_sock = None; s.ev_lock = threading.Lock()
        s.mic = []  # (addr) where the client wants microphone RTP

    def serve(s):
        while not stop.is_set():
            try: c, a = s.ls.accept()
            except socket.timeout: continue
            with LOCK:
                R['connections'] += 1
                R['first_connection_at'] = R['first_connection_at'] or time.time()
            note(f'control connection from {a}')
            threading.Thread(target=s.control, args=(c, a), daemon=True).start()

    def control(s, c, peer):
        buf = [b'']
        c.settimeout(1.0)
        while not stop.is_set():
            try: m = read_msg(c, buf)
            except socket.timeout: continue
            except OSError: break
            if m is None: break
            line, hdr, body = m
            method, uri = line.split(' ')[0], line.split(' ')[1]
            path = uri.split('?')[0]
            cseq = hdr.get('cseq', '0')
            with LOCK: R['requests'].append(f'{method} {path}')
            note(f'<- {method} {uri} ({len(body)} bytes)')
            out = s.handle(method, path, hdr, body, peer, cseq)
            c.sendall(out)
            if method == 'TEARDOWN':
                try: types = [x.get('type') for x in plistlib.loads(body).get('streams')] if body else None
                except Exception: types = None
                if types is not None:
                    with LOCK: R['stream_teardowns'].append(types)
                    for t in types:
                        ev = getattr(s, "stream_stop", {}).pop(t, None)
                        if ev: ev.set()
                    continue
                with LOCK: R['teardown'] = True; R['teardowns'] += 1; n = R['teardowns']
                if n >= STOP_AFTER: threading.Timer(1.0, stop.set).start()
        note('control connection closed')

    def handle(s, method, path, hdr, body, peer, cseq):
        if path == '/info': return response(cseq, body=plist(INFO), ctype='application/x-apple-binary-plist')
        if path in ('/pair-setup', '/pair-verify', '/fp-setup'):
            err(f'{path} reached the radio (210.81 has no such handler)'); return response(cseq, 404, 'Not Found')
        if path == '/auth-setup': return s.auth_setup(cseq, body)
        if method == 'SETUP':
            try: req = plistlib.loads(body)
            except Exception: err('SETUP body is not a plist'); return response(cseq, 400, 'Bad Request')
            return s.setup_streams(cseq, req, peer) if 'streams' in req else s.setup_session(cseq, req, peer)
        if method == 'RECORD':
            s.recorded.set(); threading.Thread(target=s.send_events, daemon=True).start()
            return response(cseq, extra='Audio-Latency: 0\r\n')
        if path == '/feedback':
            return response(cseq, body=plist({'streams': [{'type': 110, 'sr': 60.0}]}), ctype='application/x-apple-binary-plist')
        if path == '/command':
            try: t = plistlib.loads(body).get('type')
            except Exception: t = None
            with LOCK: R['requests'][-1] += f' {t}'
            return response(cseq)
        # the radio's 210.81 answers FLUSH with 501 (native emulator, 14 Dec 2026)
        if method == 'FLUSH': return response(cseq, 501, 'Not Implemented')
        if method in ('TEARDOWN', 'GET_PARAMETER', 'OPTIONS'): return response(cseq)
        return response(cseq, 404, 'Not Found')

    def auth_setup(s, cseq, body):
        if len(body) != 33 or body[0] != 1:
            err(f'auth-setup body {len(body)} bytes'); return response(cseq, 400, 'Bad Request')
        k = X25519PrivateKey.generate(); pub = k.public_key().public_bytes(*RAW)
        shared = k.exchange(X25519PublicKey.from_public_bytes(body[1:]))
        digest = hashlib.sha1(pub + body[1:]).digest()
        sig = digest + b'\xAB' * (128 - 20)   # stand-in "chip signature": the digest it would sign, padded
        cert = b'\xCE' * 608                     # stand-in certificate (the emulator's mfishim gave 608 bytes)
        key = hashlib.sha1(b'AES-KEY' + shared).digest()[:16]; iv = hashlib.sha1(b'AES-IV' + shared).digest()[:16]
        enc = Cipher(algorithms.AES(key), modes.CTR(iv)).encryptor().update(sig)
        with LOCK: R['auth_setup'] = 'ok'
        return response(cseq, body=pub + struct.pack('>I', len(cert)) + cert + struct.pack('>I', len(sig)) + enc, ctype='application/octet-stream')

    def setup_session(s, cseq, req, peer):
        bad = [k for k in ('et', 'ekey', 'eiv') if k in req]
        if bad: err(f'session SETUP carries {bad}: the radio would derive a different screen key')
        tp = req.get('timingPort')
        if not isinstance(tp, int): err('session SETUP without timingPort')
        uuid = req.get('sessionUUID')
        s.ev_sock = None
        with LOCK: R['session_setup'] = {'keys': sorted(req.keys()), 'sessionUUID_type': type(uuid).__name__, 'timingPort': tp}
        el = socket.socket(); el.bind(('127.0.0.1', 0)); el.listen(1); el.settimeout(10)
        tu = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); tu.bind(('127.0.0.1', 0))
        threading.Thread(target=s.event_accept, args=(el,), daemon=True).start()
        if isinstance(tp, int): threading.Thread(target=s.timing, args=(tu, (peer[0], tp)), daemon=True).start()
        return response(cseq, body=plist({'eventPort': el.getsockname()[1], 'timingPort': tu.getsockname()[1]}), ctype='application/x-apple-binary-plist')

    def setup_streams(s, cseq, req, peer):
        out = []
        if not hasattr(s, 'stream_stop'): s.stream_stop = {}
        for st in req['streams']:
            t = st.get('type'); scid = st.get('streamConnectionID', 0)
            with LOCK: R['stream_setups'].append({k: (v if isinstance(v, (int, str, bool)) else '?') for k, v in st.items()})
            if t == 110:
                l = socket.socket(); l.bind(('127.0.0.1', 0)); l.listen(1); l.settimeout(20)
                threading.Thread(target=s.screen, args=(l, scid), daemon=True).start()
                out.append({'type': 110, 'dataPort': l.getsockname()[1]})
            elif t in (100, 101):
                f = st.get('audioFormat')
                if PCM_ONLY and not (isinstance(f, int) and f & 0x3FFFC == f and bin(f).count('1') == 1):
                    err(f'stream {t} SETUP with audioFormat {f!r}: not one PCM format (the radio has no decoder)')
                u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(('127.0.0.1', 0))
                mic = (peer[0], st['dataPort']) if st.get('input') and isinstance(st.get('dataPort'), int) else None
                ev = threading.Event(); old = s.stream_stop.pop(t, None)
                if old: old.set()
                s.stream_stop[t] = ev
                with LOCK:
                    run = {'n': len(R['audio_runs']), 'type': t, 'audioFormat': f, 'audioType': st.get('audioType'), 'input': bool(st.get('input')),
                           'packets': 0, 'bytes': 0, 'max_payload': 0, 'first': None, 'last': None, 'max_gap_ms': 0, 'pts': [], 'seq_breaks': 0, 'ts_breaks': 0, 'mic_sent': 0}
                    R['audio_runs'].append(run)
                threading.Thread(target=s.audio, args=(u, t, mic, ev, run), daemon=True).start()
                out.append({'type': t, 'dataPort': u.getsockname()[1]})
            else:
                err(f'stream type {t} reached the radio (the radio skips it; the translator should leave it out)')
        return response(cseq, body=plist({'streams': out}), ctype='application/x-apple-binary-plist')

    # ----- event channel: the radio is the HTTP client there -----
    def event_accept(s, el):
        try: c, a = el.accept()
        except socket.timeout: err('nobody connected to the event port'); return
        note(f'event connection from {a}'); s.ev_sock = c

    def send_events(s):
        t0 = time.time()
        while s.ev_sock is None and time.time() - t0 < 5: time.sleep(0.05)
        if s.ev_sock is None: err('no event connection at RECORD'); return
        # Shapes as the radio sent them in the emulator (requestUI on CarPlayAppLaunch, changeModes on
        # Acquire/ReleaseResource); the exact params are not important to the translator.
        cmds = [{'type': 'requestUI'},
                {'type': 'changeModes', 'params': {'screen': {'type': 1, 'priority': 500, 'takeConstraint': 100, 'borrowConstraint': 100}, 'reasonStr': 'mock'}}]
        buf = [b'']; s.ev_sock.settimeout(5)
        for i, cmd in enumerate(cmds, 1):
            b = plist(cmd)
            s.ev_sock.sendall(f'POST /command RTSP/1.0\r\nCSeq: {i}\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: {len(b)}\r\n\r\n'.encode() + b)
            with LOCK: R['events']['sent'].append(cmd['type'])
            try: m = read_msg(s.ev_sock, buf)
            except socket.timeout: err(f'no answer to event {cmd["type"]}'); continue
            if m is None: err('event connection closed'); return
            line, hdr, _ = m
            if hdr.get('cseq') != str(i) or ' 200 ' not in line + ' ': err(f'event answer {line} cseq {hdr.get("cseq")}')
            else:
                with LOCK: R['events']['answered'].append(cmd['type'])

    # ----- timing: the radio is the client -----
    def timing(s, u, dest):
        u.settimeout(0.5); sent = {}
        while not stop.is_set():
            t = ntp_now(); q = bytes([0x80, 0xd2, 0, 7]) + b'\0' * 20 + struct.pack('>Q', t)
            u.sendto(q, dest); sent[t] = 1
            with LOCK: R['timing']['sent'] += 1
            end = time.time() + 0.5
            while time.time() < end:
                try: r, _ = u.recvfrom(128)
                except socket.timeout: break
                if len(r) >= 32 and r[1] & 0x7f == 0x53 and struct.unpack('>Q', r[8:16])[0] in sent:
                    with LOCK: R['timing']['matched'] += 1

    # ----- screen -----
    def screen(s, l, scid):
        try: c, _ = l.accept()
        except socket.timeout: err('no screen connection'); return
        k, iv = screen_key(scid); dec = Cipher(algorithms.AES(k), modes.CTR(iv)).decryptor()
        c.settimeout(1.0); buf = b''
        def need(n):
            nonlocal buf
            while len(buf) < n:
                if stop.is_set(): return None
                try: d = c.recv(65536)
                except socket.timeout: continue
                except OSError: return None
                if not d: return None
                buf += d
            x, buf = buf[:n], buf[n:]; return x
        while True:
            h = need(128)
            if h is None: break
            size, op = struct.unpack('<I', h[:4])[0], h[4]
            b = need(size)
            if b is None: err('screen stream cut inside a frame'); break
            with LOCK:
                R['screen']['opcodes'][str(op)] = R['screen']['opcodes'].get(str(op), 0) + 1
                if op == 0: R['screen']['video_sha256'].append(hashlib.sha256(dec.update(b)).hexdigest())
                elif op == 1: R['screen']['avcc'].append({'sha256': hashlib.sha256(b).hexdigest(), 'w': struct.unpack('<f', h[16:20])[0], 'h': struct.unpack('<f', h[20:24])[0]})

    # ----- audio -----
    def audio(s, u, t, mic, ev=None, run=None):
        u.settimeout(0.5 if ev is None else 0.1); got = R['audio'].setdefault(str(t), {'sha256': [], 'pt': []}); sent_mic = False
        raw = open(f'{OUT}.audio-{run["n"]}-{t}.raw', 'wb') if RECORD and run else None
        last_seq = last_ts = None
        while not stop.is_set() and not (ev and ev.is_set()):
            try: p, src = u.recvfrom(4096)
            except socket.timeout: continue
            if len(p) < 12 or p[0] >> 6 != 2: err(f'audio {t}: not plain RTP'); continue
            with LOCK: got['sha256'].append(hashlib.sha256(p[12:]).hexdigest()); got['pt'].append(p[1] & 0x7f)
            if run is not None:
                now = time.time(); seq, ts = struct.unpack('>HI', p[2:8])
                with LOCK:
                    if run['last'] is not None: run['max_gap_ms'] = max(run['max_gap_ms'], round((now - run['last']) * 1000))
                    if last_seq is not None and seq != (last_seq + 1) & 0xffff: run['seq_breaks'] += 1
                    if last_ts is not None and (ts - last_ts) & 0xffffffff != run['last_frames']: run['ts_breaks'] += 1
                    run['first'] = run['first'] or now; run['last'] = now; run['packets'] += 1; run['bytes'] += len(p) - 12
                    run['max_payload'] = max(run['max_payload'], len(p) - 12)
                    run['min_payload'] = min(run.get('min_payload', 1 << 20), len(p) - 12)
                    if (p[1] & 0x7f) not in run['pts']: run['pts'].append(p[1] & 0x7f)
                    ch = 1 if run['audioFormat'] in (0x4, 0x10, 0x40, 0x100, 0x400, 0x4000) else 2
                    run['last_frames'] = (len(p) - 12) // (2 * ch)
                last_seq, last_ts = seq, ts
                if raw: raw.write(p[12:])
            if mic and MIC_TONE and not sent_mic:
                sent_mic = True
                threading.Thread(target=s.mic_tone, args=(u, mic, run), daemon=True).start()
            elif mic and not sent_mic:
                sent_mic = True
                for i in range(5):
                    payload = hashlib.sha256(b'mic%d' % i).digest() * 4
                    u.sendto(struct.pack('>BBHII', 0x80, 100, i, i * 480, 0) + payload, mic)
                    with LOCK: R['mic_sent_sha256'].append(hashlib.sha256(payload).hexdigest())

    def mic_tone(s, u, mic, run):
        """2 s of a sine at MIC_TONE Hz, mono at the stream's PCM rate (16 kHz, or 24 kHz for format 0x40), big-endian,
        20 ms per packet (320 or 480 samples)."""
        import math
        rate = 24000 if run and run.get('audioFormat') == 0x40 else 16000
        n = rate // 50
        t0 = time.time()
        for i in range(100):
            if stop.is_set(): break
            pcm = b''.join(struct.pack('>h', int(12000 * math.sin(2 * math.pi * MIC_TONE * (i * n + k) / rate))) for k in range(n))
            try: u.sendto(struct.pack('>BBHII', 0x80, 100, i, i * n, 0) + pcm, mic)
            except OSError: break
            with LOCK: run['mic_sent'] += 1
            time.sleep(max(0, t0 + (i + 1) * 0.02 - time.time()))

def main():
    out = sys.argv[1]
    port = int(sys.argv[sys.argv.index('--port') + 1]) if '--port' in sys.argv else 5000
    timeout = float(sys.argv[sys.argv.index('--timeout') + 1]) if '--timeout' in sys.argv else 60
    after = sys.argv[sys.argv.index('--listen-after') + 1] if '--listen-after' in sys.argv else None
    t0 = time.time()
    if after:
        open(out + '.ready', 'w').write('ready')
        note(f'waiting for {after} before listening')
        while not os.path.exists(after) and time.time() - t0 < timeout: time.sleep(0.05)
    r = None
    if not after or os.path.exists(after):
        r = Radio(port)
        R['listen_at'] = time.time()
        threading.Thread(target=r.serve, daemon=True).start()
        note(f'listening on 127.0.0.1:{port}')
    if not after:
        open(out + '.ready', 'w').write('ready')
    stop.wait(max(0.1, timeout - (time.time() - t0)))
    stop.set(); time.sleep(0.6)
    with LOCK: json.dump(R, open(out, 'w'), indent=1)
    note(f'result written to {out}')

if __name__ == '__main__':
    main()
