//! Binary property lists for the translator: a small reader, and a writer that reuses `airplay::encode`.
//! Only the object types AirPlay control messages use (dict, array, string, integer, real, bool, data,
//! UID is read as an integer). Written from Apple's published bplist00 layout (CFBinaryPList.c format
//! comment; the same layout `airplay.rs` writes).

use crate::airplay::{encode as encode_v, V};

#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Dict(Vec<(String, Value)>),
    Array(Vec<Value>),
    String(String),
    Int(i64),
    Real(f64),
    Bool(bool),
    Data(Vec<u8>),
}

impl Value {
    pub fn get(&self, key: &str) -> Option<&Value> {
        match self {
            Value::Dict(d) => d.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
    /// Set (replace or append) a dictionary key. No-op on non-dicts.
    pub fn set(&mut self, key: &str, v: Value) {
        if let Value::Dict(d) = self {
            match d.iter_mut().find(|(k, _)| k == key) {
                Some(slot) => slot.1 = v,
                None => d.push((key.to_string(), v)),
            }
        }
    }
    pub fn remove(&mut self, key: &str) -> Option<Value> {
        if let Value::Dict(d) = self {
            if let Some(i) = d.iter().position(|(k, _)| k == key) {
                return Some(d.remove(i).1);
            }
        }
        None
    }
    pub fn int(&self) -> Option<i64> {
        match self {
            Value::Int(i) => Some(*i),
            Value::Real(f) => Some(*f as i64),
            Value::Bool(b) => Some(*b as i64),
            _ => None,
        }
    }
    pub fn str(&self) -> Option<&str> {
        match self {
            Value::String(s) => Some(s),
            _ => None,
        }
    }
    pub fn array(&self) -> Option<&Vec<Value>> {
        match self {
            Value::Array(a) => Some(a),
            _ => None,
        }
    }
    pub fn dict(items: Vec<(&str, Value)>) -> Value {
        Value::Dict(items.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
    }

    fn to_v(&self) -> V {
        match self {
            Value::Dict(d) => V::Dict(d.iter().map(|(k, v)| (k.clone(), v.to_v())).collect()),
            Value::Array(a) => V::Arr(a.iter().map(|x| x.to_v()).collect()),
            Value::String(s) => V::Str(s.clone()),
            Value::Int(i) => V::Int(*i),
            Value::Real(f) => V::Real(*f),
            Value::Bool(b) => V::Bool(*b),
            Value::Data(d) => V::Data(d.clone()),
        }
    }

    /// Short one-line description for logs (keys and scalar values, data as length).
    pub fn brief(&self) -> String {
        match self {
            Value::Dict(d) => format!("{{{}}}", d.iter().map(|(k, v)| format!("{k}: {}", v.brief())).collect::<Vec<_>>().join(", ")),
            Value::Array(a) => format!("[{}]", a.iter().map(|v| v.brief()).collect::<Vec<_>>().join(", ")),
            Value::String(s) => format!("{s:?}"),
            Value::Int(i) => i.to_string(),
            Value::Real(f) => format!("{f}"),
            Value::Bool(b) => b.to_string(),
            Value::Data(d) => format!("<{} bytes>", d.len()),
        }
    }
}

pub fn encode(v: &Value) -> Vec<u8> {
    encode_v(&v.to_v())
}

struct R<'a> {
    b: &'a [u8],
    offsets: Vec<usize>,
    rs: usize,
}

fn be(b: &[u8]) -> u64 {
    b.iter().fold(0u64, |a, x| (a << 8) | *x as u64)
}

impl R<'_> {
    /// Length of an object whose low nibble is `n`; returns (length, offset after the length).
    fn len(&self, at: usize, n: u8) -> Option<(usize, usize)> {
        if n != 0x0f {
            return Some((n as usize, at + 1));
        }
        let m = *self.b.get(at + 1)?;
        if m >> 4 != 1 {
            return None;
        }
        let w = 1usize << (m & 0x0f);
        let v = be(self.b.get(at + 2..at + 2 + w)?);
        Some((usize::try_from(v).ok()?, at + 2 + w))
    }

    fn obj(&self, idx: usize, depth: usize) -> Option<Value> {
        if depth > 32 {
            return None;
        }
        let at = *self.offsets.get(idx)?;
        let m = *self.b.get(at)?;
        let (kind, n) = (m >> 4, m & 0x0f);
        Some(match kind {
            0x0 => match n {
                0x8 => Value::Bool(false),
                0x9 => Value::Bool(true),
                _ => Value::Int(0),
            },
            0x1 => {
                let w = 1usize << n;
                let v = self.b.get(at + 1..at + 1 + w)?;
                Value::Int(if w == 16 { be(&v[8..]) as i64 } else { be(v) as i64 })
            }
            0x2 => {
                let w = 1usize << n;
                let v = self.b.get(at + 1..at + 1 + w)?;
                Value::Real(match w {
                    4 => f32::from_bits(be(v) as u32) as f64,
                    8 => f64::from_bits(be(v)),
                    _ => return None,
                })
            }
            0x3 => Value::Real(f64::from_bits(be(self.b.get(at + 1..at + 9)?))),
            0x4 => {
                let (l, s) = self.len(at, n)?;
                Value::Data(self.b.get(s..s.checked_add(l)?)?.to_vec())
            }
            0x5 => {
                let (l, s) = self.len(at, n)?;
                Value::String(String::from_utf8_lossy(self.b.get(s..s.checked_add(l)?)?).to_string())
            }
            0x6 => {
                let (l, s) = self.len(at, n)?;
                let raw = self.b.get(s..s.checked_add(l.checked_mul(2)?)?)?;
                let u: Vec<u16> = raw.chunks(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
                Value::String(String::from_utf16_lossy(&u))
            }
            0x8 => Value::Int(be(self.b.get(at + 1..at + 2 + n as usize)?) as i64),
            0xa => {
                let (l, s) = self.len(at, n)?;
                let mut a = Vec::with_capacity(l.min(1024));
                for i in 0..l {
                    let r = be(self.b.get(s + i * self.rs..s + (i + 1) * self.rs)?) as usize;
                    a.push(self.obj(r, depth + 1)?);
                }
                Value::Array(a)
            }
            0xd => {
                let (l, s) = self.len(at, n)?;
                let mut d = Vec::with_capacity(l.min(1024));
                for i in 0..l {
                    let kr = be(self.b.get(s + i * self.rs..s + (i + 1) * self.rs)?) as usize;
                    let vr = be(self.b.get(s + (l + i) * self.rs..s + (l + i + 1) * self.rs)?) as usize;
                    let k = match self.obj(kr, depth + 1)? {
                        Value::String(k) => k,
                        _ => return None,
                    };
                    d.push((k, self.obj(vr, depth + 1)?));
                }
                Value::Dict(d)
            }
            _ => return None,
        })
    }
}

/// Parse a `bplist00` document. None on anything malformed (never panics on hostile input).
pub fn decode(b: &[u8]) -> Option<Value> {
    if b.len() < 8 + 32 || &b[..6] != b"bplist" {
        return None;
    }
    let t = &b[b.len() - 32..];
    let (os, rs) = (t[6] as usize, t[7] as usize);
    let n = usize::try_from(be(&t[8..16])).ok()?;
    let top = usize::try_from(be(&t[16..24])).ok()?;
    let table = usize::try_from(be(&t[24..32])).ok()?;
    if os == 0 || os > 8 || rs == 0 || rs > 8 || n > b.len() {
        return None;
    }
    let mut offsets = Vec::with_capacity(n);
    for i in 0..n {
        offsets.push(be(b.get(table + i * os..table + (i + 1) * os)?) as usize);
    }
    R { b, offsets, rs }.obj(top, 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_nested() {
        let v = Value::dict(vec![
            ("type", Value::String("changeModes".into())),
            ("n", Value::Int(20015998341291)),
            ("neg", Value::Int(-5)),
            ("sr", Value::Real(44100.0)),
            ("ok", Value::Bool(true)),
            ("d", Value::Data(vec![1, 2, 3])),
            ("u", Value::String("Grüße".into())),
            ("streams", Value::Array(vec![Value::dict(vec![("type", Value::Int(110))]), Value::Int(300)])),
        ]);
        assert_eq!(decode(&encode(&v)).unwrap(), v);
    }

    #[test]
    fn many_objects_use_wide_refs() {
        let a: Vec<Value> = (0..400).map(|i| Value::String(format!("s{i}"))).collect();
        let v = Value::dict(vec![("a", Value::Array(a.clone()))]);
        assert_eq!(decode(&encode(&v)).unwrap().get("a").unwrap().array().unwrap(), &a);
    }

    #[test]
    fn rejects_garbage() {
        assert!(decode(b"").is_none());
        assert!(decode(&[0u8; 64]).is_none());
        let mut b = encode(&Value::dict(vec![("a", Value::Int(1))]));
        let l = b.len();
        b[l - 9] = 0xff; // table offset out of range
        assert!(decode(&b).is_none());
    }
}
