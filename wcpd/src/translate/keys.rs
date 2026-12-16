//! Every key and cipher the translator uses, on both sides. Sources (see docs/design/translator-design.md §4):
//!
//! iPhone side (Wi-Fi, HomeKit-paired AirPlay; protocol reference lvalen91/carplayd
//! `vendor/ncm_carplayd/receiver_core/crates/{receiver/src/stream.rs, rtsp/src/control.rs, receiver/src/session.rs}`):
//! - stream keys: HKDF-SHA512(ikm = pair-verify shared secret, salt "DataStream-Salt"+decimal streamConnectionID,
//!   info "DataStream-Output-Encryption-Key" (iPhone -> car: screen and audio) / "...-Input-..." (car -> iPhone: mic));
//! - event channel: HKDF-SHA512(ikm, "Events-Salt", "Events-Read/Write-Encryption-Key"), NOT swapped: the car is the
//!   HTTP client there and writes with Events-Write;
//! - screen: ChaCha20-Poly1305 per opcode-0 body, AAD = the 128-byte header as received, nonce = 4 zero bytes +
//!   64-bit LE counter of opcode-0 frames;
//! - audio RTP: payload = ciphertext | tag16 | nonce8 (LE), AAD = RTP header bytes 4..12 (timestamp, SSRC).
//!
//! Radio side (seen in the emulator, docs/design/phase3-airplay-server.md §5, §10): no `ekey`, so the master key is 16
//! zero bytes; screen key/IV = SHA-512("AirPlayStreamKey"/"AirPlayStreamIV" + decimal id | master)[0..16];
//! AES-128-CTR, big-endian counter, one keystream for all opcode-0 bodies of the connection; audio is plain.
use aes::cipher::{KeyIvInit, StreamCipher};
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::ChaCha20Poly1305;
use sha2::{Digest, Sha512};

pub type Aes128Ctr = ctr::Ctr128BE<aes::Aes128>;

fn hkdf32(ikm: &[u8], salt: &str, info: &str) -> [u8; 32] {
    crate::hap::hkdf(ikm, salt, info, 32).try_into().unwrap()
}

/// (output = iPhone -> car, input = car -> iPhone) keys of one data stream.
pub fn stream_keys(ikm: &[u8], stream_connection_id: u64) -> ([u8; 32], [u8; 32]) {
    let salt = format!("DataStream-Salt{stream_connection_id}");
    (hkdf32(ikm, &salt, "DataStream-Output-Encryption-Key"), hkdf32(ikm, &salt, "DataStream-Input-Encryption-Key"))
}

/// (read, write) keys of the event channel, from the car's side.
pub fn event_keys(ikm: &[u8]) -> ([u8; 32], [u8; 32]) {
    (hkdf32(ikm, "Events-Salt", "Events-Read-Encryption-Key"), hkdf32(ikm, "Events-Salt", "Events-Write-Encryption-Key"))
}

/// The radio's screen key and IV for a stream (210.81, `AirPlay_DeriveAESKeySHA512ForScreen`).
pub fn radio_screen_key(stream_connection_id: u64, master: &[u8; 16]) -> ([u8; 16], [u8; 16]) {
    let d = |label: &str| -> [u8; 16] {
        let mut h = Sha512::new();
        h.update(format!("{label}{stream_connection_id}").as_bytes());
        h.update(master);
        h.finalize()[..16].try_into().unwrap()
    };
    (d("AirPlayStreamKey"), d("AirPlayStreamIV"))
}

/// The radio-side screen cipher: one AES-128-CTR keystream for every opcode-0 body on the connection.
pub struct RadioScreen(Aes128Ctr);

impl RadioScreen {
    pub fn new(stream_connection_id: u64) -> RadioScreen {
        let (k, iv) = radio_screen_key(stream_connection_id, &[0; 16]);
        RadioScreen(Aes128Ctr::new(&k.into(), &iv.into()))
    }
    pub fn apply(&mut self, body: &mut [u8]) {
        self.0.apply_keystream(body);
    }
}

fn counter_nonce(c: u64) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[4..].copy_from_slice(&c.to_le_bytes());
    n
}

/// The iPhone-side screen cipher (open for iPhone -> car frames; seal for the fake iPhone in tests).
pub struct PhoneScreen {
    aead: ChaCha20Poly1305,
    counter: u64,
}

impl PhoneScreen {
    pub fn new(output_key: &[u8; 32]) -> PhoneScreen {
        PhoneScreen { aead: ChaCha20Poly1305::new_from_slice(output_key).unwrap(), counter: 0 }
    }
    /// Decrypt one opcode-0 body (ciphertext | tag) with the header as AAD. The counter moves on only on success.
    pub fn open(&mut self, header: &[u8], body: &[u8]) -> Option<Vec<u8>> {
        let p = self.aead.decrypt((&counter_nonce(self.counter)).into(), Payload { msg: body, aad: header }).ok()?;
        self.counter += 1;
        Some(p)
    }
    #[cfg(test)]
    pub fn seal(&mut self, header: &[u8], plain: &[u8]) -> Vec<u8> {
        let c = self.aead.encrypt((&counter_nonce(self.counter)).into(), Payload { msg: plain, aad: header }).unwrap();
        self.counter += 1;
        c
    }
    #[cfg(test)]
    pub fn frames(&self) -> u64 {
        self.counter
    }
}

pub const RTP_HEADER: usize = 12;
pub const AUDIO_OVERHEAD: usize = 16 + 8;

/// iPhone -> car audio: `[rtp header 12][ciphertext][tag 16][nonce 8]` -> plain `[rtp header][payload]`.
pub fn open_audio(key: &[u8; 32], pkt: &[u8]) -> Option<Vec<u8>> {
    if pkt.len() < RTP_HEADER + AUDIO_OVERHEAD {
        return None;
    }
    let (hdr, rest) = pkt.split_at(RTP_HEADER);
    let (ct, n8) = rest.split_at(rest.len() - 8);
    let mut nonce = [0u8; 12];
    nonce[4..].copy_from_slice(n8);
    let plain = ChaCha20Poly1305::new_from_slice(key).ok()?.decrypt((&nonce).into(), Payload { msg: ct, aad: &hdr[4..12] }).ok()?;
    let mut out = hdr.to_vec();
    out.extend_from_slice(&plain);
    Some(out)
}

/// Car -> iPhone audio (microphone): plain RTP in, the iPhone's layout out, nonce = `counter` (LE).
pub fn seal_audio(key: &[u8; 32], plain_rtp: &[u8], counter: u64) -> Option<Vec<u8>> {
    if plain_rtp.len() < RTP_HEADER {
        return None;
    }
    let (hdr, payload) = plain_rtp.split_at(RTP_HEADER);
    let n8 = counter.to_le_bytes();
    let ct = ChaCha20Poly1305::new_from_slice(key).ok()?.encrypt((&counter_nonce(counter)).into(), Payload { msg: payload, aad: &hdr[4..12] }).ok()?;
    let mut out = hdr.to_vec();
    out.extend_from_slice(&ct);
    out.extend_from_slice(&n8);
    Some(out)
}

/// A length-framed ChaCha20-Poly1305 byte channel (`[len u16 LE][ciphertext][tag16]`, AAD = the length,
/// nonce = 4 zero bytes + 64-bit LE counter per direction, at most 1024 plaintext bytes per frame): the
/// layout of `hap::Channel`, with explicit keys so the event channel can use its own (unswapped) ones.
pub struct Framed {
    read: ChaCha20Poly1305,
    write: ChaCha20Poly1305,
    rn: u64,
    wn: u64,
}

impl Framed {
    pub fn new(read: &[u8; 32], write: &[u8; 32]) -> Framed {
        Framed { read: ChaCha20Poly1305::new_from_slice(read).unwrap(), write: ChaCha20Poly1305::new_from_slice(write).unwrap(), rn: 0, wn: 0 }
    }
    /// The car's end of the event channel.
    pub fn events_car(ikm: &[u8]) -> Framed {
        let (r, w) = event_keys(ikm);
        Framed::new(&r, &w)
    }
    pub fn encrypt(&mut self, plain: &[u8]) -> Vec<u8> {
        let mut o = Vec::new();
        for c in plain.chunks(1024) {
            let aad = (c.len() as u16).to_le_bytes();
            let sealed = self.write.encrypt((&counter_nonce(self.wn)).into(), Payload { msg: c, aad: &aad }).unwrap();
            self.wn += 1;
            o.extend_from_slice(&aad);
            o.extend_from_slice(&sealed);
        }
        o
    }
    /// Takes whole frames off the front of `buf`; Err when a frame fails to authenticate.
    pub fn decrypt(&mut self, buf: &mut Vec<u8>) -> Result<Vec<u8>, ()> {
        let mut out = Vec::new();
        while buf.len() >= 2 {
            let len = u16::from_le_bytes([buf[0], buf[1]]) as usize;
            if buf.len() < 2 + len + 16 {
                break;
            }
            let aad = [buf[0], buf[1]];
            let p = self.read.decrypt((&counter_nonce(self.rn)).into(), Payload { msg: &buf[2..2 + len + 16], aad: &aad }).map_err(|_| ())?;
            self.rn += 1;
            out.extend_from_slice(&p);
            buf.drain(..2 + len + 16);
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn h(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    /// Seen in the emulator: the radio's own libAirPlay derived exactly this for streamConnectionID
    /// 20015998341291 without an ekey (aptrace, docs/design/phase3-airplay-server.md §10).
    #[test]
    fn radio_screen_key_matches_the_radio() {
        let (k, iv) = radio_screen_key(20015998341291, &[0; 16]);
        assert_eq!(k.to_vec(), h("f3c38455eaa6daef6a4dbb57ae639bcd"));
        assert_eq!(iv.to_vec(), h("8a6f14aaba037e28f23e89434edca3fd"));
    }

    /// NIST SP 800-38A F.5.1 (CTR-AES128.Encrypt); the second block carries into the 2nd-lowest counter byte.
    #[test]
    fn aes_ctr_nist_vector_and_continuity() {
        let key = h("2b7e151628aed2a6abf7158809cf4f3c");
        let iv = h("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff");
        let pt = h("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710");
        let ct = h("874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff5ae4df3edbd5d35e5b4f09020db03eab1e031dda2fbe03d1792170a0f3009cee");
        let mut a = Aes128Ctr::new_from_slices(&key, &iv).unwrap();
        let mut buf = pt.clone();
        a.apply_keystream(&mut buf);
        assert_eq!(buf, ct);
        // Same bytes in odd-sized pieces (frame bodies are not multiples of 16): one continuous keystream.
        let mut b = Aes128Ctr::new_from_slices(&key, &iv).unwrap();
        let mut buf = pt.clone();
        let (x, rest) = buf.split_at_mut(7);
        let (y, z) = rest.split_at_mut(30);
        b.apply_keystream(x);
        b.apply_keystream(y);
        b.apply_keystream(z);
        assert_eq!(buf, ct);
    }

    /// RFC 8439 §2.8.2 AEAD vector: checks the ChaCha20-Poly1305 primitive the iPhone side uses.
    #[test]
    fn chacha20poly1305_rfc8439_vector() {
        let key = h("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f");
        let nonce = h("070000004041424344454647");
        let aad = h("50515253c0c1c2c3c4c5c6c7");
        let pt = b"Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";
        let c = ChaCha20Poly1305::new_from_slice(&key).unwrap().encrypt(nonce.as_slice().into(), Payload { msg: pt, aad: &aad }).unwrap();
        assert_eq!(c[..16].to_vec(), h("d31a8d34648e60db7b86afbc53ef7ec2"));
        assert_eq!(c[c.len() - 16..].to_vec(), h("1ae10b594f09e26a7e902ecbd0600691"));
    }

    /// HKDF-SHA512 labels: values computed independently with Python `cryptography` (no published vector
    /// exists for these labels; this pins cross-implementation agreement only).
    #[test]
    fn hkdf_labels_cross_checked() {
        let ikm: Vec<u8> = (0..32).collect();
        let (o, i) = stream_keys(&ikm, 20015998341291);
        assert_eq!(o.to_vec(), h("e2eb46ff1450f5fa62159a930810b4ddf20c1a3d2054e78971da1b116343a0e1"));
        assert_eq!(i.to_vec(), h("f50a80c5fabab5265298bf8c75774acba84d9e5c0bbf7d38349b5d5114c6b3ab"));
        let (r, w) = event_keys(&ikm);
        assert_eq!(r.to_vec(), h("77c905af437e45acea18c03d6d5b7791fa9b9da65f3d4d63de8ce7ab3ea3fa5a"));
        assert_eq!(w.to_vec(), h("24ee7bb1f775cc08cc23e25bee48afa439250299bc76549e80c0b54d9cc60b61"));
    }

    #[test]
    fn screen_open_counts_frames_and_rejects_wrong_header() {
        let key = [9u8; 32];
        let mut phone = PhoneScreen::new(&key);
        let mut car = PhoneScreen::new(&key);
        let hdr = [1u8; 128];
        let s0 = phone.seal(&hdr, b"frame zero");
        let s1 = phone.seal(&hdr, b"frame one");
        assert_eq!(car.open(&hdr, &s0).unwrap(), b"frame zero");
        let mut other = hdr;
        other[0] ^= 1;
        assert!(car.open(&other, &s1).is_none(), "header is authenticated");
        assert_eq!(car.open(&hdr, &s1).unwrap(), b"frame one");
        assert_eq!(car.frames(), 2);
    }

    #[test]
    fn audio_round_trip_and_layout() {
        let key = [7u8; 32];
        let rtp = [&[0x80u8, 0x60, 0, 1, 0, 0, 4, 0, 0x11, 0x22, 0x33, 0x44][..], b"pcm samples"].concat();
        let sealed = seal_audio(&key, &rtp, 5).unwrap();
        assert_eq!(&sealed[..12], &rtp[..12]);
        assert_eq!(&sealed[sealed.len() - 8..], &5u64.to_le_bytes());
        assert_eq!(sealed.len(), rtp.len() + AUDIO_OVERHEAD);
        assert_eq!(open_audio(&key, &sealed).unwrap(), rtp);
        let mut bad = sealed.clone();
        bad[5] ^= 1; // the timestamp is in the AAD
        assert!(open_audio(&key, &bad).is_none());
    }

    #[test]
    fn framed_events_split_and_direction() {
        let ikm = [4u8; 32];
        let mut car = Framed::events_car(&ikm);
        let (r, w) = event_keys(&ikm);
        let mut phone = Framed::new(&w, &r);
        let msg = vec![b'e'; 1500];
        let mut wire = car.encrypt(&msg);
        assert_eq!(wire.len(), 1500 + 2 * 18);
        assert_eq!(phone.decrypt(&mut wire).unwrap(), msg);
        let mut back = phone.encrypt(b"RTSP/1.0 200 OK\r\n\r\n");
        assert_eq!(car.decrypt(&mut back).unwrap(), b"RTSP/1.0 200 OK\r\n\r\n");
    }
}
