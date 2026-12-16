#!/usr/bin/env python3
"""A pretend iPhone starting WIRELESS CarPlay against the translator (wcpd --translate), written
separately from the Rust side with Python's `cryptography`. Pairing code follows fake_iphone_pairing.py
(proven against our hap.rs, which a real iPhone accepted on 13 Dec 2026).

Where its behaviour comes from (docs/design/translator-design.md §9; W = the two captured wireless CarPlay
sessions in lvalen91/carplayd branch legacy docs 24-37, RC = that project's wired receiver code):
  - plaintext GET /info first only to learn the car key (seen from a real iPhone in our P13 test);
  - pair-verify in clear with X-Apple-HKP: 2 (W 29/30); pair-setup with PIN 3939 first when not paired;
  - encrypted POST /auth-setup = 01 + X25519 key (W 28/34/37, RC mfi/src/sap.rs);
  - session SETUP with the keys of the captured iOS 27 SETUP (W 27, RC fixture; values made up);
  - event connection to eventPort right after the SETUP reply (W 24 §5); answers the car's commands;
  - GET /info, RECORD, modesChanged, then stream SETUPs after RECORD (W 24/27), including a 102 media
    stream the translator must leave out;
  - screen: 128-byte headers, opcode 1 avcC plain, opcode 0 ChaCha20-Poly1305 (AAD header, counter
    nonce, bodySize incl. tag), opcode 5 keep-alive (W 25/31, RC session.rs);
  - audio RTP [hdr12][ct][tag16][nonce8 LE], AAD hdr[4:12], PT 100/101, +480 per packet (W 25, RC stream.rs);
  - answers the car's NTP requests on its timingPort (W 29 §10, 35 §9c);
  - decrypts microphone RTP sent to its dataPort with the Input key (W 29 direction, RC uplink.rs).
GUESSED: /feedback cadence, the modesChanged plist shape, audio format choice (first bit the car offers),
frame contents (hash-derived test patterns), TEARDOWN at the end.

usage: fake_wireless_iphone.py <host> <port> <result.json> [--expect-drop] [--check-mock-signature]
         [--frames N] [--expect-refusal]
"""
import hashlib, json, os, plistlib, socket, struct, sys, threading, time
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes, serialization

HERE = os.path.dirname(os.path.abspath(__file__))
N = int(open(os.path.join(HERE, 'srp_n.hex')).read().strip(), 16)
g = 5
H = lambda *p: hashlib.sha512(b''.join(p)).digest()
i2b = lambda x: x.to_bytes((x.bit_length() + 7) // 8, 'big')
pad = lambda x: x.to_bytes(384, 'big')
RAW = (serialization.Encoding.Raw, serialization.PublicFormat.Raw)
R = {'steps': [], 'errors': [], 'screen_sent_sha256': [], 'audio_sent_sha256': {}, 'mic_got_sha256': [], 'mic_bad': 0,
     'events_got': [], 'timing_answered': 0, 'info': None, 'setup_reply': None, 'streams_reply': None, 'dropped': False}
stop = threading.Event()

def step(m): R['steps'].append(m); print('fake iPhone:', m, flush=True)
def err(m): R['errors'].append(m); print('fake iPhone: ERROR', m, flush=True)

def hkdf(ikm, salt, info, n=32): return HKDF(hashes.SHA512(), n, salt.encode(), info.encode()).derive(ikm)
def cnonce(c): return b'\0' * 4 + c.to_bytes(8, 'little')
def lnonce(label): return label.encode().rjust(12, b'\0')

def tlv(*items):
    o = b''
    for t, v in items:
        if not v: o += bytes([t, 0])
        for i in range(0, len(v), 255):
            c = v[i:i + 255]; o += bytes([t, len(c)]) + c
    return o

def untlv(b):
    d, i, last = {}, 0, None
    while i + 2 <= len(b):
        t, n = b[i], b[i + 1]; v = b[i + 2:i + 2 + n]
        d[t] = d[t] + v if (t == last and t in d) else v
        last = t if n == 255 else None
        i += 2 + n
    return d

def pattern(tag, n):
    o = b''; i = 0
    while len(o) < n: o += hashlib.sha256(b'%s-%d' % (tag, i)).digest(); i += 1
    return o[:n]

class Framed:
    """[len u16 LE][ct][tag] frames, as the control and event channels use."""
    def __init__(s, read_key, write_key): s.r = ChaCha20Poly1305(read_key); s.w = ChaCha20Poly1305(write_key); s.rn = s.wn = 0; s.buf = b''
    def seal(s, data):
        out = b''
        for i in range(0, len(data), 1024):
            c = data[i:i + 1024]; aad = len(c).to_bytes(2, 'little')
            out += aad + s.w.encrypt(cnonce(s.wn), c, aad); s.wn += 1
        return out
    def open(s, more):
        s.buf += more; out = b''
        while len(s.buf) >= 2:
            n = int.from_bytes(s.buf[:2], 'little')
            if len(s.buf) < 2 + n + 16: break
            out += s.r.decrypt(cnonce(s.rn), s.buf[2:2 + n + 16], s.buf[:2]); s.rn += 1; s.buf = s.buf[2 + n + 16:]
        return out

def split_msg(data):
    if b'\r\n\r\n' not in data: return None
    head, rest = data.split(b'\r\n\r\n', 1)
    lines = head.decode('latin1').split('\r\n')
    hdr = {k.strip().lower(): v.strip() for k, v in (l.split(':', 1) for l in lines[1:] if ':' in l)}
    n = int(hdr.get('content-length', 0))
    if len(rest) < n: return None
    return lines[0], hdr, rest[:n], rest[n:]

class Control:
    def __init__(s, host, port):
        s.s = socket.create_connection((host, port), timeout=15); s.cseq = 0; s.ch = None; s.plain = b''; s.raw = b''
    def encrypt_with(s, shared):  # the controller's side of hap::Channel::accessory
        s.ch = Framed(hkdf(shared, 'Control-Salt', 'Control-Read-Encryption-Key'), hkdf(shared, 'Control-Salt', 'Control-Write-Encryption-Key'))
    def req(s, method, uri, body=b'', ctype='application/x-apple-binary-plist', extra=''):
        s.cseq += 1
        msg = f'{method} {uri} RTSP/1.0\r\nCSeq: {s.cseq}\r\nContent-Length: {len(body)}\r\n'
        if body: msg += f'Content-Type: {ctype}\r\n'
        msg += 'User-Agent: AirPlay/980.63.2\r\nX-Apple-ProtocolVersion: 1\r\n' + extra + '\r\n'
        data = msg.encode() + body
        s.s.sendall(s.ch.seal(data) if s.ch else data)
        while True:
            m = split_msg(s.plain)
            if m:
                line, hdr, b, s.plain = m
                if hdr.get('cseq') != str(s.cseq): err(f'reply CSeq {hdr.get("cseq")} for {s.cseq}')
                return int(line.split(' ')[1]), hdr, b
            chunk = s.s.recv(65536)
            if not chunk: raise ConnectionError('control connection closed')
            s.plain += s.ch.open(chunk) if s.ch else chunk

def plist(o): return plistlib.dumps(o, fmt=plistlib.FMT_BINARY)

def pair(c, carpk, pid, ltsk, ltpk, need_setup):
    if need_setup:
        st, _, b = c.req('POST', '/pair-setup', tlv((6, b'\x01'), (0, b'\x00')), 'application/octet-stream', 'X-Apple-HKP: 4\r\n')
        m = untlv(b); salt, B = m[2], int.from_bytes(m[3], 'big')
        a = int.from_bytes(os.urandom(32), 'big'); A = pow(g, a, N)
        k = int.from_bytes(H(pad(N), pad(g)), 'big'); u = int.from_bytes(H(pad(A), pad(B)), 'big')
        x = int.from_bytes(H(salt, H(b'Pair-Setup:3939')), 'big')
        S = pow((B - k * pow(g, x, N)) % N, a + u * x, N); K = H(i2b(S))
        hx = bytes(p ^ q for p, q in zip(H(i2b(N)), H(b'\x05')))
        M1 = H(hx, H(b'Pair-Setup'), salt, i2b(A), i2b(B), K)
        st, _, b = c.req('POST', '/pair-setup', tlv((6, b'\x03'), (3, i2b(A)), (4, M1)), 'application/octet-stream', 'X-Apple-HKP: 4\r\n')
        m = untlv(b); assert 7 not in m and m[4] == H(i2b(A), M1, K), 'pair-setup M4'
        ek = hkdf(K, 'Pair-Setup-Encrypt-Salt', 'Pair-Setup-Encrypt-Info')
        sx = hkdf(K, 'Pair-Setup-Controller-Sign-Salt', 'Pair-Setup-Controller-Sign-Info')
        sub = tlv((1, pid), (3, ltpk), (10, ltsk.sign(sx + pid + ltpk)))
        st, _, b = c.req('POST', '/pair-setup', tlv((6, b'\x05'), (5, ChaCha20Poly1305(ek).encrypt(lnonce('PS-Msg05'), sub, None))), 'application/octet-stream', 'X-Apple-HKP: 4\r\n')
        m = untlv(b); assert 7 not in m, 'pair-setup M6'
        sub = untlv(ChaCha20Poly1305(ek).decrypt(lnonce('PS-Msg06'), m[5], None))
        assert sub[3] == carpk, 'car key in pair-setup differs from /info pk'
        step('pair-setup M1-M6 with PIN 3939 done')
    eph = X25519PrivateKey.generate(); epub = eph.public_key().public_bytes(*RAW)
    st, _, b = c.req('POST', '/pair-verify', tlv((6, b'\x01'), (3, epub)), 'application/octet-stream', 'X-Apple-HKP: 2\r\nX-Apple-PD: 1\r\n')
    m = untlv(b); apub = m[3]; shared = eph.exchange(X25519PublicKey.from_public_bytes(apub))
    sk = hkdf(shared, 'Pair-Verify-Encrypt-Salt', 'Pair-Verify-Encrypt-Info')
    sub = untlv(ChaCha20Poly1305(sk).decrypt(lnonce('PV-Msg02'), m[5], None))
    Ed25519PublicKey.from_public_bytes(carpk).verify(sub[10], apub + sub[1] + epub)
    sub = tlv((1, pid), (10, ltsk.sign(epub + pid + apub)))
    st, _, b = c.req('POST', '/pair-verify', tlv((6, b'\x03'), (5, ChaCha20Poly1305(sk).encrypt(lnonce('PV-Msg03'), sub, None))), 'application/octet-stream', 'X-Apple-HKP: 2\r\n')
    m = untlv(b); assert m.get(6) == b'\x04' and 7 not in m, f'pair-verify M4 {m}'
    step('pair-verify done; control channel encrypted')
    c.encrypt_with(shared)
    return shared

def ntp_responder(u):
    u.settimeout(0.5)
    while not stop.is_set():
        try: q, a = u.recvfrom(128)
        except socket.timeout: continue
        except OSError: return
        if len(q) >= 32 and q[1] & 0x7f == 0x52:
            t = time.time() + 2208988800; now = struct.pack('>Q', (int(t) << 32) | int((t % 1) * (1 << 32)))
            u.sendto(bytes([0x80, 0xd3, 0, 7]) + q[4:8] + q[24:32] + now + now, a)
            R['timing_answered'] += 1

def event_channel(host, port, shared):
    # The car writes with Events-Write and reads with Events-Read (RC rtsp/src/control.rs); we mirror it.
    ch = Framed(hkdf(shared, 'Events-Salt', 'Events-Write-Encryption-Key'), hkdf(shared, 'Events-Salt', 'Events-Read-Encryption-Key'))
    s = socket.create_connection((host, port), timeout=1)
    step('event channel connected')
    plain = b''
    while not stop.is_set():
        try: chunk = s.recv(65536)
        except socket.timeout: continue
        except OSError: return
        if not chunk: return
        try: plain += ch.open(chunk)
        except Exception: err('event data does not decrypt'); return
        while True:
            m = split_msg(plain)
            if not m: break
            line, hdr, body, plain = m
            try: t = plistlib.loads(body).get('type')
            except Exception: t = None
            R['events_got'].append(t)
            step(f'event from the car: {line} type {t}')
            s.sendall(ch.seal(f'RTSP/1.0 200 OK\r\nCSeq: {hdr.get("cseq")}\r\nContent-Length: 0\r\n\r\n'.encode()))

def mic_listener(u, key):
    u.settimeout(0.5); a = ChaCha20Poly1305(key)
    while not stop.is_set():
        try: p, _ = u.recvfrom(4096)
        except socket.timeout: continue
        except OSError: return
        try:
            plain = a.decrypt(b'\0' * 4 + p[-8:], p[12:-8], p[4:12])
            R['mic_got_sha256'].append(hashlib.sha256(plain).hexdigest())
        except Exception: R['mic_bad'] += 1

def first_bit(v):
    return v & -v if v else 0

def main():
    host, port, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    expect_drop = '--expect-drop' in sys.argv; expect_refusal = '--expect-refusal' in sys.argv
    frames = int(sys.argv[sys.argv.index('--frames') + 1]) if '--frames' in sys.argv else 30
    try:
        run(host, port, frames, expect_drop, expect_refusal)
    except (ConnectionError, OSError) as e:
        R['dropped'] = True
        (step if expect_drop or expect_refusal else err)(f'connection dropped: {e}')
    except AssertionError as e:
        err(f'check failed: {e}')
    stop.set(); time.sleep(0.6)
    json.dump(R, open(out, 'w'), indent=1)
    print('fake iPhone: result written to', out, flush=True)
    sys.exit(1 if R['errors'] else 0)

def run(host, port, frames, expect_drop, expect_refusal):
    keyfile = os.path.join(os.environ.get('FAKE_IPHONE_STATE', HERE), '.wireless-phone-key')
    first = not os.path.exists(keyfile)
    if first:
        open(keyfile, 'wb').write(Ed25519PrivateKey.generate().private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption()))
    ltsk = Ed25519PrivateKey.from_private_bytes(open(keyfile, 'rb').read()); ltpk = ltsk.public_key().public_bytes(*RAW)
    pid = b'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
    c = Control(host, port)
    st, _, b = c.req('GET', '/info')
    carpk = plistlib.loads(b)['pk']
    step(f'plaintext /info: {st}, car key {carpk.hex()[:16]}...')
    shared = pair(c, carpk, pid, ltsk, ltpk, first)

    # /auth-setup: what CarPlay uses where AirPlay video would use FairPlay
    ck = X25519PrivateKey.generate(); cpub = ck.public_key().public_bytes(*RAW)
    st, _, b = c.req('POST', '/auth-setup', b'\x01' + cpub, 'application/octet-stream')
    if expect_refusal:
        assert st != 200, f'auth-setup answered {st} although wired CarPlay is present'
        step(f'auth-setup refused with {st} (wired CarPlay present), as expected')
        R['refused'] = st
        return
    assert st == 200, f'auth-setup {st}'
    spub = b[:32]; cl = struct.unpack('>I', b[32:36])[0]; cert = b[36:36 + cl]
    sl = struct.unpack('>I', b[36 + cl:40 + cl])[0]; esig = b[40 + cl:40 + cl + sl]
    assert len(b) == 40 + cl + sl, 'auth-setup reply length'
    sh = ck.exchange(X25519PublicKey.from_public_bytes(spub))
    sig = Cipher(algorithms.AES(hashlib.sha1(b'AES-KEY' + sh).digest()[:16]), modes.CTR(hashlib.sha1(b'AES-IV' + sh).digest()[:16])).decryptor().update(esig)
    if '--check-mock-signature' in sys.argv:
        assert sig[:20] == hashlib.sha1(spub + cpub).digest(), 'signature does not cover SHA1(server pub | client pub)'
    step(f'auth-setup: certificate {cl} bytes, signature {sl} bytes, decrypts')

    # session SETUP (keys of the captured iOS 27 SETUP; values made up)
    tu = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); tu.bind(('127.0.0.1', 0))
    threading.Thread(target=ntp_responder, args=(tu,), daemon=True).start()
    sess = {'name': 'Fake iPhone', 'model': 'iPhone18,4', 'osName': 'iPhone OS', 'osVersion': '27.0', 'osBuildVersion': '24A5370h',
            'sourceVersion': '980.63.2', 'deviceID': 'AA:BB:CC:00:11:22', 'macAddress': 'AA:BB:CC:00:11:22',
            'sessionUUID': '0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0', 'sessionCorrelationUUID': '11111111-2222-3333-4444-555555555555',
            'timingPort': tu.getsockname()[1], 'keepAliveLowPower': True, 'statsCollectionEnabled': False, 'updateSessionRequest': False,
            'internalBuild': False, 'diagnosticsAndUsage': False,
            'features': ['uiContext', 'viewAreas', 'cornerMasks', 'focusTransfer', 'h.264Level5.1', 'mainBuffered', 'altScreen', 'enhancedSiri',
                         'hevc', 'vehicleStateProtocol', 'sessionManagement', 'videoPlayback', 'logTransfer', 'iAPChannel']}
    uri = 'rtsp://192.168.43.1/7438011939293845123'
    st, _, b = c.req('SETUP', uri, plist(sess))
    assert st == 200, f'session SETUP {st}'
    rep = plistlib.loads(b); R['setup_reply'] = sorted(rep.keys())
    step(f'session SETUP reply {rep}')
    threading.Thread(target=event_channel, args=(host, rep['eventPort'], shared), daemon=True).start()

    st, _, b = c.req('GET', '/info')
    info = plistlib.loads(b)
    R['info'] = {'keys': sorted(info.keys()), 'displays': len(info.get('displays', [])), 'hid': len(info.get('hidDevices', [])), 'features': info.get('features')}
    assert info.get('displays'), '/info without displays (a real iPhone tears down: W 12 l.73)'
    fmts = {f['type']: f for f in info.get('audioFormats', [])}
    step(f'encrypted /info: {len(b)} bytes, audio types {sorted(fmts)}')

    st, _, _ = c.req('RECORD', uri)
    assert st == 200, f'RECORD {st}'
    step('RECORD 200')
    c.req('POST', '/command', plist({'type': 'modesChanged', 'params': {'appStates': [], 'resources': [{'resourceID': 1, 'entity': 2}]}}))

    # streams after RECORD, as captured: screen first, then audio (102 must be left out by the translator)
    scid_v, scid_a, scid_b, scid_m = 1234567890123, 2234567890123, 3234567890123, 4234567890123
    st, _, b = c.req('SETUP', uri, plist({'streams': [{'type': 110, 'streamConnectionID': scid_v, 'latencyMs': 75, 'uuid': 'E5F7A68D-0000-4000-8000-00000000C330'}]}))
    assert st == 200, f'screen SETUP {st}'
    sv = plistlib.loads(b)['streams'][0]; step(f'screen SETUP reply {sv}')
    mic = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); mic.bind(('127.0.0.1', 0))
    in_key = hkdf(shared, f'DataStream-Salt{scid_a}', 'DataStream-Input-Encryption-Key')
    threading.Thread(target=mic_listener, args=(mic, in_key), daemon=True).start()
    st, _, b = c.req('SETUP', uri, plist({'streams': [
        {'type': 100, 'input': True, 'audioType': 'speechRecognition', 'dataPort': mic.getsockname()[1], 'audioLatencyMs': 80,
         'supportsRTPPacketRedundancy': True, 'streamConnectionID': scid_a, 'audioFormat': first_bit(fmts.get(100, {}).get('audioOutputFormats', 0))},
        {'type': 101, 'audioType': 'default', 'audioLatencyMs': 80, 'streamConnectionID': scid_b, 'audioFormat': first_bit(fmts.get(101, {}).get('audioOutputFormats', 0))},
        {'type': 102, 'audioType': 'media', 'controlPort': 53281, 'spf': 1024, 'audioLatencyMs': 1000, 'streamConnectionID': scid_m, 'audioFormat': 8388608}]}))
    assert st == 200, f'audio SETUP {st}'
    streams = plistlib.loads(b)['streams']; R['streams_reply'] = streams
    types = sorted(s['type'] for s in streams)
    assert types == [100, 101], f'audio SETUP reply types {types}'
    step(f'audio SETUP reply {streams}')

    # screen
    v = socket.create_connection((host, sv['dataPort']), timeout=5)
    sa = ChaCha20Poly1305(hkdf(shared, f'DataStream-Salt{scid_v}', 'DataStream-Output-Encryption-Key')); sn = 0
    def frame(op, body, plain_size=None):
        h = bytearray(128); h[0:4] = struct.pack('<I', len(body) if plain_size is None else plain_size + 16); h[4] = op
        h[8:16] = struct.pack('<Q', int(time.time() * 1e9))
        if op == 1: h[16:24] = struct.pack('<ff', 800.0, 480.0)
        return bytes(h)
    avcc = pattern(b'avcC', 40)
    v.sendall(frame(1, avcc) + avcc)
    akeys = {100: hkdf(shared, f'DataStream-Salt{scid_a}', 'DataStream-Output-Encryption-Key'), 101: hkdf(shared, f'DataStream-Salt{scid_b}', 'DataStream-Output-Encryption-Key')}
    aports = {s['type']: s['dataPort'] for s in streams}
    au = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    seq = {100: 0, 101: 0}
    last_feedback = time.time()
    for i in range(frames):
        plain = pattern(b'frame%d' % i, 3000 if i % 10 == 0 else 200 + i)
        h = frame(0, None, len(plain))
        v.sendall(h + sa.encrypt(cnonce(sn), plain, h)); sn += 1
        R['screen_sent_sha256'].append(hashlib.sha256(plain).hexdigest())
        if i % 10 == 5:
            ka = pattern(b'ka%d' % i, 16); v.sendall(frame(5, ka) + ka)
        for t in (100, 101):
            payload = pattern(b'pcm%d-%d' % (t, seq[t]), 480)
            hdr = struct.pack('>BBHII', 0x80, t, seq[t], seq[t] * 480, 0)
            a = ChaCha20Poly1305(akeys[t]); n8 = seq[t].to_bytes(8, 'little')
            au.sendto(hdr + a.encrypt(b'\0' * 4 + n8, payload, hdr[4:12]) + n8, (host, aports[t]))
            R['audio_sent_sha256'].setdefault(str(t), []).append(hashlib.sha256(payload).hexdigest())
            seq[t] += 1
        if time.time() - last_feedback > 1.0:
            c.req('POST', '/feedback'); last_feedback = time.time()
        time.sleep(0.05)
    step(f'sent {frames} video frames, opcode 1 and 5 frames, {seq[100]} + {seq[101]} audio packets')
    t0 = time.time()
    while (len(R['events_got']) < 2 or not R['mic_got_sha256'] or R['timing_answered'] < 1) and time.time() - t0 < 6:
        time.sleep(0.1)
    if expect_drop:
        step('waiting for the translator to drop the session (dongle unplugged / cable plugged in)')
        t0 = time.time()
        while time.time() - t0 < 10:
            c.req('POST', '/feedback'); time.sleep(0.3)
        raise AssertionError('the session was not dropped within 10 s')
    st, _, _ = c.req('TEARDOWN', uri, plist({}))
    step(f'TEARDOWN {st}')
    v.close()

if __name__ == '__main__':
    main()
