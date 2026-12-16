//! What the listen test (probe.rs) tells the iPhone about itself: the `_airplay._tcp` TXT record, the
//! `GET /info` reply and the source version handed over in the Bluetooth start message (0x4301).
//!
//! The `features` value decides which pairing the iPhone attempts. Bit names (openairplay
//! airplay-spec "features"; Apple's CarPlay SDK names as quoted in lvalen91/carplayd
//! `vendor/ncm_carplayd/receiver/src/bin/rx_connect.rs` and `.../receiver_core/crates/receiver/src/info.rs`):
//!   7 Screen, 9 Audio, 11 AudioRedundant, 18 AudioFormat1 (PCM), 22 (audio unencrypted),
//!   26 (CarPlay SDK: audio AES MFi-SAPv1), 30 RAOP / unified Bonjour,
//!   32 IsCarPlay ("Car"), 37 CarPlayControl, 38 SupportsCoreUtilsPairingAndEncryption ("HKPairingAndEncrypt"),
//!   46 SupportsHKPairingAndAccessControl, 47 (unnamed, set with 46), 48 SupportsTransientPairing.
//!
//! Presets (the SD card file `wcp-airplay.txt` picks one; see `parse`):
//!   carplay (default) 0x44440B80,0x61  The value a real wireless CarPlay head unit advertises: the
//!                     Carlinkit CPC200-CCPA's live Bonjour value, which carplayd's receiver used for a
//!                     working CarPlay session (rx_connect.rs, info.rs; they cite Apple's SDK
//!                     AirPlayReceiverServer.c building Car + CarPlayControl + HKPairingAndEncrypt). Its low
//!                     word equals this radio's own 210.81 value (0x1_44440B80, docs/design/phase3-airplay-server.md);
//!                     the high word adds 37 and 38 to the radio's bit 32. No bit 46/47/48: no source shows a
//!                     car setting them. flags 0x4 and protovers 1.0 as the CCPA; srcvers 280.33.11 (Desay's
//!                     CarPlay software, which has HomeKit pairing), model RCD330 as before.
//!   carplay-hk        0x44440B80,0x1C061  carplay plus 46/47/48 (the AirPlay 2 HomeKit / transient pairing
//!                     bits that made a real iPhone pair with test/airplay-pair-test). A guess for a car.
//!   carplay-old       0x5A7FFFF7,0x1E  WCPTEST5/6's value (no bit 32, 37, 38 or 46/48), same TXT keys as then.
//!   appletv           0x405C4A80,0x1C340  test/airplay-pair-test's hk-mirror profile, proven with a real
//!                     iPhone on 13 Dec 2026 (transient pair-setup M1-M4, encrypted channel): flags 0x4,
//!                     model AppleTV3,2, srcvers 366.0, protovers 1.1, acl, rsf, gid, gcgl, pi, pk, vv.
//!                     Only `_airplay._tcp` is announced here (that test also announced `_raop._tcp`).
//! The Desay radio's own TXT record is not known (mofman's docs do not give it).

use std::fmt::Write as _;

#[derive(Clone, Debug, PartialEq)]
pub struct Profile {
    pub preset: String,
    pub features: (u32, u32),
    pub flags: u32,
    pub model: String,
    pub srcvers: String,
    /// `protovers` TXT key; empty = left out (carplay-old).
    pub protovers: String,
    /// The extra AirPlay 2 keys of the appletv profile (acl, rsf, gid, gcgl).
    pub airplay2_keys: bool,
    /// Advertise `pi` (carplay-old did not).
    pub with_pi: bool,
}

pub const DEFAULT: &str = "carplay";
pub const PRESETS: [&str; 4] = ["carplay", "carplay-hk", "carplay-old", "appletv"];

pub fn preset(name: &str) -> Option<Profile> {
    let p = |features, model: &str, srcvers: &str, protovers: &str, airplay2_keys, with_pi| Profile {
        preset: name.to_string(),
        features,
        flags: 0x4,
        model: model.into(),
        srcvers: srcvers.into(),
        protovers: protovers.into(),
        airplay2_keys,
        with_pi,
    };
    Some(match name {
        "carplay" => p((0x4444_0B80, 0x61), "RCD330", "280.33.11", "1.0", false, true),
        "carplay-hk" => p((0x4444_0B80, 0x1_C061), "RCD330", "280.33.11", "1.0", false, true),
        "carplay-old" => p((0x5A7F_FFF7, 0x1E), "RCD330", "280.33.11", "", false, false),
        "appletv" => p((0x405C_4A80, 0x1_C340), "AppleTV3,2", "366.0", "1.1", true, true),
        _ => return None,
    })
}

pub fn parse_u32(s: &str) -> Option<u32> {
    let s = s.trim();
    match s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        Some(h) if !h.is_empty() && h.len() <= 8 => u32::from_str_radix(h, 16).ok(),
        Some(_) => None,
        None if !s.is_empty() && s.len() <= 10 => s.parse().ok(),
        None => None,
    }
}

/// `0xLOW` or `0xLOW,0xHIGH`, as in the TXT record.
pub fn parse_features(s: &str) -> Option<(u32, u32)> {
    let mut it = s.split(',');
    let lo = parse_u32(it.next()?)?;
    let hi = match it.next() {
        Some(h) => parse_u32(h)?,
        None => 0,
    };
    if it.next().is_some() {
        return None;
    }
    Some((lo, hi))
}

fn ok_text(s: &str, max: usize, extra: &str) -> bool {
    !s.is_empty() && s.len() <= max && s.bytes().all(|c| c.is_ascii_alphanumeric() || extra.as_bytes().contains(&c))
}

/// The card file (or `WCP_AIRPLAY`): a preset name on a line of its own (or `preset=NAME`), optionally
/// followed by `features=0xLOW,0xHIGH`, `flags=0x4`, `model=...`, `srcvers=...` lines that change single
/// values. Blank lines and lines starting with `#` are ignored; Windows line ends are fine. Anything not
/// understood is reported in `notes` and ignored; an unknown preset falls back to the default.
pub fn parse(text: &str, notes: &mut Vec<String>) -> Profile {
    let mut name: Option<String> = None;
    let mut over: Vec<(String, String)> = Vec::new();
    for raw in text.lines().take(50) {
        let l = raw.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
        if l.is_empty() || l.starts_with('#') {
            continue;
        }
        let (k, v) = match l.split_once('=') {
            Some((k, v)) => (k.trim().to_ascii_lowercase(), v.trim().to_string()),
            None => ("preset".to_string(), l.to_string()),
        };
        if k == "preset" {
            if name.is_some() {
                notes.push(format!("second preset line ignored: {}", clip(l)));
            } else {
                name = Some(v.to_ascii_lowercase());
            }
        } else {
            over.push((k, v));
        }
    }
    let mut p = match name.as_deref() {
        None => preset(DEFAULT).unwrap(),
        Some(n) => preset(n).unwrap_or_else(|| {
            notes.push(format!("unknown preset {:?}, using {DEFAULT} (known: {})", clip(n), PRESETS.join(", ")));
            preset(DEFAULT).unwrap()
        }),
    };
    let mut changed = Vec::new();
    for (k, v) in over {
        let good = match k.as_str() {
            "features" => parse_features(&v).map(|f| p.features = f).is_some(),
            "flags" => parse_u32(&v).map(|f| p.flags = f).is_some(),
            "model" => ok_text(&v, 64, ",._- ").then(|| p.model = v.clone()).is_some(),
            "srcvers" => ok_text(&v, 16, ".").then(|| p.srcvers = v.clone()).is_some(),
            _ => {
                notes.push(format!("unknown setting {:?} ignored", clip(&k)));
                continue;
            }
        };
        if good {
            changed.push(k);
        } else {
            notes.push(format!("bad value for {k} ignored: {:?}", clip(&v)));
        }
    }
    if !changed.is_empty() {
        p.preset = format!("{}+{}", p.preset, changed.join("+"));
    }
    p
}

fn clip(s: &str) -> String {
    s.chars().take(40).collect()
}

impl Profile {
    pub fn features_txt(&self) -> String {
        if self.features.1 == 0 {
            format!("0x{:X}", self.features.0)
        } else {
            format!("0x{:X},0x{:X}", self.features.0, self.features.1)
        }
    }

    pub fn features64(&self) -> u64 {
        ((self.features.1 as u64) << 32) | self.features.0 as u64
    }

    pub fn describe(&self) -> String {
        format!(
            "{}: features={} flags=0x{:X} model={} srcvers={} protovers={}",
            self.preset,
            self.features_txt(),
            self.flags,
            self.model,
            self.srcvers,
            if self.protovers.is_empty() { "-" } else { &self.protovers }
        )
    }

    /// The TXT record. `pk_hex` empty = no car key (wcp-nokey); `pi` and `pk` are then both left out.
    pub fn txt(&self, device_id: &str, pk_hex: &str, pi: &str, gid: &str) -> Vec<String> {
        let mut t = vec![
            format!("deviceid={device_id}"),
            format!("features={}", self.features_txt()),
            format!("flags=0x{:X}", self.flags),
            format!("model={}", self.model),
            format!("srcvers={}", self.srcvers),
        ];
        if !self.protovers.is_empty() {
            t.push(format!("protovers={}", self.protovers));
        }
        if self.airplay2_keys {
            t.push("acl=0".into());
            t.push("rsf=0x0".into());
            t.push(format!("gid={gid}"));
            t.push("gcgl=0".into());
        }
        if !pk_hex.is_empty() && self.with_pi {
            t.push(format!("pi={pi}"));
        }
        if !pk_hex.is_empty() {
            t.push(format!("pk={pk_hex}"));
        }
        t.push("vv=2".into());
        t
    }

    /// The `GET /info` reply (binary plist), with the same features as the TXT record.
    pub fn info_plist(&self, name: &str, device_id: &str, pk: Option<&[u8; 32]>, pi: &str, txt: &[String]) -> Vec<u8> {
        let s = |x: &str| V::Str(x.to_string());
        let mut items = vec![
            ("deviceID", s(device_id)),
            ("macAddress", s(device_id)),
            ("features", V::Int(self.features64() as i64)),
            ("statusFlags", V::Int(self.flags as i64)),
            ("model", s(&self.model)),
            ("name", s(name)),
        ];
        if let Some(k) = pk {
            if self.with_pi {
                items.push(("pi", s(pi)));
            }
            items.push(("pk", V::Data(k.to_vec())));
        }
        items.extend([
            ("protocolVersion", s(if self.protovers.is_empty() { "1.0" } else { &self.protovers })),
            ("sourceVersion", s(&self.srcvers)),
            ("vv", V::Int(2)),
            ("keepAliveLowPower", V::Bool(true)),
            ("keepAliveSendStatsAsBody", V::Bool(true)),
            ("initialVolume", V::Real(-20.0)),
            ("txtAirPlay", V::Data(txt_bytes(txt))),
            (
                "audioLatencies",
                V::Arr(vec![dict(vec![
                    ("type", V::Int(100)),
                    ("audioType", s("default")),
                    ("inputLatencyMicros", V::Int(0)),
                    ("outputLatencyMicros", V::Int(400_000)),
                ])]),
            ),
        ]);
        if self.features.0 & (1 << 7) != 0 {
            // appletv: as test/airplay-pair-test sends it; the car presets: the radio's 800x480 screen.
            let (w, h, fps) = if self.model.starts_with("AppleTV") { (1920, 1080, 30) } else { (800, 480, 60) };
            items.push((
                "displays",
                V::Arr(vec![dict(vec![
                    ("uuid", s("e0ff8a27-6738-3d56-8a16-cc53aacee925")),
                    ("width", V::Int(w)),
                    ("height", V::Int(h)),
                    ("widthPixels", V::Int(w)),
                    ("heightPixels", V::Int(h)),
                    ("widthPhysical", V::Int(0)),
                    ("heightPhysical", V::Int(0)),
                    ("refreshRate", V::Real(60.0)),
                    ("maxFPS", V::Int(fps)),
                    ("rotation", V::Bool(false)),
                    ("overscanned", V::Bool(false)),
                    ("features", V::Int(14)),
                ])]),
            ));
        }
        encode(&dict(items))
    }
}

/// A UUID string from 16 random bytes (version 4 layout).
pub fn uuid(mut b: [u8; 16]) -> String {
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let mut h = String::new();
    for x in b {
        let _ = write!(h, "{x:02X}");
    }
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

/// DNS TXT record encoding (length-prefixed strings), as `/info`'s `txtAirPlay`.
pub fn txt_bytes(txt: &[String]) -> Vec<u8> {
    let mut o = Vec::new();
    for t in txt {
        let b = &t.as_bytes()[..t.len().min(255)];
        o.push(b.len() as u8);
        o.extend_from_slice(b);
    }
    o
}

// ----- binary plist writer (copied from test/airplay-pair-test/src/main.rs) -----

pub enum V {
    Dict(Vec<(String, V)>),
    Arr(Vec<V>),
    Str(String),
    Int(i64),
    Real(f64),
    Bool(bool),
    Data(Vec<u8>),
}

fn dict(items: Vec<(&str, V)>) -> V {
    V::Dict(items.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
}

fn count(v: &V) -> usize {
    1 + match v {
        V::Dict(d) => d.iter().map(|(_, x)| 1 + count(x)).sum(),
        V::Arr(a) => a.iter().map(count).sum(),
        _ => 0,
    }
}

fn uint_obj(n: u64) -> Vec<u8> {
    if n <= 0xff {
        vec![0x10, n as u8]
    } else if n <= 0xffff {
        [&[0x11u8][..], &(n as u16).to_be_bytes()].concat()
    } else if n <= 0xffff_ffff {
        [&[0x12u8][..], &(n as u32).to_be_bytes()].concat()
    } else {
        [&[0x13u8][..], &n.to_be_bytes()].concat()
    }
}

fn marker(kind: u8, n: usize) -> Vec<u8> {
    if n < 15 {
        vec![(kind << 4) | n as u8]
    } else {
        let mut o = vec![(kind << 4) | 0x0f];
        o.extend(uint_obj(n as u64));
        o
    }
}

struct W {
    objs: Vec<Vec<u8>>,
    rs: usize,
}

impl W {
    fn r(&self, i: usize) -> Vec<u8> {
        (i as u64).to_be_bytes()[8 - self.rs..].to_vec()
    }
    fn add(&mut self, v: &V) -> usize {
        let idx = self.objs.len();
        self.objs.push(Vec::new());
        let bytes = match v {
            V::Dict(d) => {
                let keys: Vec<usize> = d.iter().map(|(k, _)| self.add(&V::Str(k.clone()))).collect();
                let vals: Vec<usize> = d.iter().map(|(_, x)| self.add(x)).collect();
                let mut o = marker(0xd, d.len());
                for r in keys.iter().chain(&vals) {
                    o.extend(self.r(*r));
                }
                o
            }
            V::Arr(a) => {
                let refs: Vec<usize> = a.iter().map(|x| self.add(x)).collect();
                let mut o = marker(0xa, a.len());
                for r in refs {
                    o.extend(self.r(r));
                }
                o
            }
            V::Str(s) if s.is_ascii() => [marker(0x5, s.len()), s.as_bytes().to_vec()].concat(),
            V::Str(s) => {
                let u: Vec<u16> = s.encode_utf16().collect();
                let mut o = marker(0x6, u.len());
                for c in u {
                    o.extend_from_slice(&c.to_be_bytes());
                }
                o
            }
            V::Int(i) if *i >= 0 => uint_obj(*i as u64),
            V::Int(i) => [&[0x13u8][..], &i.to_be_bytes()].concat(),
            V::Real(f) => [&[0x23u8][..], &f.to_bits().to_be_bytes()].concat(),
            V::Bool(b) => vec![if *b { 0x09 } else { 0x08 }],
            V::Data(d) => [marker(0x4, d.len()), d.clone()].concat(),
        };
        self.objs[idx] = bytes;
        idx
    }
}

pub fn encode(v: &V) -> Vec<u8> {
    let n = count(v);
    let rs = if n < 0x100 { 1 } else if n < 0x10000 { 2 } else { 4 };
    let mut w = W { objs: Vec::with_capacity(n), rs };
    w.add(v);
    let mut out = b"bplist00".to_vec();
    let mut offsets = Vec::with_capacity(n);
    for o in &w.objs {
        offsets.push(out.len() as u64);
        out.extend_from_slice(o);
    }
    let table = out.len() as u64;
    let os = if table < 0x100 { 1 } else if table < 0x10000 { 2 } else if table < 0x1_0000_0000 { 4 } else { 8 };
    for o in offsets {
        out.extend_from_slice(&o.to_be_bytes()[8 - os..]);
    }
    out.extend_from_slice(&[0; 6]);
    out.push(os as u8);
    out.push(rs as u8);
    out.extend_from_slice(&(n as u64).to_be_bytes());
    out.extend_from_slice(&0u64.to_be_bytes());
    out.extend_from_slice(&table.to_be_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(text: &str) -> (Profile, Vec<String>) {
        let mut n = Vec::new();
        (parse(text, &mut n), n)
    }

    #[test]
    fn default_is_carplay_with_car_and_pairing_bits() {
        let (d, n) = p("");
        assert!(n.is_empty());
        assert_eq!(d.preset, "carplay");
        assert_eq!(d.features_txt(), "0x44440B80,0x61");
        let f = d.features64();
        for bit in [7, 32, 37, 38] {
            assert!(f & (1 << bit) != 0, "bit {bit}");
        }
        for bit in [46, 48] {
            assert!(f & (1 << bit) == 0, "bit {bit}");
        }
        // The radio's own 210.81 value plus 37 and 38.
        assert_eq!(f & !((1 << 37) | (1 << 38)), 0x1_4444_0B80);
    }

    #[test]
    fn presets_by_name_with_windows_line_ends() {
        assert_eq!(p("appletv\r\n").0.features_txt(), "0x405C4A80,0x1C340");
        assert_eq!(p("\u{feff}  carplay-old \r\n\r\n").0.features_txt(), "0x5A7FFFF7,0x1E");
        assert_eq!(p("# comment\r\npreset=CarPlay-HK\r\n").0.features64(), 0x1_C061_4444_0B80);
        assert_eq!(p("appletv").0.srcvers, "366.0");
        assert_eq!(p("appletv").0.model, "AppleTV3,2");
    }

    #[test]
    fn unknown_or_garbled_falls_back() {
        let (d, n) = p("apple tv please\n");
        assert_eq!(d.preset, "carplay");
        assert_eq!(n.len(), 1);
        let (d, n) = p("carplay\nfeatures=0xZZ\nflags=\nmodel=a;rm -rf /\nsrcvers=1 2\ncolour=red\n");
        assert_eq!(d, preset("carplay").unwrap());
        assert_eq!(n.len(), 5, "{n:?}");
        let (d, _) = p("carplay\nfeatures=0x1,0x2,0x3\n");
        assert_eq!(d.features, (0x4444_0B80, 0x61));
    }

    #[test]
    fn overrides_apply_and_are_named() {
        let (d, n) = p("appletv\r\nfeatures=0x44440B80,0x1C061\r\nflags=0x44\r\nsrcvers=320.17\r\nmodel=CarLink-mac-1.0\r\n");
        assert!(n.is_empty(), "{n:?}");
        assert_eq!(d.features, (0x4444_0B80, 0x1_C061));
        assert_eq!(d.flags, 0x44);
        assert_eq!(d.srcvers, "320.17");
        assert_eq!(d.model, "CarLink-mac-1.0");
        assert_eq!(d.preset, "appletv+features+flags+srcvers+model");
        let (d, _) = p("features=0x5A7FFEE6\n");
        assert_eq!((d.preset.as_str(), d.features), ("carplay+features", (0x5A7F_FEE6, 0)));
        assert_eq!(d.features_txt(), "0x5A7FFEE6");
    }

    #[test]
    fn txt_keys_per_preset() {
        let old = preset("carplay-old").unwrap().txt("AA", "00ff", "PI", "GID");
        assert_eq!(old, vec!["deviceid=AA", "features=0x5A7FFFF7,0x1E", "flags=0x4", "model=RCD330", "srcvers=280.33.11", "pk=00ff", "vv=2"]);
        let car = preset("carplay").unwrap().txt("AA", "00ff", "PI", "GID");
        assert!(car.contains(&"pi=PI".to_string()) && car.contains(&"protovers=1.0".to_string()));
        let tv = preset("appletv").unwrap().txt("AA", "00ff", "PI", "GID");
        assert_eq!(tv.len(), 13);
        assert!(tv.contains(&"gid=GID".to_string()) && tv.contains(&"protovers=1.1".to_string()));
        let nokey = preset("carplay").unwrap().txt("AA", "", "PI", "GID");
        assert!(!nokey.iter().any(|t| t.starts_with("pi=") || t.starts_with("pk=")));
    }

    #[test]
    fn info_plist_carries_the_same_features() {
        for name in PRESETS {
            let pr = preset(name).unwrap();
            let txt = pr.txt("AA:BB", "00", "PI", "GID");
            let b = pr.info_plist("RCD330 AIR", "AA:BB", Some(&[7; 32]), "PI", &txt);
            assert!(b.starts_with(b"bplist00"));
            // features is written as an 8-byte (or smaller) big-endian integer object
            let f = pr.features64();
            let enc = if f > 0xffff_ffff { [&[0x13u8][..], &f.to_be_bytes()].concat() } else { [&[0x12u8][..], &(f as u32).to_be_bytes()].concat() };
            assert!(b.windows(enc.len()).any(|w| w == enc.as_slice()), "{name}");
            assert!(b.windows(txt_bytes(&txt).len()).any(|w| w == txt_bytes(&txt).as_slice()));
        }
    }

    #[test]
    fn uuid_shape() {
        let u = uuid([0xab; 16]);
        assert_eq!(u.len(), 36);
        assert_eq!(&u[14..15], "4");
    }
}
