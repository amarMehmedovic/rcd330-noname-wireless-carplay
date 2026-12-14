//! The controller (iPhone) side of the pairing and channel crypto, written from the Python fake
//! (test/sim/fake_wireless_iphone.py), not from wcpd's hap.rs. Same crates as wcpd (RustCrypto, dalek).
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::ChaCha20Poly1305;
use hkdf::Hkdf;
use sha2::{Digest, Sha256, Sha512};
use std::io::Read;

pub fn random<const N: usize>() -> [u8; N] {
    let mut b = [0u8; N];
    std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).expect("/dev/urandom");
    b
}

/// HKDF-SHA512, 32 bytes.
pub fn hkdf(ikm: &[u8], salt: &str, info: &str) -> [u8; 32] {
    let mut o = [0u8; 32];
    Hkdf::<Sha512>::new(Some(salt.as_bytes()), ikm).expand(info.as_bytes(), &mut o).unwrap();
    o
}

pub fn sha512(parts: &[&[u8]]) -> [u8; 64] {
    let mut h = Sha512::new();
    for p in parts {
        h.update(p);
    }
    h.finalize().into()
}

pub fn sha256_hex(b: &[u8]) -> String {
    crate::bplist::hex(&Sha256::digest(b))
}

/// 4 zero bytes + 64-bit little-endian counter.
pub fn cnonce(c: u64) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[4..].copy_from_slice(&c.to_le_bytes());
    n
}

/// A label right-aligned in 12 bytes ("PS-Msg05" -> 4 zero bytes + label).
pub fn lnonce(label: &str) -> [u8; 12] {
    let mut n = [0u8; 12];
    let l = label.as_bytes();
    n[12 - l.len()..].copy_from_slice(l);
    n
}

pub fn seal(key: &[u8; 32], nonce: &[u8; 12], msg: &[u8], aad: &[u8]) -> Vec<u8> {
    ChaCha20Poly1305::new_from_slice(key).unwrap().encrypt(nonce.into(), Payload { msg, aad }).unwrap()
}

pub fn open(key: &[u8; 32], nonce: &[u8; 12], ct: &[u8], aad: &[u8]) -> Option<Vec<u8>> {
    ChaCha20Poly1305::new_from_slice(key).unwrap().decrypt(nonce.into(), Payload { msg: ct, aad }).ok()
}

pub fn tlv(items: &[(u8, &[u8])]) -> Vec<u8> {
    let mut o = Vec::new();
    for (t, v) in items {
        if v.is_empty() {
            o.extend_from_slice(&[*t, 0]);
        }
        for c in v.chunks(255) {
            o.push(*t);
            o.push(c.len() as u8);
            o.extend_from_slice(c);
        }
    }
    o
}

/// TLV8 reader; a 255-byte item followed by the same type continues it.
pub fn untlv(b: &[u8]) -> Vec<(u8, Vec<u8>)> {
    let mut d: Vec<(u8, Vec<u8>)> = Vec::new();
    let (mut i, mut last) = (0usize, None::<u8>);
    while i + 2 <= b.len() {
        let (t, n) = (b[i], b[i + 1] as usize);
        let v = &b[i + 2..(i + 2 + n).min(b.len())];
        match d.iter_mut().find(|(k, _)| *k == t) {
            Some(slot) if last == Some(t) => slot.1.extend_from_slice(v),
            Some(slot) => slot.1 = v.to_vec(),
            None => d.push((t, v.to_vec())),
        }
        last = if n == 255 { Some(t) } else { None };
        i += 2 + n;
    }
    d
}

pub fn tget(d: &[(u8, Vec<u8>)], t: u8) -> Option<&[u8]> {
    d.iter().find(|(k, _)| *k == t).map(|(_, v)| v.as_slice())
}

/// The test pattern of the Python fake: SHA-256(tag + "-" + i) for i = 0, 1, ... cut to `n` bytes.
pub fn pattern(tag: &str, n: usize) -> Vec<u8> {
    let mut o = Vec::new();
    let mut i = 0;
    while o.len() < n {
        o.extend_from_slice(&Sha256::digest(format!("{tag}-{i}").as_bytes()));
        i += 1;
    }
    o.truncate(n);
    o
}

/// `[len u16 LE][ciphertext][tag16]` frames (AAD = the length), at most 1024 plaintext bytes each, one
/// counter per direction: the control and event channels.
pub struct Framed {
    r: [u8; 32],
    w: [u8; 32],
    rn: u64,
    wn: u64,
    buf: Vec<u8>,
}

impl Framed {
    pub fn new(read_key: [u8; 32], write_key: [u8; 32]) -> Framed {
        Framed { r: read_key, w: write_key, rn: 0, wn: 0, buf: Vec::new() }
    }
    pub fn seal(&mut self, data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        for c in data.chunks(1024) {
            let aad = (c.len() as u16).to_le_bytes();
            out.extend_from_slice(&aad);
            out.extend(seal(&self.w, &cnonce(self.wn), c, &aad));
            self.wn += 1;
        }
        out
    }
    /// Adds received bytes; returns the plaintext of every complete frame, or None if one does not open.
    pub fn open(&mut self, more: &[u8]) -> Option<Vec<u8>> {
        self.buf.extend_from_slice(more);
        let mut out = Vec::new();
        while self.buf.len() >= 2 {
            let n = u16::from_le_bytes([self.buf[0], self.buf[1]]) as usize;
            if self.buf.len() < 2 + n + 16 {
                break;
            }
            let p = open(&self.r, &cnonce(self.rn), &self.buf[2..2 + n + 16], &self.buf[..2])?;
            out.extend(p);
            self.rn += 1;
            self.buf.drain(..2 + n + 16);
        }
        Some(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tlv_round_trip_with_long_items() {
        let long = vec![7u8; 600];
        let b = tlv(&[(6, &[1]), (3, &long), (0, &[])]);
        let d = untlv(&b);
        assert_eq!(tget(&d, 6), Some(&[1u8][..]));
        assert_eq!(tget(&d, 3).unwrap().len(), 600);
        assert_eq!(tget(&d, 0), Some(&[][..]));
    }

    /// Python: hashlib.sha256(b'avcC-0').digest() + hashlib.sha256(b'avcC-1').digest(), first 40 bytes.
    #[test]
    fn pattern_like_python() {
        let p = pattern("avcC", 40);
        let mut want = Sha256::digest(b"avcC-0").to_vec();
        want.extend_from_slice(&Sha256::digest(b"avcC-1"));
        assert_eq!(p, want[..40]);
    }

    #[test]
    fn framed_both_ways() {
        let (a, b) = ([1u8; 32], [2u8; 32]);
        let mut x = Framed::new(a, b);
        let mut y = Framed::new(b, a);
        let msg = vec![9u8; 3000];
        let wire = x.seal(&msg);
        assert_eq!(y.open(&wire[..100]).unwrap(), Vec::<u8>::new());
        assert_eq!(y.open(&wire[100..]).unwrap(), msg);
        assert!(y.open(&x.seal(b"hi")[..]).is_some());
        let mut bad = x.seal(b"hi");
        bad[3] ^= 1;
        assert!(y.open(&bad).is_none());
    }

    #[test]
    fn label_nonce() {
        assert_eq!(&lnonce("PS-Msg05"), b"\0\0\0\0PS-Msg05");
    }
}
