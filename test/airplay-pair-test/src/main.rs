//! airplay_pair_test: an AirPlay receiver stand-in that runs on a PC or Mac on the same Wi-Fi as an
//! iPhone, so the real iPhone (Control Center -> Screen Mirroring, or AirPlay audio) pairs with it.
//!
//! Purpose: run wcpd's HomeKit pairing code `wcpd/src/hap.rs` (pair-setup SRP-6a 3072/SHA-512 normal
//! and transient, pair-verify X25519/Ed25519, ChaCha20-Poly1305 control channel) against real iOS for
//! the first time, and log every request and response. There is no FairPlay here, so no picture is
//! expected: the log shows how far iOS gets. See docs/car/airplay-pair-test.md.
//!
//! Runs on Windows 10/11, macOS and Linux:  cd test/airplay-pair-test && cargo run --release -- [options]
//! (It used to be planned as the wcpd example `mac_airplay_pair`; it is a separate crate so that it does
//! not need wcpd's Linux/iAP2 dependencies.)
//!
//! What it does:
//! - listens on TCP (IPv6 and IPv4), default port 7100 (macOS's own AirPlay Receiver uses 7000/5000);
//! - advertises `_airplay._tcp` (and `_raop._tcp`) over mDNS: on Windows (and on request elsewhere)
//!   with its own small responder on UDP 5353 (ported from wcpd/src/probe.rs), on macOS through the
//!   system's `dns-sd`, on Linux through `avahi-publish-service` when installed;
//! - answers `GET /info` with a binary plist, `/pair-setup` and `/pair-verify` through hap.rs, switches
//!   the connection to the encrypted channel after transient pair-setup or pair-verify, then decrypts and
//!   logs everything that follows (SETUP plists decoded to text, fp-setup, ...);
//! - writes the log to `build/airplay-pair-test/<time>.log` and keeps its pairing identity (Ed25519
//!   seed, device id, pi) in `build/airplay-pair-test/` (git-ignored). Times are UTC.
//!
//! Choice of the advertised features (the value that decides which pairing iOS attempts). Bits, from the
//! openairplay AirPlay 2 notes and shairport-sync's comments:
//!   7 ScreenMirroring, 9 AirPlay audio, 14 MFi/FairPlay soft auth, 27 SupportsLegacyPairing,
//!   38 SupportsCoreUtilsPairingAndEncryption, 40 BufferedAudio, 41 PTP clock,
//!   46 SupportsHKPairingAndAccessControl, 47 (undocumented, set together with 46), 48 SupportsTransientPairing.
//! Presets (`--profile`):
//!   hk-mirror (default)  0x405C4A80,0x1C340  shairport-sync's AirPlay 2 value (real iPhones answer it with
//!                        transient HomeKit pairing, PIN 3939) plus bit 7, so the receiver should also
//!                        appear under Screen Mirroring. This combination is untested.
//!   hk-audio             0x405C4A00,0x1C340  shairport-sync's default exactly (AirPlay audio only).
//!   legacy-mirror        0x5A7FFEE6          UxPlay's value: legacy (non-HomeKit) pairing + FairPlay.
//!                        hap.rs is NOT exercised; for comparison only (logged as "legacy pairing").
//!   hk-pin               0x405C4A80,0xC340   hk-mirror WITHOUT bit 48 (transient pairing), status flags 0xC
//!                        (bit 3 "PIN required"). Aim: full HomeKit pairing (pair-setup M1-M6 with the PIN,
//!                        Ed25519 long-term keys stored on both sides, then pair-verify). Untested on iOS.
//!   hk-full              0x405C4A80,0xC340   the same features, status flags 0x4 (no PIN bit). iOS may then
//!                        do full pairing silently with 3939 (no prompt). Untested on iOS.
//! Why bit 48 decides it: openairplay/airplay2-receiver's ap2/bitflags.py records iOS doing transient
//! pairing ("fp-setup after pair-setup [2/5]") with bit 48 set, and full pairing ("setup [5/5] verify
//! [2/2]") with HomeKit + CoreUtils bits but no bit 48. Status-flag bits, which the sources name
//! differently: bit 3 (0x8) PINRequired (openairplay spec; pyatv PIN_REQUIRED), bit 7 (0x80)
//! PasswordRequired, bit 9 (0x200) OneTimePairingRequired (pyatv: "pairing mandatory"; airplay2-receiver:
//! "need PIN to pair - client will request PIN based auth"). `--flags` overrides the profile's value.
//! `--features 0xLOW,0xHIGH` overrides the preset. TXT keys follow shairport-sync / openairplay
//! (deviceid, features, flags, model, srcvers, protovers, acl, rsf, gid, gcgl, pi, pk, vv);
//! `_raop._tcp` follows shairport-sync's AirPlay 2 RAOP record (`<DEVICEID>@<name>`).
//! Note: WCPTEST6's probe.rs advertised 0x5A7FFFF7,0x1E (none of bits 38/46/48); since WCPTEST7 it uses
//! presets from wcpd/src/airplay.rs, selectable with wcp-airplay.txt on the SD card.

#[allow(dead_code)]
#[path = "../../../wcpd/src/hap.rs"]
mod hap;

use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{IpAddr, Ipv4Addr, TcpListener, TcpStream, UdpSocket};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// ---------- logging ----------

static LOG: Mutex<Option<File>> = Mutex::new(None);
static MILESTONES: Mutex<Vec<String>> = Mutex::new(Vec::new());
static STOP: AtomicBool = AtomicBool::new(false);
static CONNS: AtomicUsize = AtomicUsize::new(0);
static STATE_DIR: OnceLock<PathBuf> = OnceLock::new();
static CFG: OnceLock<Config> = OnceLock::new();

/// UTC date and time (no time-zone database needed on any system).
fn wall(for_file: bool) -> String {
    let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let secs = d.as_secs();
    let (days, rem) = ((secs / 86400) as i64, secs % 86400);
    // civil-from-days (Howard Hinnant)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let da = doy - (153 * mp + 2) / 5 + 1;
    let mo = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(mo <= 2);
    let (h, mi, s) = (rem / 3600, rem % 3600 / 60, rem % 60);
    if for_file {
        format!("{y:04}{mo:02}{da:02}-{h:02}{mi:02}{s:02}Z")
    } else {
        format!("{y:04}-{mo:02}-{da:02} {h:02}:{mi:02}:{s:02}.{:03}Z", d.subsec_millis())
    }
}

fn log(m: &str) {
    let ts = wall(false);
    let text: String = m.lines().map(|l| format!("[{ts}] {l}\n")).collect();
    let mut g = LOG.lock().unwrap_or_else(|e| e.into_inner());
    print!("{text}");
    let _ = io::stdout().flush();
    if let Some(f) = g.as_mut() {
        let _ = f.write_all(text.as_bytes());
    }
}

/// A clearly marked progress line, also kept for the summary at the end.
fn progress(m: &str) {
    log(&format!(">>> {m}"));
    let mut g = MILESTONES.lock().unwrap_or_else(|e| e.into_inner());
    if !g.iter().any(|x| x == m) && g.len() < 200 {
        g.push(m.to_string());
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn hex_short(b: &[u8], max: usize) -> String {
    if b.len() <= max {
        hex(b)
    } else {
        format!("{}... ({} bytes)", hex(&b[..max]), b.len())
    }
}

// ---------- state kept in build/airplay-pair-test ----------

fn state(name: &str) -> PathBuf {
    STATE_DIR.get().cloned().unwrap_or_else(|| PathBuf::from(".")).join(name)
}

fn private_write(path: &Path, data: &[u8]) -> io::Result<()> {
    let mut o = OpenOptions::new();
    o.create(true).write(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        o.mode(0o600);
    }
    o.open(path)?.write_all(data)
}

fn random(b: &mut [u8]) {
    getrandom::getrandom(b).expect("the system random number source failed");
}

fn uuid() -> String {
    let mut b = [0u8; 16];
    random(&mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex(&b);
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32]).to_uppercase()
}

/// A text value made once and reused, so the iPhone sees the same receiver every run.
fn kept(name: &str, make: impl FnOnce() -> String) -> String {
    match fs::read_to_string(state(name)) {
        Ok(s) if !s.trim().is_empty() => s.trim().to_string(),
        _ => {
            let v = make();
            let _ = private_write(&state(name), format!("{v}\n").as_bytes());
            v
        }
    }
}

fn kept_seed() -> [u8; 32] {
    if let Ok(s) = fs::read(state("accessory-key")) {
        if let Ok(k) = <[u8; 32]>::try_from(s.as_slice()) {
            return k;
        }
    }
    let mut s = [0u8; 32];
    random(&mut s);
    private_write(&state("accessory-key"), &s).expect("cannot write the pairing key");
    s
}

/// Phones that finished a normal (non-transient) pair-setup here: "<identifier> <public key hex>".
fn known_phone(id: &[u8]) -> Option<[u8; 32]> {
    let id = String::from_utf8_lossy(id);
    fs::read_to_string(state("paired-phones")).ok()?.lines().find_map(|l| {
        let (i, k) = l.rsplit_once(' ')?;
        if i != id {
            return None;
        }
        let v: Vec<u8> = (0..k.len()).step_by(2).filter_map(|j| u8::from_str_radix(k.get(j..j + 2)?, 16).ok()).collect();
        v.try_into().ok()
    })
}

fn stored_phones() -> usize {
    fs::read_to_string(state("paired-phones")).map(|s| s.lines().filter(|l| l.contains(' ')).count()).unwrap_or(0)
}

fn remember_phone(id: &[u8], pk: &[u8; 32]) {
    let id = String::from_utf8_lossy(id).replace(['\n', ' '], "_");
    let mut lines: Vec<String> = fs::read_to_string(state("paired-phones"))
        .unwrap_or_default()
        .lines()
        .filter(|l| !l.starts_with(&format!("{id} ")))
        .map(String::from)
        .collect();
    lines.push(format!("{id} {}", hex(pk)));
    let _ = private_write(&state("paired-phones"), (lines.join("\n") + "\n").as_bytes());
}

// ---------- configuration ----------

struct Config {
    port: u16,
    name: String,
    features: (u32, u32),
    flags: u32,
    model: String,
    srcvers: String,
    pin: String,
    device_id: String,
    pi: String,
    gid: String,
    pair_id: String,
    seed: [u8; 32],
    pk: [u8; 32],
    raop: bool,
}

impl Config {
    fn features_txt(&self) -> String {
        if self.features.1 == 0 {
            format!("0x{:X}", self.features.0)
        } else {
            format!("0x{:X},0x{:X}", self.features.0, self.features.1)
        }
    }
    fn features64(&self) -> u64 {
        ((self.features.1 as u64) << 32) | self.features.0 as u64
    }
    /// Transient pairing (bit 48) not advertised: iOS should do full pair-setup and pair-verify.
    fn full_pairing(&self) -> bool {
        self.features.1 & (1 << 16) == 0 && self.features.1 & (1 << 14) != 0
    }
    fn mirroring(&self) -> bool {
        self.features.0 & (1 << 7) != 0
    }
    fn raop_name(&self) -> String {
        format!("{}@{}", self.device_id.replace(':', ""), self.name)
    }

    fn airplay_txt(&self) -> Vec<String> {
        vec![
            format!("deviceid={}", self.device_id),
            format!("features={}", self.features_txt()),
            format!("flags=0x{:X}", self.flags),
            format!("model={}", self.model),
            format!("srcvers={}", self.srcvers),
            "protovers=1.1".into(),
            "acl=0".into(),
            "rsf=0x0".into(),
            format!("gid={}", self.gid),
            "gcgl=0".into(),
            format!("pi={}", self.pi),
            format!("pk={}", hex(&self.pk)),
            "vv=2".into(),
        ]
    }

    fn raop_txt(&self) -> Vec<String> {
        vec![
            "txtvers=1".into(),
            "ch=2".into(),
            "cn=0,1,2,3".into(),
            "da=true".into(),
            "et=0,3,5".into(),
            format!("ft={}", self.features_txt()),
            "md=0,1,2".into(),
            format!("am={}", self.model),
            format!("pk={}", hex(&self.pk)),
            format!("sf=0x{:X}", self.flags),
            "sr=44100".into(),
            "ss=16".into(),
            "tp=UDP".into(),
            "vn=65537".into(),
            format!("vs={}", self.srcvers),
            "vv=2".into(),
        ]
    }
}

/// DNS TXT record encoding (length-prefixed strings), as `/info`'s `txtAirPlay`.
fn txt_bytes(txt: &[String]) -> Vec<u8> {
    let mut o = Vec::new();
    for t in txt {
        let b = &t.as_bytes()[..t.len().min(255)];
        o.push(b.len() as u8);
        o.extend_from_slice(b);
    }
    o
}

const USAGE: &str = "usage: airplay_pair_test [options]
  --port N             TCP port (default 7100; macOS's own AirPlay Receiver uses 7000 and 5000)
  --name NAME          name shown on the iPhone (default \"WCP Test\")
  --profile P          hk-mirror (default), hk-audio, legacy-mirror, hk-pin, hk-full (see the top of src/main.rs)
                       hk-pin / hk-full: full HomeKit pairing (pair-setup M1-M6, then pair-verify)
  --features LO[,HI]   advertised features, e.g. 0x405C4A80,0x1C340 (overrides --profile)
  --flags N            status flags (default 0x4; hk-pin: 0xC)
  --model M            model (default AppleTV3,2)
  --srcvers V          source version (default 366.0; legacy-mirror: 220.68)
  --pin PIN            pairing PIN (default 3939, what iOS uses for transient pairing)
  --pair-id deviceid|pi  identifier hap.rs signs with (default deviceid, as wcpd and shairport-sync)
  --mdns M             auto (default), builtin, dns-sd, avahi, none
                       auto = dns-sd on macOS, avahi-publish-service on Linux if installed, else builtin
  --ip A.B.C.D         this computer's Wi-Fi IPv4 address, for the builtin mDNS responder
                       (found automatically; set it if a VPN or virtual adapter is picked instead)
  --no-raop            do not advertise _raop._tcp
  --no-advertise       same as --mdns none
  --state-dir DIR      default <repo>/build/airplay-pair-test
  --forget-phones      delete the stored iPhone pairings (file paired-phones in the state directory) and exit
  --dump-info FILE     write the /info plist to FILE and exit
  --decode FILE        print a binary plist file as text and exit
Stop with Ctrl-C, or type q and Enter.";

fn parse_u32(s: &str) -> Option<u32> {
    let s = s.trim();
    match s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        Some(h) => u32::from_str_radix(h, 16).ok(),
        None => s.parse().ok(),
    }
}

// ---------- binary plist (write and read) ----------

mod bplist {
    pub enum V {
        Dict(Vec<(String, V)>),
        Arr(Vec<V>),
        Str(String),
        Int(i64),
        Real(f64),
        Bool(bool),
        Data(Vec<u8>),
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

    // ----- reader: any binary plist to indented text -----

    struct R<'a> {
        b: &'a [u8],
        offs: Vec<usize>,
        rs: usize,
    }

    fn be(b: &[u8]) -> u64 {
        b.iter().fold(0u64, |a, x| (a << 8) | *x as u64)
    }

    impl<'a> R<'a> {
        /// Length of a container/string and where its content starts.
        fn len_at(&self, p: usize) -> Option<(usize, usize)> {
            let m = *self.b.get(p)?;
            if m & 0x0f != 0x0f {
                return Some(((m & 0x0f) as usize, p + 1));
            }
            let im = *self.b.get(p + 1)?;
            if im >> 4 != 1 {
                return None;
            }
            let sz = 1usize << (im & 0x0f);
            Some((be(self.b.get(p + 2..p + 2 + sz)?) as usize, p + 2 + sz))
        }

        fn refs(&self, start: usize, n: usize) -> Option<Vec<usize>> {
            (0..n).map(|i| self.b.get(start + i * self.rs..start + (i + 1) * self.rs).map(|x| be(x) as usize)).collect()
        }

        fn kind(&self, i: usize) -> Option<u8> {
            Some(*self.b.get(*self.offs.get(i)?)? >> 4)
        }

        fn str_at(&self, i: usize) -> Option<String> {
            let p = *self.offs.get(i)?;
            if self.kind(i)? != 0x5 {
                return None;
            }
            let (n, s) = self.len_at(p)?;
            Some(String::from_utf8_lossy(self.b.get(s..s + n)?).to_string())
        }

        fn int_at(&self, i: usize) -> Option<i64> {
            let p = *self.offs.get(i)?;
            let m = *self.b.get(p)?;
            if m >> 4 != 1 {
                return None;
            }
            let sz = 1usize << (m & 0x0f);
            Some(be(self.b.get(p + 1..p + 1 + sz)?) as i64)
        }

        /// Keys and value refs of a dictionary object.
        fn dict_at(&self, i: usize) -> Option<Vec<(String, usize)>> {
            if self.kind(i)? != 0xd {
                return None;
            }
            let (n, s) = self.len_at(*self.offs.get(i)?)?;
            let refs = self.refs(s, 2 * n)?;
            Some((0..n).map(|k| (self.str_at(refs[k]).unwrap_or_default(), refs[n + k])).collect())
        }

        fn array_at(&self, i: usize) -> Option<Vec<usize>> {
            if self.kind(i)? != 0xa {
                return None;
            }
            let (n, s) = self.len_at(*self.offs.get(i)?)?;
            self.refs(s, n)
        }

        fn fmt(&self, i: usize, depth: usize, out: &mut String) -> Option<()> {
            let pad = "  ".repeat(depth);
            if depth > 40 {
                out.push_str("...");
                return Some(());
            }
            let p = *self.offs.get(i)?;
            let m = *self.b.get(p)?;
            match m >> 4 {
                0x0 => out.push_str(match m {
                    0x08 => "false",
                    0x09 => "true",
                    0x00 => "null",
                    _ => "?",
                }),
                0x1 => {
                    let sz = 1usize << (m & 0x0f);
                    let v = self.b.get(p + 1..p + 1 + sz)?;
                    if sz == 8 {
                        out.push_str(&(be(v) as i64).to_string());
                    } else if sz == 16 {
                        out.push_str(&format!("0x{}", super::hex(v)));
                    } else {
                        out.push_str(&be(v).to_string());
                    }
                }
                0x2 => {
                    let sz = 1usize << (m & 0x0f);
                    let v = self.b.get(p + 1..p + 1 + sz)?;
                    let f = if sz == 4 { f32::from_bits(be(v) as u32) as f64 } else { f64::from_bits(be(v)) };
                    out.push_str(&format!("{f}"));
                }
                0x3 => {
                    let v = self.b.get(p + 1..p + 9)?;
                    out.push_str(&format!("date({} s after 2001)", f64::from_bits(be(v))));
                }
                0x4 => {
                    let (n, s) = self.len_at(p)?;
                    let d = self.b.get(s..s + n)?;
                    match d.starts_with(b"bplist00").then(|| to_text(d)).flatten() {
                        Some(t) => {
                            out.push_str(&format!("<data {n} bytes, a binary plist:\n{pad}  "));
                            out.push_str(&t.replace('\n', &format!("\n{pad}  ")));
                            out.push('>');
                        }
                        None => out.push_str(&format!("<data {n} bytes: {}>", super::hex_short(d, 64))),
                    }
                }
                0x5 => {
                    let (n, s) = self.len_at(p)?;
                    out.push_str(&format!("{:?}", String::from_utf8_lossy(self.b.get(s..s + n)?)));
                }
                0x6 => {
                    let (n, s) = self.len_at(p)?;
                    let u: Vec<u16> = self.b.get(s..s + 2 * n)?.chunks(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
                    out.push_str(&format!("{:?}", String::from_utf16_lossy(&u)));
                }
                0x8 => {
                    let sz = (m & 0x0f) as usize + 1;
                    out.push_str(&format!("uid({})", be(self.b.get(p + 1..p + 1 + sz)?)));
                }
                0xa | 0xc => {
                    let (n, s) = self.len_at(p)?;
                    let refs = self.refs(s, n)?;
                    if refs.is_empty() {
                        out.push_str("[]");
                        return Some(());
                    }
                    out.push_str("[\n");
                    for r in refs {
                        out.push_str(&format!("{pad}  "));
                        self.fmt(r, depth + 1, out)?;
                        out.push('\n');
                    }
                    out.push_str(&format!("{pad}]"));
                }
                0xd => {
                    let (n, s) = self.len_at(p)?;
                    let refs = self.refs(s, 2 * n)?;
                    if n == 0 {
                        out.push_str("{}");
                        return Some(());
                    }
                    out.push_str("{\n");
                    for k in 0..n {
                        out.push_str(&format!("{pad}  "));
                        self.fmt(refs[k], depth + 1, out)?;
                        out.push_str(": ");
                        self.fmt(refs[n + k], depth + 1, out)?;
                        out.push('\n');
                    }
                    out.push_str(&format!("{pad}}}"));
                }
                _ => out.push_str(&format!("<unknown marker 0x{m:02x}>")),
            }
            Some(())
        }

        fn top(b: &'a [u8]) -> Option<(R<'a>, usize)> {
            if b.len() < 40 || !b.starts_with(b"bplist00") {
                return None;
            }
            let t = &b[b.len() - 32..];
            let (os, rs) = (t[6] as usize, t[7] as usize);
            let (n, top, table) = (be(&t[8..16]) as usize, be(&t[16..24]) as usize, be(&t[24..32]) as usize);
            if os == 0 || rs == 0 || os > 8 || rs > 8 || n > 1_000_000 {
                return None;
            }
            let offs: Option<Vec<usize>> = (0..n).map(|i| b.get(table + i * os..table + (i + 1) * os).map(|x| be(x) as usize)).collect();
            Some((R { b, offs: offs?, rs }, top))
        }
    }

    /// The whole plist as indented text; None if it is not a well-formed binary plist.
    pub fn to_text(b: &[u8]) -> Option<String> {
        let (r, top) = R::top(b)?;
        let mut s = String::new();
        r.fmt(top, 0, &mut s)?;
        Some(s)
    }

    /// Top-level keys of a dictionary plist, and the `type` of each entry of its `streams` array.
    pub fn keys_and_stream_types(b: &[u8]) -> Option<(Vec<String>, Vec<i64>)> {
        let (r, top) = R::top(b)?;
        let d = r.dict_at(top)?;
        let mut types = Vec::new();
        for (k, v) in &d {
            if k == "streams" {
                for e in r.array_at(*v).unwrap_or_default() {
                    if let Some(t) = r.dict_at(e).and_then(|sd| sd.iter().find(|(k, _)| k == "type").and_then(|(_, tv)| r.int_at(*tv))) {
                        types.push(t);
                    }
                }
            }
        }
        Some((d.into_iter().map(|(k, _)| k).collect(), types))
    }
}

use bplist::V;

fn s(x: &str) -> V {
    V::Str(x.to_string())
}

fn dict(items: Vec<(&str, V)>) -> V {
    V::Dict(items.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
}

/// The `/info` reply: the keys shairport-sync / UxPlay / openairplay send, plus `txtAirPlay`.
fn info_plist(c: &Config) -> Vec<u8> {
    let mut items = vec![
        ("deviceID", s(&c.device_id)),
        ("macAddress", s(&c.device_id)),
        ("features", V::Int(c.features64() as i64)),
        ("statusFlags", V::Int(c.flags as i64)),
        ("model", s(&c.model)),
        ("name", s(&c.name)),
        ("pi", s(&c.pi)),
        ("pk", V::Data(c.pk.to_vec())),
        ("protocolVersion", s("1.1")),
        ("sourceVersion", s(&c.srcvers)),
        ("vv", V::Int(2)),
        ("keepAliveLowPower", V::Bool(true)),
        ("keepAliveSendStatsAsBody", V::Bool(true)),
        ("initialVolume", V::Real(-20.0)),
        ("txtAirPlay", V::Data(txt_bytes(&c.airplay_txt()))),
        (
            "audioLatencies",
            V::Arr(vec![dict(vec![
                ("type", V::Int(100)),
                ("audioType", s("default")),
                ("inputLatencyMicros", V::Int(0)),
                ("outputLatencyMicros", V::Int(400_000)),
            ])]),
        ),
    ];
    if c.mirroring() {
        items.push((
            "displays",
            V::Arr(vec![dict(vec![
                ("uuid", s("e0ff8a27-6738-3d56-8a16-cc53aacee925")),
                ("width", V::Int(1920)),
                ("height", V::Int(1080)),
                ("widthPixels", V::Int(1920)),
                ("heightPixels", V::Int(1080)),
                ("widthPhysical", V::Int(0)),
                ("heightPhysical", V::Int(0)),
                ("refreshRate", V::Real(60.0)),
                ("maxFPS", V::Int(30)),
                ("rotation", V::Bool(false)),
                ("overscanned", V::Bool(false)),
                ("features", V::Int(14)),
            ])]),
        ));
    }
    bplist::encode(&dict(items))
}

// ---------- mDNS: our own small responder (Windows; elsewhere with --mdns builtin) ----------

/// Ported from wcpd/src/probe.rs (announcement, names), extended to several services, IPv4 multicast
/// and unicast answers. Kept here so wcpd's own build is unchanged.
mod mdns {
    use super::{log, progress};
    use socket2::{Domain, Protocol, Socket, Type};
    use std::io;
    use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
    use std::time::{Duration, Instant};

    pub const GROUP: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);

    pub struct Service {
        pub instance: String, // "WCP Test"
        pub kind: String,     // "_airplay._tcp"
        pub txt: Vec<String>,
    }

    pub struct Responder {
        sock: UdpSocket,
        ip: Ipv4Addr,
        host: String, // "wcp-test-1a2b.local"
        port: u16,
        services: Vec<Service>,
    }

    fn put_name(o: &mut Vec<u8>, name: &str) {
        for l in name.split('.').filter(|l| !l.is_empty()) {
            let l = &l.as_bytes()[..l.len().min(63)];
            o.push(l.len() as u8);
            o.extend_from_slice(l);
        }
        o.push(0);
    }

    fn record(o: &mut Vec<u8>, name: &str, ty: u16, flush: bool, ttl: u32, data: &[u8]) {
        put_name(o, name);
        o.extend_from_slice(&ty.to_be_bytes());
        o.extend_from_slice(&(if flush { 0x8001u16 } else { 1 }).to_be_bytes());
        o.extend_from_slice(&ttl.to_be_bytes());
        o.extend_from_slice(&(data.len() as u16).to_be_bytes());
        o.extend_from_slice(data);
    }

    /// A DNS name from a packet, following compression pointers.
    pub fn read_name(p: &[u8], mut i: usize) -> Option<(String, usize)> {
        let mut parts = Vec::new();
        let mut next = None;
        for _ in 0..64 {
            let n = *p.get(i)? as usize;
            if n == 0 {
                return Some((parts.join("."), next.unwrap_or(i + 1)));
            }
            if n & 0xc0 == 0xc0 {
                let off = ((n & 0x3f) << 8) | *p.get(i + 1)? as usize;
                next.get_or_insert(i + 2);
                i = off;
                continue;
            }
            parts.push(String::from_utf8_lossy(p.get(i + 1..i + 1 + n)?).to_string());
            i += 1 + n;
        }
        None
    }

    /// For a query packet: its id and the questions (name, type, unicast-response bit).
    pub fn questions(p: &[u8]) -> Option<(u16, Vec<(String, u16, bool)>)> {
        if p.len() < 12 || p[2] & 0x80 != 0 {
            return None; // a response, not a query
        }
        let qd = u16::from_be_bytes([p[4], p[5]]) as usize;
        let mut i = 12;
        let mut q = Vec::new();
        for _ in 0..qd.min(64) {
            let (n, j) = read_name(p, i)?;
            let ty = u16::from_be_bytes([*p.get(j)?, *p.get(j + 1)?]);
            let class = u16::from_be_bytes([*p.get(j + 2)?, *p.get(j + 3)?]);
            q.push((n, ty, class & 0x8000 != 0));
            i = j + 4;
        }
        Some((u16::from_be_bytes([p[0], p[1]]), q))
    }

    impl Responder {
        pub fn start(ip: Ipv4Addr, host: String, port: u16, services: Vec<Service>) -> io::Result<std::sync::Arc<Responder>> {
            let s = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
            // Share UDP 5353 with the system's own mDNS service (Windows DNS Client, Bonjour, avahi).
            s.set_reuse_address(true)?;
            #[cfg(all(unix, not(any(target_os = "solaris", target_os = "illumos"))))]
            s.set_reuse_port(true)?;
            s.bind(&SocketAddr::from(([0, 0, 0, 0], 5353)).into())?;
            s.join_multicast_v4(&GROUP, &ip)?;
            s.set_multicast_if_v4(&ip)?;
            s.set_multicast_ttl_v4(255)?;
            s.set_multicast_loop_v4(true)?;
            s.set_read_timeout(Some(Duration::from_millis(500)))?;
            let r = std::sync::Arc::new(Responder { sock: s.into(), ip, host, port, services });
            let r2 = r.clone();
            std::thread::spawn(move || r2.run());
            Ok(r)
        }

        fn full(&self, kind: &str) -> String {
            format!("{kind}.local")
        }

        /// Answer packet: PTR, SRV, TXT for each service, the service-type list, and the A record.
        pub fn packet(&self, id: u16, ttl: u32) -> Vec<u8> {
            let mut o = Vec::new();
            let mut count = 0u16;
            for sv in &self.services {
                let ty = self.full(&sv.kind);
                let inst = format!("{}.{ty}", sv.instance);
                let mut d = Vec::new();
                put_name(&mut d, &inst);
                record(&mut o, &ty, 12, false, ttl, &d);
                let mut d = vec![0, 0, 0, 0];
                d.extend_from_slice(&self.port.to_be_bytes());
                put_name(&mut d, &self.host);
                record(&mut o, &inst, 33, true, ttl, &d);
                record(&mut o, &inst, 16, true, ttl, &super::txt_bytes(&sv.txt));
                let mut d = Vec::new();
                put_name(&mut d, &ty);
                record(&mut o, "_services._dns-sd._udp.local", 12, false, ttl, &d);
                count += 4;
            }
            record(&mut o, &self.host, 1, true, ttl, &self.ip.octets());
            count += 1;
            let mut h = id.to_be_bytes().to_vec();
            h.extend_from_slice(&[0x84, 0, 0, 0]);
            h.extend_from_slice(&count.to_be_bytes());
            h.extend_from_slice(&[0, 0, 0, 0]);
            h.extend_from_slice(&o);
            h
        }

        fn ours(&self, name: &str) -> bool {
            let n = name.to_ascii_lowercase();
            n == "_services._dns-sd._udp.local"
                || n == self.host.to_ascii_lowercase()
                || self.services.iter().any(|sv| {
                    let ty = self.full(&sv.kind).to_ascii_lowercase();
                    n == ty || n == format!("{}.{ty}", sv.instance.to_ascii_lowercase())
                })
        }

        fn send(&self, to: SocketAddr, p: &[u8], why: &str) {
            if let Err(e) = self.sock.send_to(p, to) {
                log(&format!("mDNS: sending ({why}) to {to} failed: {e}"));
            }
        }

        fn run(&self) {
            let group = SocketAddr::V4(SocketAddrV4::new(GROUP, 5353));
            log(&format!("mDNS: own responder on {}:5353, host {}", self.ip, self.host));
            let started = Instant::now();
            let mut last = Instant::now() - Duration::from_secs(60);
            let mut announced = 0u32;
            let mut logged = 0;
            let mut b = vec![0u8; 9000];
            while !super::STOP.load(std::sync::atomic::Ordering::SeqCst) {
                // Announce at once, after 1 s and 2 s, then every 5 s.
                let gap = if announced < 3 { 1 } else { 5 };
                if last.elapsed() >= Duration::from_secs(gap) {
                    self.send(group, &self.packet(0, 120), "announce");
                    announced += 1;
                    if announced == 1 {
                        progress(&format!("Bonjour (own responder): announcing on {} every 5 s", self.ip));
                    }
                    last = Instant::now();
                }
                let (n, from) = match self.sock.recv_from(&mut b) {
                    Ok(x) => x,
                    Err(_) => continue,
                };
                let Some((id, qs)) = questions(&b[..n]) else { continue };
                let mine: Vec<&(String, u16, bool)> = qs.iter().filter(|(name, _, _)| self.ours(name)).collect();
                if mine.is_empty() {
                    continue;
                }
                if logged < 200 {
                    logged += 1;
                    log(&format!("mDNS: query from {from} for {:?}", mine.iter().map(|(n, t, u)| format!("{n} type {t}{}", if *u { " (unicast reply wanted)" } else { "" })).collect::<Vec<_>>()));
                }
                if from.port() != 5353 {
                    // A plain DNS client: answer it directly, with its id.
                    self.send(from, &self.packet(id, 10), "direct answer");
                    continue;
                }
                if mine.iter().any(|(_, _, u)| *u) {
                    self.send(from, &self.packet(0, 120), "unicast answer");
                }
                self.send(group, &self.packet(0, 120), "answer");
                last = Instant::now();
            }
            let _ = started;
        }

        /// TTL 0 records: the iPhone drops the receiver from its list at once.
        pub fn goodbye(&self) {
            let group = SocketAddr::V4(SocketAddrV4::new(GROUP, 5353));
            self.send(group, &self.packet(0, 0), "goodbye");
            log("mDNS: goodbye sent");
        }
    }
}

/// The IPv4 address the system would use to reach the internet: normally the Wi-Fi/LAN address.
/// No packet is sent (connecting a UDP socket only picks a route).
fn lan_ipv4() -> Option<Ipv4Addr> {
    let u = UdpSocket::bind(("0.0.0.0", 0)).ok()?;
    u.connect(("192.0.2.1", 9)).or_else(|_| u.connect(("8.8.8.8", 53))).ok()?;
    match u.local_addr().ok()?.ip() {
        IpAddr::V4(a) if !a.is_loopback() && !a.is_unspecified() => Some(a),
        _ => None,
    }
}

// ---------- side listeners (event, timing, stream data): log only ----------

fn tcp_sink(ip: IpAddr, label: String) -> u16 {
    let Ok(l) = TcpListener::bind((ip, 0)) else { return 0 };
    let port = l.local_addr().map(|a| a.port()).unwrap_or(0);
    log(&format!("{label}: listening on TCP port {port}"));
    std::thread::spawn(move || {
        for c in l.incoming() {
            let Ok(mut c) = c else { continue };
            let label = label.clone();
            std::thread::spawn(move || {
                let peer = c.peer_addr().map(|a| a.to_string()).unwrap_or_default();
                progress(&format!("{label}: iPhone connected from {peer}"));
                let (mut total, mut next) = (0usize, 0usize);
                let mut b = vec![0u8; 65536];
                loop {
                    match c.read(&mut b) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if total == 0 {
                                log(&format!("{label}: first bytes (still encrypted): {}", hex_short(&b[..n], 64)));
                            }
                            total += n;
                            if total >= next {
                                log(&format!("{label}: {total} bytes so far"));
                                next = total + 1_000_000;
                            }
                        }
                    }
                }
                log(&format!("{label}: closed after {total} bytes"));
            });
        }
    });
    port
}

fn udp_sink(ip: IpAddr, label: String) -> u16 {
    let Ok(u) = UdpSocket::bind((ip, 0)) else { return 0 };
    let port = u.local_addr().map(|a| a.port()).unwrap_or(0);
    log(&format!("{label}: listening on UDP port {port}"));
    std::thread::spawn(move || {
        let mut b = vec![0u8; 65536];
        let mut n_pk = 0usize;
        while let Ok((n, from)) = u.recv_from(&mut b) {
            n_pk += 1;
            if n_pk == 1 {
                progress(&format!("{label}: first UDP packet from {from}"));
                log(&format!("{label}: {}", hex_short(&b[..n], 64)));
            } else if n_pk % 500 == 0 {
                log(&format!("{label}: {n_pk} packets"));
            }
        }
    });
    port
}

// ---------- the AirPlay control connection ----------

/// A request line: an upper-case method, a path, and RTSP or HTTP.
fn is_request(b: &[u8]) -> bool {
    let line = b.split(|&c| c == b'\r').next().unwrap_or(&[]);
    let s = String::from_utf8_lossy(line);
    let mut w = s.split(' ');
    let m = w.next().unwrap_or("");
    !m.is_empty()
        && m.bytes().all(|c| c.is_ascii_uppercase() || c == b'_' || c == b'-')
        && w.next().is_some_and(|p| p.starts_with('/') || p.starts_with('*') || p.contains("://"))
        && w.next().is_some_and(|v| v.starts_with("RTSP/") || v.starts_with("HTTP/"))
}

fn find(h: &[u8], n: &[u8]) -> Option<usize> {
    h.windows(n.len()).position(|w| w == n)
}

fn header(head: &str, name: &str) -> Option<String> {
    head.lines().filter_map(|l| l.split_once(':')).find(|(k, _)| k.trim().eq_ignore_ascii_case(name)).map(|(_, v)| v.trim().to_string())
}

fn tlv_name(t: u8) -> &'static str {
    match t {
        0 => "method",
        1 => "identifier",
        2 => "salt",
        3 => "public key",
        4 => "proof",
        5 => "encrypted",
        6 => "state",
        7 => "ERROR",
        9 => "certificate",
        10 => "signature",
        19 => "flags",
        _ => "?",
    }
}

fn tlv_text(b: &[u8]) -> String {
    hap::tlv_decode(b)
        .iter()
        .map(|(t, v)| format!("{}({t}) {} bytes{}", tlv_name(*t), v.len(), if v.len() <= 8 { format!(" = {}", hex(v)) } else { String::new() }))
        .collect::<Vec<_>>()
        .join(", ")
}

/// The X-Apple-HKP value with the meanings the sources give (they differ for 3).
fn hkp_text(v: &str) -> &'static str {
    match v.trim() {
        "0" => "no HomeKit pairing",
        "2" => "pair-setup done, pair-verify",
        "3" => "normal HomeKit pairing; airplay2-receiver calls it SystemPairing",
        "4" => "transient",
        "6" => "HomeKit",
        "7" => "HomeKit administration",
        _ => "unknown",
    }
}

fn tlv_byte(b: &[u8], ty: u8) -> Option<u8> {
    hap::tlv_get(&hap::tlv_decode(b), ty).and_then(|v| v.first().copied())
}

/// Text for a body: decoded plist, pairing TLV, text, or hex.
fn body_text(path: &str, b: &[u8]) -> String {
    if b.is_empty() {
        return "(empty)".into();
    }
    if b.starts_with(b"bplist00") {
        if let Some(t) = bplist::to_text(b) {
            return format!("binary plist:\n{t}");
        }
    }
    if path.starts_with("/pair-") && tlv_byte(b, hap::t::STATE).is_some() {
        return format!("TLV8: {}", tlv_text(b));
    }
    if b.iter().all(|c| c.is_ascii_graphic() || c.is_ascii_whitespace()) {
        return format!("text: {}", String::from_utf8_lossy(b).trim_end());
    }
    format!("hex: {}", hex_short(b, 512))
}

struct Reply {
    status: &'static str,
    ctype: &'static str,
    body: Vec<u8>,
    extra: Vec<String>,
    /// Switch to the encrypted channel with this secret after sending.
    switch: Option<Vec<u8>>,
}

impl Reply {
    fn ok() -> Reply {
        Reply { status: "200 OK", ctype: "", body: Vec::new(), extra: Vec::new(), switch: None }
    }
    fn status(s: &'static str) -> Reply {
        Reply { status: s, ..Reply::ok() }
    }
    fn plist(b: Vec<u8>) -> Reply {
        Reply { ctype: "application/x-apple-binary-plist", body: b, ..Reply::ok() }
    }
    fn octets(b: Vec<u8>) -> Reply {
        Reply { ctype: "application/octet-stream", body: b, ..Reply::ok() }
    }
}

struct Conn {
    peer: String,
    local_ip: IpAddr,
    pairing: hap::Pairing,
    encrypted: bool,
    first_encrypted: bool,
    last: String,
    /// What the next channel switch comes from (for the log).
    via: &'static str,
}

fn done_parts(d: hap::Done) -> (Vec<u8>, Option<Vec<u8>>) {
    match d {
        hap::Done::Reply(b) => (b, None),
        hap::Done::Encrypt(b, k) => (b, Some(k.to_vec())),
        hap::Done::EncryptTransient(b, k) => (b, Some(k)),
    }
}

impl Conn {
    fn handle(&mut self, method: &str, path: &str, head: &str, body: &[u8]) -> Reply {
        let c = CFG.get().unwrap();
        let path_only = path.split('?').next().unwrap_or(path);
        if self.encrypted && self.first_encrypted {
            self.first_encrypted = false;
            progress(&format!("first encrypted request decrypted OK: {method} {path}"));
        }
        match (method, path_only) {
            ("GET", "/info") | ("POST", "/info") => {
                progress(&format!("GET /info answered{}", if self.encrypted { " (encrypted)" } else { "" }));
                Reply::plist(info_plist(c))
            }
            ("POST", "/pair-setup") => {
                if let Some(h) = header(head, "X-Apple-HKP") {
                    log(&format!("{}: pair-setup X-Apple-HKP: {h} ({})", self.peer, hkp_text(&h)));
                }
                let Some(state) = tlv_byte(body, hap::t::STATE) else {
                    progress(&format!(
                        "pair-setup body is not HomeKit TLV8 ({} bytes): legacy AirPlay pairing, which hap.rs does not do. Try --profile hk-mirror or hk-audio",
                        body.len()
                    ));
                    return Reply::status("501 Not Implemented");
                };
                if state == 1 {
                    let method = tlv_byte(body, hap::t::METHOD).unwrap_or(0);
                    let flags = hap::tlv_get(&hap::tlv_decode(body), hap::t::FLAGS).map(|f| f.iter().rev().fold(0u32, |a, b| (a << 8) | *b as u32)).unwrap_or(0);
                    progress(&format!(
                        "pair-setup M1 received: method {method}{}, flags 0x{flags:x}{}",
                        match method {
                            0 => " (normal)",
                            1 => " (MFi)",
                            _ => "",
                        },
                        if flags & 0x10 != 0 { " (transient)" } else { "" }
                    ));
                    if c.full_pairing() {
                        if flags & 0x10 != 0 {
                            progress("the iPhone chose TRANSIENT pairing although bit 48 is off: try the next step in docs/car/airplay-pair-test.md");
                        } else {
                            progress(&format!("full (non-transient) pair-setup started: the PIN is {}", c.pin));
                        }
                    }
                }
                let d = self.pairing.setup(body);
                let mut phone = String::new();
                for l in self.pairing.log.drain(..) {
                    if let Some(p) = l.strip_prefix("pair-setup M5: phone ").and_then(|r| r.strip_suffix(" paired")) {
                        phone = p.to_string();
                    }
                    log(&format!("{}: hap: {l}", self.peer));
                }
                let (reply, switch) = done_parts(d);
                match (state, tlv_byte(&reply, hap::t::ERROR)) {
                    (1, None) => progress("pair-setup M2 sent (salt + SRP public key)"),
                    (3, None) => progress(&format!("pair-setup M1 ... M4 OK (SRP proof correct, PIN {} accepted)", c.pin)),
                    (5, None) => {
                        progress("pair-setup M5/M6 OK (normal pairing finished: Ed25519 long-term keys exchanged)");
                        progress(&format!("iPhone pairing identifier {phone} stored in {}", crate::state("paired-phones").display()));
                    }
                    (s, Some(e)) => progress(&format!(
                        "pair-setup M{s} FAILED (error {e}){}",
                        match s {
                            3 => format!(": wrong proof. The iPhone used another PIN than {} (did it ask for one? without asking it uses 3939)", c.pin),
                            5 => ": the iPhone's M5 (its long-term key and signature) was not accepted".into(),
                            _ => String::new(),
                        }
                    )),
                    (s, None) => progress(&format!("pair-setup state {s} answered")),
                }
                if switch.is_some() {
                    progress("transient pairing: switching to the encrypted channel (no pair-verify expected)");
                    self.via = "transient pair-setup";
                }
                Reply { switch, ..Reply::octets(reply) }
            }
            ("POST", "/pair-verify") => {
                let Some(state) = tlv_byte(body, hap::t::STATE) else {
                    progress(&format!("pair-verify body is not HomeKit TLV8 ({} bytes, starts {}): legacy AirPlay pairing", body.len(), hex_short(body, 4)));
                    return Reply::status("501 Not Implemented");
                };
                if state == 1 {
                    if let Some(h) = header(head, "X-Apple-HKP") {
                        log(&format!("{}: pair-verify X-Apple-HKP: {h} ({})", self.peer, hkp_text(&h)));
                    }
                }
                let d = self.pairing.verify(body);
                let mut known = None;
                for l in self.pairing.log.drain(..) {
                    if l.starts_with("pair-verify M3: phone ") {
                        if l.ends_with(" verified") {
                            known = Some(true);
                        } else if l.contains("not known") {
                            known = Some(false);
                        }
                    }
                    log(&format!("{}: hap: {l}", self.peer));
                }
                let (reply, switch) = done_parts(d);
                match (state, tlv_byte(&reply, hap::t::ERROR)) {
                    (1, None) => progress("pair-verify M1 received, M2 sent (signed with this receiver's long-term key)"),
                    (3, None) => match known {
                        Some(true) => progress(&format!("pair-verify OK: the iPhone's signature matches the key stored at pair-setup (M3 checked, M4 sent; connection {})", self.peer)),
                        _ => progress(&format!(
                            "pair-verify OK, but the iPhone is NOT in this computer's store ({}): its signature was not checked (accepted for the test; connection {})",
                            crate::state("paired-phones").display(),
                            self.peer
                        )),
                    },
                    (s, Some(e)) => progress(&format!("pair-verify M{s} FAILED (error {e})")),
                    (s, None) => progress(&format!("pair-verify state {s} answered")),
                }
                if switch.is_some() {
                    self.via = "pair-verify";
                }
                Reply { switch, ..Reply::octets(reply) }
            }
            ("POST", "/pair-setup-pin") => {
                progress("pair-setup-pin: the iPhone chose the OLD AirPlay 1 PIN pairing (SRP-2048/SHA-1), which hap.rs does not do: try the next step in docs/car/airplay-pair-test.md");
                Reply::status("501 Not Implemented")
            }
            ("POST", "/pair-pin-start") => {
                progress(&format!("pair-pin-start: the iPhone asks this receiver to show a PIN. PIN = {}", c.pin));
                let line = "=".repeat(52);
                log(&format!("{line}\n   ENTER THIS PIN ON THE IPHONE:   {}\n{line}", c.pin));
                Reply::ok()
            }
            ("POST", "/fp-setup") | ("POST", "/fp-setup2") => {
                progress("fp-setup requested (FairPlay). This test has no FairPlay, so iOS stops here: expected");
                Reply::status("501 Not Implemented")
            }
            ("POST", "/auth-setup") => {
                progress("auth-setup requested (MFi-SAP, the wired-style check). Not answered here");
                Reply::status("501 Not Implemented")
            }
            ("SETUP", _) => self.setup(body),
            ("RECORD", _) => {
                progress("RECORD received");
                Reply { extra: vec!["Audio-Latency: 0".into()], ..Reply::ok() }
            }
            ("GET_PARAMETER", _) => {
                if String::from_utf8_lossy(body).contains("volume") {
                    Reply { ctype: "text/parameters", body: b"volume: -20.000000\r\n".to_vec(), ..Reply::ok() }
                } else {
                    Reply::ok()
                }
            }
            ("OPTIONS", _) => Reply {
                extra: vec!["Public: ANNOUNCE, SETUP, RECORD, PAUSE, FLUSH, FLUSHBUFFERED, TEARDOWN, OPTIONS, POST, GET, PUT, GET_PARAMETER, SET_PARAMETER, SETPEERS, SETPEERSX, SETRATEANCHORTIME".into()],
                ..Reply::ok()
            },
            ("TEARDOWN", _) => {
                progress("TEARDOWN received (the iPhone ended the session)");
                Reply::ok()
            }
            ("SET_PARAMETER", _) | ("SETPEERS", _) | ("SETPEERSX", _) | ("FLUSH", _) | ("FLUSHBUFFERED", _) | ("SETRATEANCHORTIME", _) | ("POST", "/feedback") | ("POST", "/command") | ("POST", "/audioMode") => {
                progress(&format!("{method} {path_only} answered 200"));
                Reply::ok()
            }
            _ => {
                progress(&format!("{method} {path_only}: not handled, answered 501"));
                Reply::status("501 Not Implemented")
            }
        }
    }

    /// SETUP: session (no `streams`) -> eventPort/timingPort; streams -> a data/control port each.
    /// The ports are listeners that only log, so the log shows whether iOS goes on to use them.
    fn setup(&mut self, body: &[u8]) -> Reply {
        let (keys, types) = bplist::keys_and_stream_types(body).unwrap_or_default();
        let ip = self.local_ip;
        if keys.iter().any(|k| k == "streams") {
            progress(&format!("SETUP (streams) received: stream types {types:?} (110 = screen, 96 = realtime audio, 103 = buffered audio)"));
            let streams: Vec<V> = types
                .iter()
                .map(|t| {
                    let data = if *t == 96 { udp_sink(ip, format!("stream {t} data")) } else { tcp_sink(ip, format!("stream {t} data")) };
                    let control = udp_sink(ip, format!("stream {t} control"));
                    dict(vec![("type", V::Int(*t)), ("dataPort", V::Int(data as i64)), ("controlPort", V::Int(control as i64)), ("audioBufferSize", V::Int(8_388_608))])
                })
                .collect();
            Reply::plist(bplist::encode(&dict(vec![("streams", V::Arr(streams))])))
        } else {
            progress(&format!("SETUP received: keys {keys:?}"));
            if keys.iter().any(|k| k == "ekey") {
                progress("SETUP carries ekey/eiv (FairPlay-wrapped stream key): cannot be unwrapped here, expected");
            }
            let event = tcp_sink(ip, "event channel".into());
            let timing = udp_sink(ip, "timing".into());
            Reply::plist(bplist::encode(&dict(vec![("eventPort", V::Int(event as i64)), ("timingPort", V::Int(timing as i64))])))
        }
    }
}

fn connection(mut s: TcpStream) {
    let n = CONNS.fetch_add(1, Ordering::SeqCst) + 1;
    let c = CFG.get().unwrap();
    let peer = s.peer_addr().map(|a| a.to_string()).unwrap_or_default();
    let local_ip = s.local_addr().map(|a| a.ip()).unwrap_or(IpAddr::from([0u8, 0, 0, 0]));
    progress(&format!("iPhone connected from {peer} (connection #{n})"));
    let _ = s.set_read_timeout(Some(Duration::from_secs(300)));
    let start = Instant::now();
    let mut conn = Conn {
        peer: format!("#{n}"),
        local_ip,
        pairing: hap::Pairing::new(&c.pair_id, c.seed, &c.pin, known_phone, remember_phone, None, random),
        encrypted: false,
        first_encrypted: true,
        last: "connected, no request".into(),
        via: "",
    };
    let mut channel: Option<hap::Channel> = None;
    let mut raw: Vec<u8> = Vec::new(); // as received
    let mut buf: Vec<u8> = Vec::new(); // plain text
    let mut tmp = vec![0u8; 65536];
    let mut requests = 0;
    let mut why_end = "the iPhone closed the connection".to_string();
    'outer: loop {
        match s.read(&mut tmp) {
            Ok(0) => break,
            Ok(k) => raw.extend_from_slice(&tmp[..k]),
            Err(e) => {
                why_end = format!("read ended: {e}");
                break;
            }
        }
        match channel.as_mut() {
            Some(ch) => match ch.decrypt(&mut raw) {
                Ok(p) => buf.extend_from_slice(&p),
                Err(()) => {
                    progress(&format!("#{n}: encrypted data does NOT decrypt (key or nonce mismatch): {}", hex_short(&raw, 64)));
                    why_end = "encrypted data does not decrypt".into();
                    break;
                }
            },
            None => buf.append(&mut raw),
        }
        loop {
            if buf.is_empty() {
                break;
            }
            if !is_request(&buf) {
                if buf.len() < 16 && !buf.contains(&b'\n') {
                    break; // a request line still arriving
                }
                log(&format!(
                    "#{n}: {} bytes that are not a request{}: {}",
                    buf.len(),
                    if channel.is_none() { " (encrypted already? then the switch point differs)" } else { "" },
                    hex_short(&buf, 96)
                ));
                buf.clear();
                break;
            }
            let Some(end) = find(&buf, b"\r\n\r\n") else { break };
            let head = String::from_utf8_lossy(&buf[..end]).to_string();
            let total = end + 4 + header(&head, "Content-Length").and_then(|v| v.parse::<usize>().ok()).unwrap_or(0);
            if buf.len() < total {
                break;
            }
            let body = buf[end + 4..total].to_vec();
            buf.drain(..total);
            requests += 1;
            let mut w = head.split(' ');
            let (method, path) = (w.next().unwrap_or("").to_string(), w.next().unwrap_or("").to_string());
            let proto = if head.lines().next().unwrap_or("").ends_with("HTTP/1.1") { "HTTP/1.1" } else { "RTSP/1.0" };
            let enc = if channel.is_some() { " (decrypted)" } else { "" };
            log(&format!("#{n}: request {requests}{enc} after {} ms:\n{}\n  body {} bytes, {}", start.elapsed().as_millis(), head, body.len(), body_text(&path, &body)));
            conn.last = format!("{method} {path}");
            let r = conn.handle(&method, &path, &head, &body);
            let mut reply = format!("{proto} {}\r\nContent-Length: {}\r\nServer: AirTunes/{}\r\n", r.status, r.body.len(), c.srcvers);
            if !r.ctype.is_empty() {
                reply.push_str(&format!("Content-Type: {}\r\n", r.ctype));
            }
            if let Some(cs) = header(&head, "CSeq") {
                reply.push_str(&format!("CSeq: {cs}\r\n"));
            }
            for e in &r.extra {
                reply.push_str(&format!("{e}\r\n"));
            }
            reply.push_str("\r\n");
            log(&format!("#{n}: reply{enc}: {}\n  body {} bytes, {}", reply.trim_end(), r.body.len(), body_text(&path, &r.body)));
            let mut out = reply.into_bytes();
            out.extend_from_slice(&r.body);
            let out = match channel.as_mut() {
                Some(ch) => ch.encrypt(&out),
                None => out,
            };
            if let Err(e) = s.write_all(&out) {
                why_end = format!("write failed: {e}");
                break 'outer;
            }
            if let Some(secret) = r.switch {
                channel = Some(hap::Channel::accessory(&secret));
                conn.encrypted = true;
                if conn.via.is_empty() {
                    progress(&format!("encrypted channel up (connection #{n})"));
                } else {
                    progress(&format!("encrypted channel up after {} (connection #{n})", conn.via));
                }
                // Anything already received after the pairing reply is encrypted.
                raw.append(&mut buf);
                if let Some(ch) = channel.as_mut() {
                    match ch.decrypt(&mut raw) {
                        Ok(p) => buf.extend_from_slice(&p),
                        Err(()) => {
                            progress(&format!("#{n}: encrypted data does NOT decrypt right after the switch"));
                            why_end = "encrypted data does not decrypt".into();
                            break 'outer;
                        }
                    }
                }
            }
        }
    }
    log(&format!("#{n}: closed after {requests} request(s), {} ms: {why_end}", start.elapsed().as_millis()));
    progress(&format!("stopped at: {} (connection #{n}, {why_end})", conn.last));
}

// ---------- advertising: system tools (macOS dns-sd, Linux avahi) or our own responder ----------

enum Advert {
    /// A system tool (`dns-sd -R` or `avahi-publish-service`) under a small POSIX shell that also stops
    /// it when our stdin pipe closes, so a crash or `kill -9` of this program cannot leave it running.
    /// The tool runs in the background of that shell, which ignores Ctrl-C for it; the trap stops it.
    Child(String, Child),
    Own(Arc<mdns::Responder>),
}

fn run_tool(label: String, argv: Vec<String>) -> io::Result<Advert> {
    let script = "trap 'kill $c 2>/dev/null; exit 0' INT TERM HUP\n\"$@\" &\nc=$!\nread _\nkill $c 2>/dev/null\nwait\n";
    let mut child = Command::new("/bin/sh").arg("-c").arg(script).arg("sh").args(&argv).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
    let outs: Vec<Box<dyn Read + Send>> = [child.stdout.take().map(|o| Box::new(o) as Box<dyn Read + Send>), child.stderr.take().map(|o| Box::new(o) as Box<dyn Read + Send>)]
        .into_iter()
        .flatten()
        .collect();
    for out in outs {
        let label = label.clone();
        std::thread::spawn(move || {
            for line in BufReader::new(out).lines().map_while(Result::ok) {
                if line.contains("now registered and active") || line.contains("Established under name") {
                    progress(&format!("Bonjour: {label} advertised ({})", line.trim()));
                } else if !line.trim().is_empty() {
                    log(&format!("{label}: {line}"));
                }
            }
        });
    }
    Ok(Advert::Child(label, child))
}

fn stop_advert(a: Advert) {
    match a {
        Advert::Own(r) => r.goodbye(),
        Advert::Child(label, mut ch) => {
            drop(ch.stdin.take()); // the shell's `read` ends and it stops the tool
            let t = Instant::now();
            while t.elapsed() < Duration::from_secs(3) {
                if let Ok(Some(_)) = ch.try_wait() {
                    log(&format!("{label}: stopped"));
                    return;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            let _ = ch.kill();
            let _ = ch.wait();
            log(&format!("{label}: had to be killed; check that dns-sd / avahi-publish-service is gone"));
        }
    }
}

fn in_path(prog: &str) -> bool {
    std::env::var_os("PATH").is_some_and(|p| std::env::split_paths(&p).any(|d| d.join(prog).is_file()))
}

// ---------- Ctrl-C ----------

#[cfg(unix)]
fn install_stop_handler() {
    extern "C" fn on_signal(_: libc::c_int) {
        STOP.store(true, Ordering::SeqCst);
    }
    unsafe {
        let h = on_signal as extern "C" fn(libc::c_int) as libc::sighandler_t;
        libc::signal(libc::SIGINT, h);
        libc::signal(libc::SIGTERM, h);
        libc::signal(libc::SIGHUP, h);
    }
}

#[cfg(windows)]
fn install_stop_handler() {
    // kernel32's SetConsoleCtrlHandler: Ctrl-C sets STOP so the goodbye and the summary still happen.
    #[link(name = "kernel32")]
    extern "system" {
        fn SetConsoleCtrlHandler(handler: Option<unsafe extern "system" fn(u32) -> i32>, add: i32) -> i32;
    }
    unsafe extern "system" fn on_ctrl(_: u32) -> i32 {
        STOP.store(true, Ordering::SeqCst);
        1
    }
    unsafe {
        SetConsoleCtrlHandler(Some(on_ctrl), 1);
    }
}

#[cfg(not(any(unix, windows)))]
fn install_stop_handler() {}

// ---------- main ----------

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let opt = |name: &str| -> Option<String> { args.iter().position(|a| a == name).and_then(|i| args.get(i + 1).cloned()) };
    let flag = |name: &str| args.iter().any(|a| a == name);
    if flag("--help") || flag("-h") {
        println!("{USAGE}");
        return;
    }
    if let Some(f) = opt("--decode") {
        let b = fs::read(&f).expect("cannot read the file");
        println!("{}", bplist::to_text(&b).unwrap_or_else(|| "not a binary plist".into()));
        return;
    }
    let state_dir = match opt("--state-dir") {
        Some(d) => PathBuf::from(d),
        None => Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("build").join("airplay-pair-test"),
    };
    fs::create_dir_all(&state_dir).expect("cannot create the state directory");
    STATE_DIR.set(state_dir.clone()).ok();
    if flag("--forget-phones") {
        let f = state("paired-phones");
        match fs::remove_file(&f) {
            Ok(()) => println!("deleted {} (this computer no longer knows any iPhone)", f.display()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => println!("nothing to delete: {} does not exist", f.display()),
            Err(e) => println!("cannot delete {}: {e}", f.display()),
        }
        return;
    }

    let profile = opt("--profile").unwrap_or_else(|| "hk-mirror".into());
    let (mut features, def_srcvers, def_flags) = match profile.as_str() {
        "hk-mirror" => ((0x405C_4A80u32, 0x1C340u32), "366.0", 0x4u32),
        "hk-audio" => ((0x405C_4A00, 0x1C340), "366.0", 0x4),
        "legacy-mirror" => ((0x5A7F_FEE6, 0), "220.68", 0x4),
        // hk-mirror without bit 48 (SupportsTransientPairing): iOS has to do full pairing.
        "hk-pin" => ((0x405C_4A80, 0xC340), "366.0", 0xC),
        "hk-full" => ((0x405C_4A80, 0xC340), "366.0", 0x4),
        p => {
            eprintln!("unknown profile {p}\n{USAGE}");
            std::process::exit(2);
        }
    };
    if let Some(f) = opt("--features") {
        let mut it = f.split(',');
        let lo = it.next().and_then(parse_u32);
        let hi = it.next().map(parse_u32).unwrap_or(Some(0));
        match (lo, hi) {
            (Some(lo), Some(hi)) => features = (lo, hi),
            _ => {
                eprintln!("bad --features {f}");
                std::process::exit(2);
            }
        }
    }
    let device_id = kept("device-id", || {
        let mut m = [0u8; 6];
        random(&mut m);
        m[0] = (m[0] & 0xfe) | 0x02; // locally administered, not this computer's own address
        m.iter().map(|x| format!("{x:02X}")).collect::<Vec<_>>().join(":")
    });
    let pi = kept("pi", uuid);
    let gid = kept("gid", uuid);
    let seed = kept_seed();
    let pk = ed25519_dalek::SigningKey::from_bytes(&seed).verifying_key().to_bytes();
    let pair_id = match opt("--pair-id").as_deref() {
        Some("pi") => pi.clone(),
        Some("deviceid") | None => device_id.clone(),
        Some(x) => {
            eprintln!("bad --pair-id {x}");
            std::process::exit(2);
        }
    };
    let cfg = Config {
        port: opt("--port").and_then(|p| p.parse().ok()).unwrap_or(7100),
        name: opt("--name").unwrap_or_else(|| "WCP Test".into()),
        features,
        flags: opt("--flags").and_then(|f| parse_u32(&f)).unwrap_or(def_flags),
        model: opt("--model").unwrap_or_else(|| "AppleTV3,2".into()),
        srcvers: opt("--srcvers").unwrap_or_else(|| def_srcvers.into()),
        pin: opt("--pin").unwrap_or_else(|| "3939".into()),
        device_id,
        pi,
        gid,
        pair_id,
        seed,
        pk,
        raop: !flag("--no-raop"),
    };
    if let Some(f) = opt("--dump-info") {
        fs::write(&f, info_plist(&cfg)).expect("cannot write");
        return;
    }
    let mdns_mode = if flag("--no-advertise") {
        "none".to_string()
    } else {
        match opt("--mdns").as_deref().unwrap_or("auto") {
            "auto" if cfg!(target_os = "macos") => "dns-sd".into(),
            "auto" if cfg!(target_os = "linux") && in_path("avahi-publish-service") => "avahi".into(),
            "auto" => "builtin".into(),
            m @ ("builtin" | "dns-sd" | "avahi" | "none") => m.to_string(),
            m => {
                eprintln!("bad --mdns {m}\n{USAGE}");
                std::process::exit(2);
            }
        }
    };
    let _ = private_write(&state("pk.hex"), format!("{}\n", hex(&cfg.pk)).as_bytes());
    let log_path = state(&format!("{}.log", wall(true)));
    *LOG.lock().unwrap() = OpenOptions::new().create(true).append(true).open(&log_path).ok();

    // Listeners: IPv6 and IPv4 (on some systems the IPv6 one already covers both).
    let mut listeners = Vec::new();
    match TcpListener::bind(("::", cfg.port)) {
        Ok(l) => listeners.push(("IPv6", l)),
        Err(e) => log(&format!("IPv6 listen on port {} failed: {e}", cfg.port)),
    }
    match TcpListener::bind(("0.0.0.0", cfg.port)) {
        Ok(l) => listeners.push(("IPv4", l)),
        Err(e) if e.kind() == io::ErrorKind::AddrInUse && !listeners.is_empty() => log("IPv4: covered by the IPv6 listener (dual-stack)"),
        Err(e) => log(&format!("IPv4 listen on port {} failed: {e}", cfg.port)),
    }
    if listeners.is_empty() {
        eprintln!("cannot listen on port {}: in use? Try --port", cfg.port);
        std::process::exit(1);
    }

    log("airplay_pair_test: AirPlay pairing test receiver (no FairPlay, no picture expected). Times are UTC.");
    log(&format!("name \"{}\", port {}, profile {profile}, features {}, flags 0x{:X}, model {}, srcvers {}", cfg.name, cfg.port, cfg.features_txt(), cfg.flags, cfg.model, cfg.srcvers));
    log(&format!("deviceid {}, pi {}, pairing identifier {}", cfg.device_id, cfg.pi, cfg.pair_id));
    log(&format!("pk {} (also in {})", hex(&cfg.pk), state("pk.hex").display()));
    log(&format!("PIN {} (if the iPhone asks for a code)", cfg.pin));
    if cfg.full_pairing() {
        let n = stored_phones();
        log(&format!(
            "full pairing mode: bit 48 (transient pairing) is off, status flags 0x{:X}{}. Expected: pair-setup M1-M6, then pair-verify",
            cfg.flags,
            if cfg.flags & 0x8 != 0 { " (bit 3: PIN required)" } else { "" }
        ));
        log(&format!("stored iPhone pairings: {n}, in {}", state("paired-phones").display()));
        log("  to make this computer forget them: run again with --forget-phones (or delete that file)");
    }
    log(&format!("log file {}", log_path.display()));
    if CFG.set(cfg).is_err() {
        unreachable!();
    }
    let cfg = CFG.get().unwrap();

    for (fam, l) in listeners {
        log(&format!("listening on TCP port {} ({fam})", cfg.port));
        std::thread::spawn(move || {
            for c in l.incoming() {
                match c {
                    Ok(s) => {
                        std::thread::spawn(move || connection(s));
                    }
                    Err(e) => log(&format!("accept failed: {e}")),
                }
            }
        });
    }

    install_stop_handler();
    std::thread::spawn(|| {
        for line in io::stdin().lock().lines().map_while(Result::ok) {
            if line.trim().eq_ignore_ascii_case("q") {
                STOP.store(true, Ordering::SeqCst);
            }
        }
    });

    let mut adverts: Vec<Advert> = Vec::new();
    let services: Vec<(String, &str, Vec<String>)> = {
        let mut v = vec![(cfg.name.clone(), "_airplay._tcp", cfg.airplay_txt())];
        if cfg.raop {
            v.push((cfg.raop_name(), "_raop._tcp", cfg.raop_txt()));
        }
        v
    };
    match mdns_mode.as_str() {
        "dns-sd" | "avahi" => {
            for (inst, kind, txt) in &services {
                let mut argv: Vec<String> = if mdns_mode == "dns-sd" {
                    vec!["/usr/bin/dns-sd".into(), "-R".into(), inst.clone(), kind.to_string(), "local".into(), cfg.port.to_string()]
                } else {
                    vec!["avahi-publish-service".into(), inst.clone(), kind.to_string(), cfg.port.to_string()]
                };
                argv.extend(txt.iter().cloned());
                match run_tool(format!("{mdns_mode} {kind}"), argv) {
                    Ok(a) => adverts.push(a),
                    Err(e) => log(&format!("cannot run {mdns_mode}: {e}")),
                }
            }
        }
        "builtin" => {
            let ip = match opt("--ip").map(|s| s.parse::<Ipv4Addr>()) {
                Some(Ok(a)) => Some(a),
                Some(Err(_)) => {
                    eprintln!("bad --ip");
                    std::process::exit(2);
                }
                None => lan_ipv4(),
            };
            match ip {
                None => log("mDNS: no LAN IPv4 address found; give it with --ip A.B.C.D"),
                Some(ip) => {
                    log(&format!("mDNS: using this computer's address {ip} (if that is not the Wi-Fi address, e.g. a VPN or virtual adapter, restart with --ip <Wi-Fi IPv4>)"));
                    let host = format!("wcp-test-{}.local", cfg.device_id.replace(':', "")[8..].to_ascii_lowercase());
                    let svcs = services.iter().map(|(i, k, t)| mdns::Service { instance: i.clone(), kind: k.to_string(), txt: t.clone() }).collect();
                    match mdns::Responder::start(ip, host, cfg.port, svcs) {
                        Ok(r) => adverts.push(Advert::Own(r)),
                        Err(e) => log(&format!("mDNS: cannot use UDP 5353 on {ip}: {e}")),
                    }
                }
            }
        }
        _ => log("not advertising (--mdns none)"),
    }
    log("ready. On the iPhone: Control Center -> Screen Mirroring (or AirPlay audio) -> choose the name above. Stop with Ctrl-C, or q + Enter.");

    let mut warned = false;
    while !STOP.load(Ordering::SeqCst) {
        std::thread::sleep(Duration::from_millis(200));
        if !warned {
            for a in adverts.iter_mut() {
                if let Advert::Child(label, ch) = a {
                    if let Ok(Some(st)) = ch.try_wait() {
                        log(&format!("{label} ended early ({st}); the iPhone will not see the receiver"));
                        warned = true;
                    }
                }
            }
        }
    }
    log("stopping");
    for a in adverts {
        stop_advert(a);
    }
    let m = MILESTONES.lock().unwrap_or_else(|e| e.into_inner()).clone();
    log("summary of what happened (first occurrence of each step):");
    if !m.iter().any(|x| x.starts_with("iPhone connected")) {
        log("  the iPhone never connected (not in its list? firewall? same Wi-Fi? wrong --ip?)");
    }
    for x in &m {
        log(&format!("  {x}"));
    }
    log(&format!("log file {}", log_path.display()));
    let _ = io::stdout().flush();
    std::process::exit(0);
}

