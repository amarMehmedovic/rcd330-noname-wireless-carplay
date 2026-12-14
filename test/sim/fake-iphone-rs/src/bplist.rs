//! Binary property lists (bplist00), written here from Apple's published layout (the format comment in
//! CFBinaryPList.c), separately from wcpd's `translate/plist.rs`. Only what AirPlay control messages use.
//! The writer sizes integers the way Python's plistlib does (1/2/4/8 bytes, negatives as 8).

#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Dict(Vec<(String, Value)>),
    Array(Vec<Value>),
    Str(String),
    Int(i64),
    Real(f64),
    Bool(bool),
    Data(Vec<u8>),
    Null,
}

impl Value {
    pub fn get(&self, k: &str) -> Option<&Value> {
        match self {
            Value::Dict(d) => d.iter().find(|(x, _)| x == k).map(|(_, v)| v),
            _ => None,
        }
    }
    pub fn int(&self) -> Option<i64> {
        match self {
            Value::Int(i) => Some(*i),
            _ => None,
        }
    }
    pub fn str(&self) -> Option<&str> {
        match self {
            Value::Str(s) => Some(s),
            _ => None,
        }
    }
    pub fn array(&self) -> Option<&[Value]> {
        match self {
            Value::Array(a) => Some(a),
            _ => None,
        }
    }
    pub fn keys(&self) -> Vec<String> {
        match self {
            Value::Dict(d) => d.iter().map(|(k, _)| k.clone()).collect(),
            _ => vec![],
        }
    }
    /// A dictionary from (key, value) pairs; keys are sorted, as plistlib writes them.
    pub fn dict(mut kv: Vec<(&str, Value)>) -> Value {
        kv.sort_by(|a, b| a.0.cmp(b.0));
        Value::Dict(kv.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
    }
    pub fn s(t: &str) -> Value {
        Value::Str(t.to_string())
    }
    /// JSON text of this value (data as a hex string), for the result file.
    pub fn json(&self) -> String {
        match self {
            Value::Dict(d) => format!("{{{}}}", d.iter().map(|(k, v)| format!("{}: {}", json_str(k), v.json())).collect::<Vec<_>>().join(", ")),
            Value::Array(a) => format!("[{}]", a.iter().map(Value::json).collect::<Vec<_>>().join(", ")),
            Value::Str(s) => json_str(s),
            Value::Int(i) => i.to_string(),
            Value::Real(f) if f.is_finite() => format!("{f:?}"),
            Value::Real(_) => "null".into(),
            Value::Bool(b) => b.to_string(),
            Value::Data(b) => json_str(&hex(b)),
            Value::Null => "null".into(),
        }
    }
    /// Short text for log lines.
    pub fn brief(&self) -> String {
        match self {
            Value::Dict(d) => format!("{{{}}}", d.iter().map(|(k, v)| format!("{k}: {}", v.brief())).collect::<Vec<_>>().join(", ")),
            Value::Array(a) => format!("[{}]", a.iter().map(Value::brief).collect::<Vec<_>>().join(", ")),
            Value::Str(s) => format!("{s:?}"),
            Value::Data(b) if b.len() > 16 => format!("<{} bytes>", b.len()),
            Value::Data(b) => format!("<{}>", hex(b)),
            v => v.json(),
        }
    }
}

pub fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

pub fn json_str(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

// ---------- writer ----------

struct W {
    objs: Vec<Vec<u8>>,
}

fn marker(kind: u8, n: usize) -> Vec<u8> {
    if n < 15 {
        vec![kind | n as u8]
    } else {
        let mut o = vec![kind | 0x0f];
        o.extend(int_obj(n as i64));
        o
    }
}

fn int_obj(i: i64) -> Vec<u8> {
    if i < 0 {
        let mut o = vec![0x13];
        o.extend_from_slice(&i.to_be_bytes());
        o
    } else if i < 1 << 8 {
        vec![0x10, i as u8]
    } else if i < 1 << 16 {
        let mut o = vec![0x11];
        o.extend_from_slice(&(i as u16).to_be_bytes());
        o
    } else if i < 1 << 32 {
        let mut o = vec![0x12];
        o.extend_from_slice(&(i as u32).to_be_bytes());
        o
    } else {
        let mut o = vec![0x13];
        o.extend_from_slice(&i.to_be_bytes());
        o
    }
}

fn count(v: &Value) -> usize {
    match v {
        Value::Dict(d) => 1 + d.iter().map(|(_, x)| 1 + count(x)).sum::<usize>(),
        Value::Array(a) => 1 + a.iter().map(count).sum::<usize>(),
        _ => 1,
    }
}

impl W {
    /// Adds `v` (and its children) and returns its object index. `rs` = size of an object reference.
    fn add(&mut self, v: &Value, rs: usize) -> usize {
        let me = self.objs.len();
        self.objs.push(Vec::new());
        let r = |i: usize| -> Vec<u8> { (i as u64).to_be_bytes()[8 - rs..].to_vec() };
        let body = match v {
            Value::Null => vec![0x00],
            Value::Bool(b) => vec![if *b { 0x09 } else { 0x08 }],
            Value::Int(i) => int_obj(*i),
            Value::Real(f) => {
                let mut o = vec![0x23];
                o.extend_from_slice(&f.to_be_bytes());
                o
            }
            Value::Data(b) => {
                let mut o = marker(0x40, b.len());
                o.extend_from_slice(b);
                o
            }
            Value::Str(s) if s.is_ascii() => {
                let mut o = marker(0x50, s.len());
                o.extend_from_slice(s.as_bytes());
                o
            }
            Value::Str(s) => {
                let u: Vec<u16> = s.encode_utf16().collect();
                let mut o = marker(0x60, u.len());
                for c in u {
                    o.extend_from_slice(&c.to_be_bytes());
                }
                o
            }
            Value::Array(a) => {
                let refs: Vec<usize> = a.iter().map(|x| self.add(x, rs)).collect();
                let mut o = marker(0xa0, a.len());
                for i in refs {
                    o.extend(r(i));
                }
                o
            }
            Value::Dict(d) => {
                let ks: Vec<usize> = d.iter().map(|(k, _)| self.add(&Value::Str(k.clone()), rs)).collect();
                let vs: Vec<usize> = d.iter().map(|(_, x)| self.add(x, rs)).collect();
                let mut o = marker(0xd0, d.len());
                for i in ks.into_iter().chain(vs) {
                    o.extend(r(i));
                }
                o
            }
        };
        self.objs[me] = body;
        me
    }
}

pub fn encode(v: &Value) -> Vec<u8> {
    let n = count(v);
    let rs = if n < 256 { 1 } else { 2 };
    let mut w = W { objs: Vec::new() };
    w.add(v, rs);
    let mut out = b"bplist00".to_vec();
    let mut offs = Vec::new();
    for o in &w.objs {
        offs.push(out.len());
        out.extend_from_slice(o);
    }
    let table = out.len();
    let os = if table < 1 << 8 { 1 } else if table < 1 << 16 { 2 } else { 4 };
    for o in offs {
        out.extend_from_slice(&(o as u64).to_be_bytes()[8 - os..]);
    }
    out.extend_from_slice(&[0; 6]);
    out.push(os as u8);
    out.push(rs as u8);
    out.extend_from_slice(&(w.objs.len() as u64).to_be_bytes());
    out.extend_from_slice(&0u64.to_be_bytes());
    out.extend_from_slice(&(table as u64).to_be_bytes());
    out
}

// ---------- reader ----------

fn be(b: &[u8]) -> u64 {
    b.iter().fold(0u64, |a, x| (a << 8) | *x as u64)
}

struct R<'a> {
    b: &'a [u8],
    offs: Vec<usize>,
    rs: usize,
}

impl R<'_> {
    fn len_at(&self, p: usize, low: u8) -> Option<(usize, usize)> {
        if low != 0x0f {
            return Some((low as usize, p + 1));
        }
        let m = *self.b.get(p + 1)?;
        if m & 0xf0 != 0x10 {
            return None;
        }
        let n = 1usize << (m & 0x0f);
        Some((be(self.b.get(p + 2..p + 2 + n)?) as usize, p + 2 + n))
    }
    fn obj(&self, i: usize, depth: usize) -> Option<Value> {
        if depth > 32 {
            return None;
        }
        let p = *self.offs.get(i)?;
        let m = *self.b.get(p)?;
        let (hi, lo) = (m >> 4, m & 0x0f);
        Some(match hi {
            0x0 => match lo {
                0x8 => Value::Bool(false),
                0x9 => Value::Bool(true),
                _ => Value::Null,
            },
            0x1 => {
                let n = 1usize << lo;
                let raw = self.b.get(p + 1..p + 1 + n)?;
                let raw = if n > 8 { &raw[n - 8..] } else { raw };
                let v = be(raw);
                Value::Int(if n == 8 { v as i64 } else { v as i64 })
            }
            0x2 => match lo {
                2 => Value::Real(f32::from_be_bytes(self.b.get(p + 1..p + 5)?.try_into().ok()?) as f64),
                3 => Value::Real(f64::from_be_bytes(self.b.get(p + 1..p + 9)?.try_into().ok()?)),
                _ => return None,
            },
            0x3 => Value::Real(f64::from_be_bytes(self.b.get(p + 1..p + 9)?.try_into().ok()?)),
            0x4 => {
                let (n, s) = self.len_at(p, lo)?;
                Value::Data(self.b.get(s..s + n)?.to_vec())
            }
            0x5 => {
                let (n, s) = self.len_at(p, lo)?;
                Value::Str(self.b.get(s..s + n)?.iter().map(|c| *c as char).collect())
            }
            0x6 => {
                let (n, s) = self.len_at(p, lo)?;
                let u: Vec<u16> = self.b.get(s..s + 2 * n)?.chunks(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
                Value::Str(String::from_utf16_lossy(&u))
            }
            0x8 => Value::Int(be(self.b.get(p + 1..p + 2 + lo as usize)?) as i64),
            0xa | 0xc => {
                let (n, s) = self.len_at(p, lo)?;
                let mut a = Vec::new();
                for k in 0..n {
                    a.push(self.obj(be(self.b.get(s + k * self.rs..s + (k + 1) * self.rs)?) as usize, depth + 1)?);
                }
                Value::Array(a)
            }
            0xd => {
                let (n, s) = self.len_at(p, lo)?;
                let mut d = Vec::new();
                for k in 0..n {
                    let kr = be(self.b.get(s + k * self.rs..s + (k + 1) * self.rs)?) as usize;
                    let vr = be(self.b.get(s + (n + k) * self.rs..s + (n + k + 1) * self.rs)?) as usize;
                    let key = match self.obj(kr, depth + 1)? {
                        Value::Str(k) => k,
                        _ => return None,
                    };
                    d.push((key, self.obj(vr, depth + 1)?));
                }
                Value::Dict(d)
            }
            _ => return None,
        })
    }
}

pub fn decode(b: &[u8]) -> Option<Value> {
    if b.len() < 40 || &b[..8] != b"bplist00" {
        return None;
    }
    let t = &b[b.len() - 32..];
    let (os, rs) = (t[6] as usize, t[7] as usize);
    let (n, top, table) = (be(&t[8..16]) as usize, be(&t[16..24]) as usize, be(&t[24..32]) as usize);
    if os == 0 || rs == 0 || os > 8 || rs > 8 || n > b.len() {
        return None;
    }
    let mut offs = Vec::with_capacity(n);
    for k in 0..n {
        offs.push(be(b.get(table + k * os..table + (k + 1) * os)?) as usize);
    }
    R { b, offs, rs }.obj(top, 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        let v = Value::dict(vec![
            ("type", Value::s("modesChanged")),
            ("n", Value::Int(4234567890123)),
            ("neg", Value::Int(-5)),
            ("b", Value::Bool(true)),
            ("d", Value::Data(vec![1, 2, 3])),
            ("u", Value::s("Grüße")),
            ("a", Value::Array((0..40).map(Value::Int).collect())),
            ("long", Value::s(&"x".repeat(300))),
        ]);
        assert_eq!(decode(&encode(&v)).unwrap(), v);
    }

    /// Python: plistlib.dumps({'streams': [{'type': 110, 'dataPort': 40001}]}, fmt=plistlib.FMT_BINARY)
    #[test]
    fn reads_plistlib_output() {
        let b = [
            0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30, 0xd1, 0x01, 0x02, 0x57, 0x73, 0x74, 0x72, 0x65, 0x61, 0x6d, 0x73, 0xa1, 0x03, 0xd2, 0x04, 0x05, 0x06, 0x07, 0x58, 0x64, 0x61, 0x74, 0x61, 0x50, 0x6f, 0x72, 0x74, 0x54, 0x74, 0x79, 0x70, 0x65, 0x11, 0x9c, 0x41, 0x10, 0x6e, 0x08, 0x0b, 0x13, 0x15, 0x1a, 0x23, 0x28, 0x2b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x2d,
        ];
        let v = decode(&b).unwrap();
        let s = &v.get("streams").unwrap().array().unwrap()[0];
        assert_eq!(s.get("type").unwrap().int(), Some(110));
        assert_eq!(s.get("dataPort").unwrap().int(), Some(40001));
    }
}
