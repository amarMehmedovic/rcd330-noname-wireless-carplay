#!/usr/bin/env python3
"""A pretend iPhone for the pairing test, written separately from the Rust side, with Python's
`cryptography` library. Runs pair-setup (normal or transient), pair-verify, then one encrypted request.

usage: fake_iphone_pairing.py <host> <port> <car public key hex> [transient|full|verify-only]
"""
import hashlib, os, socket, sys
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes, serialization

N = int(open(os.path.join(os.path.dirname(__file__), 'srp_n.hex')).read().strip(), 16)
g = 5
H = lambda *p: hashlib.sha512(b''.join(p)).digest()
i2b = lambda x: x.to_bytes((x.bit_length() + 7) // 8, 'big')
pad = lambda x: x.to_bytes(384, 'big')

def hkdf(ikm, salt, info, n=32):
    return HKDF(hashes.SHA512(), n, salt.encode(), info.encode()).derive(ikm)

def tlv(*items):
    o = b''
    for t, v in items:
        if not v:
            o += bytes([t, 0])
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

def nonce(label): return label.encode().rjust(12, b'\0')

class Conn:
    def __init__(s, host, port):
        s.s = socket.create_connection((host, port), timeout=10); s.cseq = 0; s.r = s.w = None; s.rn = s.wn = 0; s.buf = b''
    def send(s, data):
        if s.w:
            out = b''
            for i in range(0, len(data), 1024):
                c = data[i:i + 1024]; aad = len(c).to_bytes(2, 'little')
                out += aad + s.w.encrypt(b'\0' * 4 + s.wn.to_bytes(8, 'little'), c, aad); s.wn += 1
            data = out
        s.s.sendall(data)
    def recv_plain(s):
        while True:
            if s.r:
                while len(s.buf) >= 2:
                    n = int.from_bytes(s.buf[:2], 'little')
                    if len(s.buf) < 2 + n + 16: break
                    aad = s.buf[:2]
                    s.plain += s.r.decrypt(b'\0' * 4 + s.rn.to_bytes(8, 'little'), s.buf[2:2 + n + 16], aad); s.rn += 1
                    s.buf = s.buf[2 + n + 16:]
                data = s.plain
            else:
                data = s.buf
            if b'\r\n\r\n' in data:
                head, rest = data.split(b'\r\n\r\n', 1)
                ln = next((int(l.split(b':')[1]) for l in head.split(b'\r\n') if l.lower().startswith(b'content-length')), 0)
                if len(rest) >= ln:
                    if s.r: s.plain = rest[ln:]
                    else: s.buf = rest[ln:]
                    return head.decode(), rest[:ln]
            chunk = s.s.recv(65536)
            if not chunk: raise SystemExit('connection closed')
            s.buf += chunk
    def req(s, method, path, body=b''):
        s.cseq += 1
        s.send(f'{method} {path} RTSP/1.0\r\nCSeq: {s.cseq}\r\nContent-Length: {len(body)}\r\nContent-Type: application/octet-stream\r\nX-Apple-HKP: 3\r\n\r\n'.encode() + body)
        return s.recv_plain()
    def encrypt_with(s, shared):
        s.w = ChaCha20Poly1305(hkdf(shared, 'Control-Salt', 'Control-Write-Encryption-Key'))
        s.r = ChaCha20Poly1305(hkdf(shared, 'Control-Salt', 'Control-Read-Encryption-Key'))
        s.plain = b''

def main():
    host, port, carpk = sys.argv[1], int(sys.argv[2]), bytes.fromhex(sys.argv[3])
    mode = sys.argv[4] if len(sys.argv) > 4 else 'full'
    state = os.path.join(os.path.dirname(os.path.abspath(__file__)), '.phone-key')
    if not os.path.exists(state):
        open(state, 'wb').write(Ed25519PrivateKey.generate().private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption()))
    ltsk = Ed25519PrivateKey.from_private_bytes(open(state, 'rb').read())
    ltpk = ltsk.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    pid = b'11111111-2222-3333-4444-555555555555'
    c = Conn(host, port)

    if mode in ('full', 'transient'):
        flags = (0x10).to_bytes(1, 'little') if mode == 'transient' else b''
        h, b = c.req('POST', '/pair-setup', tlv((6, b'\x01'), (0, b'\x00'), *([(19, flags)] if flags else [])))
        m = untlv(b); salt, B = m[2], int.from_bytes(m[3], 'big')
        print('M2: salt', len(salt), 'B', len(m[3]))
        a = int.from_bytes(os.urandom(32), 'big'); A = pow(g, a, N)
        k = int.from_bytes(H(pad(N), pad(g)), 'big'); u = int.from_bytes(H(pad(A), pad(B)), 'big')
        x = int.from_bytes(H(salt, H(b'Pair-Setup:3939')), 'big')
        S = pow((B - k * pow(g, x, N)) % N, a + u * x, N); K = H(i2b(S))
        hx = bytes(p ^ q for p, q in zip(H(i2b(N)), H(b'\x05')))
        M1 = H(hx, H(b'Pair-Setup'), salt, i2b(A), i2b(B), K)
        h, b = c.req('POST', '/pair-setup', tlv((6, b'\x03'), (3, i2b(A)), (4, M1)))
        m = untlv(b)
        assert 7 not in m, f'M4 error {m.get(7)}'
        assert m[4] == H(i2b(A), M1, K), 'server proof M2 wrong'
        print('M4: server proof correct')
        if mode == 'transient':
            c.encrypt_with(K)
        else:
            ek = hkdf(K, 'Pair-Setup-Encrypt-Salt', 'Pair-Setup-Encrypt-Info')
            sx = hkdf(K, 'Pair-Setup-Controller-Sign-Salt', 'Pair-Setup-Controller-Sign-Info')
            sub = tlv((1, pid), (3, ltpk), (10, ltsk.sign(sx + pid + ltpk)))
            h, b = c.req('POST', '/pair-setup', tlv((6, b'\x05'), (5, ChaCha20Poly1305(ek).encrypt(nonce('PS-Msg05'), sub, None))))
            m = untlv(b); assert 7 not in m, f'M6 error {m.get(7)}'
            sub = untlv(ChaCha20Poly1305(ek).decrypt(nonce('PS-Msg06'), m[5], None))
            ax = hkdf(K, 'Pair-Setup-Accessory-Sign-Salt', 'Pair-Setup-Accessory-Sign-Info')
            Ed25519PublicKey.from_public_bytes(sub[3]).verify(sub[10], ax + sub[1] + sub[3])
            assert sub[3] == carpk, 'car key in pair-setup differs from the advertised pk'
            print('M6: car', sub[1].decode(), 'signature correct, key matches pk')

    if mode in ('full', 'verify-only'):
        eph = X25519PrivateKey.generate(); epub = eph.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
        h, b = c.req('POST', '/pair-verify', tlv((6, b'\x01'), (3, epub)))
        m = untlv(b); apub = m[3]; shared = eph.exchange(X25519PublicKey.from_public_bytes(apub))
        sk = hkdf(shared, 'Pair-Verify-Encrypt-Salt', 'Pair-Verify-Encrypt-Info')
        sub = untlv(ChaCha20Poly1305(sk).decrypt(nonce('PV-Msg02'), m[5], None))
        Ed25519PublicKey.from_public_bytes(carpk).verify(sub[10], apub + sub[1] + epub)
        print('PV M2: car signature correct with the advertised pk')
        sub = tlv((1, pid), (10, ltsk.sign(epub + pid + apub)))
        h, b = c.req('POST', '/pair-verify', tlv((6, b'\x03'), (5, ChaCha20Poly1305(sk).encrypt(nonce('PV-Msg03'), sub, None))))
        m = untlv(b); assert m.get(6) == b'\x04' and 7 not in m, f'PV M4 {m}'
        print('PV M4: verified')
        c.encrypt_with(shared)

    h, b = c.req('GET', '/info')
    print('encrypted reply:', h.split('\r\n')[0])

main()
