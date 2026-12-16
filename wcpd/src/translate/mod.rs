//! `wcpd --translate`: wireless CarPlay towards the iPhone, wired-style AirPlay towards the radio's own
//! `carplayd` (TCP 5000). Design, sources and what is inferred: docs/design/translator-design.md.
//!
//! Per iPhone control connection (port 7000):
//! - pairing (`/pair-setup`, `/pair-verify`) with `hap.rs`, exactly as the listen test does (probe.rs);
//! - after pairing, ChaCha20-Poly1305 frames (`hap::Channel`);
//! - `/info` answered here (info.rs), `/fp-setup` refused, `disableBluetooth` answered here;
//! - everything else forwarded to the radio on one plain RTSP connection, with the session and stream
//!   SETUPs rewritten so every data path runs through the translator (media.rs, events.rs);
//! - `/auth-setup` (MFi-SAP, what replaces FairPlay in CarPlay) relayed to the radio's own `/auth-setup`,
//!   so the Apple chip stays with the radio's `mfid` (or answered with mfi.rs if `WCP_AUTH=chip`).
//!
//! Wired CarPlay always wins (radio.rs `Guard`): no connection to carplayd while a cable iPhone, `usb0` in use (link up) or
//! another client is there, or while the Wi-Fi dongle is missing; a running wireless session is torn down
//! within about 0.5 s when that changes.
pub mod audio;
pub mod audio_session;
pub mod codec;
pub mod events;
pub mod info;
pub mod keys;
pub mod media;
pub mod plist;
pub mod radio;
pub mod rtsp;
pub mod stats;
pub mod transcode;
pub mod vmf;

use crate::airplay::Profile;
use media::{tcp_phone, udp_phone, udp_radio, AudioRelay, Stats};
use plist::Value;
use radio::{Block, Guard, RadioControl, RadioLink};
use rtsp::Msg;
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

/// Set when wcpd is stopping (TERM or INT, `stop`): no new wireless session starts, and a start still waiting for
/// the radio gives up (vmf.rs `wait`), so its own undo runs.
pub static STOPPING: AtomicBool = AtomicBool::new(false);
/// Set while the radio is in standby (the car switched off; power.rs, `standby`): no new wireless session starts, and
/// a start still waiting for the radio gives up, as with STOPPING. Unlike STOPPING it is cleared again on wake.
pub static STANDBY: AtomicBool = AtomicBool::new(false);
/// The running translator (set once by `start`), for `stop`.
static SHARED: OnceLock<Arc<Shared>> = OnceLock::new();

pub fn log(m: &str) {
    crate::probe::log(&format!("[translate] {m}"));
    println!("[translate] {m}");
}

/// Into the translator log only, not stdout (wcpd.log): for the frequent `stat` lines (stats.rs), so they are
/// not stored twice in the radio's small /tmp.
pub fn log_file(m: &str) {
    crate::probe::log(&format!("[translate] {m}"));
}

/// Control requests logged in full before only a count is kept (the iPhone's `/feedback` comes every ~2 s).
const FEEDBACK_LOGGED: u64 = 3;

const PLIST: &str = "application/x-apple-binary-plist";

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Auth {
    /// The iPhone's `/auth-setup` body goes to the radio's own `/auth-setup` (its `mfid` and chip answer).
    Relay,
    /// Answered here with the Apple chip through mfi.rs (fallback; contends with `mfid` for the chip).
    Chip,
}

pub struct Config {
    pub iface: String,
    pub name: String,
    pub ipv4: String,
    pub radio: SocketAddr,
    pub port: u16,
    pub auth: Auth,
    pub guard_root: PathBuf,
    pub hook: Option<String>,
    pub display: info::Display,
    /// WCP_RADIO_HOOK=vmf settings (vmf.rs).
    pub vmf: vmf::Settings,
    /// Where stats.rs reads `proc/...` (WCP_STAT_ROOT, default `/`) and how often it writes a `stat` line
    /// (WCP_STAT_SECS, 1..=60, default 2).
    pub stat_root: PathBuf,
    pub stat_every: Duration,
    /// Audio preset (audio.rs): WCP_AUDIO_FILE, WCP_AUDIO, or `wcp-audio.txt` in WCP_CARD_DIR; default `pcm`.
    pub audio: audio::AudioConfig,
}

impl Config {
    /// Defaults for the radio; the environment overrides: WCP_RADIO (127.0.0.1:5000), WCP_TRANSLATE_PORT
    /// (7000), WCP_AUTH (relay|chip), WCP_GUARD_ROOT (/), WCP_RADIO_HOOK (unset or `passive` = passive, `vmf` = the
    /// radio's own start by VMF messages (vmf.rs, WCP_VMF_* settings), anything else = a program run with begin/end).
    pub fn from_env(iface: &str) -> Config {
        Config::from_lookup(iface, |k| std::env::var(k).ok())
    }

    /// The same settings from any source (the Bluetooth flow passes its `ap.env`, then the environment).
    pub fn from_lookup(iface: &str, get: impl Fn(&str) -> Option<String>) -> Config {
        let env = |k: &str| get(k).filter(|v| !v.is_empty());
        Config {
            iface: iface.into(),
            name: env("WCP_NAME").unwrap_or_else(|| "RCD330 AIR".into()),
            ipv4: env("WCP_IP").unwrap_or_else(|| "192.168.43.1".into()),
            radio: env("WCP_RADIO").and_then(|v| v.parse().ok()).unwrap_or_else(|| SocketAddr::from(([127, 0, 0, 1], 5000))),
            port: env("WCP_TRANSLATE_PORT").and_then(|v| v.parse().ok()).unwrap_or(crate::probe::PORT),
            auth: if env("WCP_AUTH").as_deref() == Some("chip") { Auth::Chip } else { Auth::Relay },
            guard_root: env("WCP_GUARD_ROOT").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/")),
            hook: env("WCP_RADIO_HOOK"),
            display: info::Display::default(),
            vmf: vmf::Settings::from_lookup(&env),
            stat_root: env("WCP_STAT_ROOT").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/")),
            stat_every: Duration::from_secs(env("WCP_STAT_SECS").and_then(|v| v.parse().ok()).filter(|v| (1..=60).contains(v)).unwrap_or(2)),
            audio: audio::load(&|k| env(k)),
        }
    }

    fn guard(&self) -> Guard {
        Guard { root: self.guard_root.clone(), iface: self.iface.clone(), airplay_port: self.radio.port() }
    }
}

struct Active {
    id: u64,
    phone: TcpStream,
}

struct Shared {
    cfg: Config,
    /// Local ports of our own connections to carplayd's AirPlay port (never "someone else's session").
    ours: Mutex<Vec<u16>>,
    profile: Profile,
    ident: info::Identity,
    radio_info: Mutex<Option<Value>>,
    control: Mutex<Box<dyn RadioControl>>,
    active: Mutex<Option<Active>>,
    next: AtomicU64,
}

impl Shared {
    /// Become the one wireless session; an older one is ended first (its connection is shut down and its
    /// thread tears its radio session down).
    fn claim(&self, id: u64, phone: &TcpStream) -> Result<(), String> {
        let start = Instant::now();
        loop {
            {
                let mut g = self.active.lock().unwrap_or_else(|e| e.into_inner());
                match g.as_ref() {
                    None => {
                        *g = Some(Active { id, phone: phone.try_clone().map_err(|e| e.to_string())? });
                        return Ok(());
                    }
                    Some(a) if a.id == id => return Ok(()),
                    Some(a) => {
                        if start.elapsed() < Duration::from_millis(60) {
                            log(&format!("session {id}: ending the older wireless session {} first", a.id));
                        }
                        let _ = a.phone.shutdown(std::net::Shutdown::Both);
                    }
                }
            }
            if start.elapsed() > Duration::from_secs(5) {
                return Err("the older session did not end".into());
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn our_ports(&self) -> Vec<u16> {
        self.ours.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn release(&self, id: u64) {
        let mut g = self.active.lock().unwrap_or_else(|e| e.into_inner());
        if g.as_ref().is_some_and(|a| a.id == id) {
            *g = None;
        }
    }
}

/// Announce (mDNS, `/info` identity, as the listen test does) and serve iPhones on a background thread.
/// Returns what the Bluetooth side tells the iPhone (iAP2 0x4301: port, device ID, public key).
pub fn start(cfg: Config, profile: Profile, profile_from: &str, notes: &[String], log_path: &str) -> std::io::Result<crate::proto::AirPlayInfo> {
    let (p, adv) = crate::probe::advertise(&cfg.iface, &cfg.name, &cfg.ipv4, &profile, profile_from, notes, true, log_path);
    let ident = info::Identity { device_id: p.info.device_id.clone(), name: cfg.name.clone(), pk: adv.key, pi: adv.pi, txt: adv.txt };
    let control: Box<dyn RadioControl> = match cfg.hook.as_deref() {
        Some("vmf") => Box::new(vmf::VmfControl::start(&cfg)),
        None | Some("passive") => Box::new(radio::Passive),
        Some(h) => Box::new(radio::Hook { program: h.to_string(), timeout: Duration::from_secs(20) }),
    };
    log(&format!(
        "translator: iPhone side port {}, radio {}, auth-setup {:?}, radio control {}, guard root {} (iface {})",
        cfg.port, cfg.radio, cfg.auth, control.name(), cfg.guard_root.display(), cfg.iface
    ));
    if cfg.audio.from != "default" || !cfg.audio.notes.is_empty() {
        log(&format!("translator: audio preset {}", cfg.audio.describe()));
        for n in &cfg.audio.notes {
            log(&format!("translator: audio: {n}"));
        }
    }
    let l = TcpListener::bind(("::", cfg.port)).or_else(|_| TcpListener::bind(("0.0.0.0", cfg.port)))?;
    let mut info = p.info;
    info.port = cfg.port as u32;
    let sh = Arc::new(Shared { cfg, ours: Mutex::new(Vec::new()), profile, ident, radio_info: Mutex::new(None), control: Mutex::new(control), active: Mutex::new(None), next: AtomicU64::new(1) });
    let _ = SHARED.set(sh.clone());
    log(&format!("translator: listening on port {}", sh.cfg.port));
    std::thread::spawn(move || {
        for c in l.incoming() {
            match c {
                Ok(s) => {
                    let sh = sh.clone();
                    std::thread::spawn(move || Conn::new(s, sh).run());
                }
                Err(e) => log(&format!("accept failed: {e}")),
            }
        }
    });
    Ok(info)
}

/// wcpd is stopping (main.rs, on TERM or INT): end the running wireless session the normal way and leave the radio as
/// the stock software expects it. The iPhone's connection is shut down, so its thread runs `end_session` (TEARDOWN to
/// carplayd, then `RadioControl::end`: with vmf, the HMI is told the phone has gone). Waits up to `max` for that,
/// then calls `end` once more (idempotent: with vmf it removes the plug-in's flag file) and lets the radio side
/// finish (vmf: the helper has sent everything). Nothing to do if the translator never started.
pub fn stop(max: Duration) {
    STOPPING.store(true, Ordering::SeqCst);
    let Some(sh) = SHARED.get() else { return };
    let t = Instant::now();
    let active = |sh: &Shared| sh.active.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(|a| a.id);
    if let Some(id) = active(sh) {
        log(&format!("stopping: ending wireless session {id}"));
        if let Some(a) = sh.active.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            let _ = a.phone.shutdown(std::net::Shutdown::Both);
        }
        while active(sh).is_some() && t.elapsed() < max {
            std::thread::sleep(Duration::from_millis(50));
        }
        match active(sh) {
            None => log(&format!("stopping: session {id} ended after {} ms", t.elapsed().as_millis())),
            Some(_) => log(&format!("stopping: session {id} did not end within {} s", max.as_secs())),
        }
    } else {
        log("stopping: no wireless session running");
    }
    // A thread stuck inside the radio control keeps its lock: then only the flag file goes (vmf), nothing is sent.
    let t = Instant::now();
    loop {
        if let Ok(mut c) = sh.control.try_lock() {
            c.end();
            c.finish();
            break;
        }
        if t.elapsed() > Duration::from_secs(1) {
            log("stopping: the radio control is busy; only the plug-in flag is removed");
            if sh.cfg.hook.as_deref() == Some("vmf") {
                let _ = std::fs::remove_file(&sh.cfg.vmf.flag);
            }
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    log("stopping: done");
}

/// The radio went to standby (`on`) or woke up again (power.rs `follow`; docs/design/translator-design.md "Standby").
/// Standby: a running wireless session ends the normal way, as in `stop` (the iPhone's connection is shut down, its
/// thread sends TEARDOWN to carplayd and runs `RadioControl::end`), waiting up to `max`; new sessions are refused until
/// the radio is awake again. The radio control and its VMF helper stay as they are (nothing is finished), so the next
/// session after the wake starts as usual. Waking only clears the mark; the iPhone may then connect again by itself.
pub fn standby(on: bool, max: Duration) {
    let was = STANDBY.swap(on, Ordering::SeqCst);
    if !on {
        if was {
            log("power: the radio is awake again: wireless sessions may start");
        }
        return;
    }
    if was {
        return;
    }
    log("power: the radio went to standby: no new wireless session until it wakes");
    let Some(sh) = SHARED.get() else { return };
    let t = Instant::now();
    let active = |sh: &Shared| sh.active.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(|a| a.id);
    let Some(id) = active(sh) else {
        log("power: no wireless session running");
        return;
    };
    log(&format!("power: ending wireless session {id} (standby)"));
    if let Some(a) = sh.active.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
        let _ = a.phone.shutdown(std::net::Shutdown::Both);
    }
    while active(sh).is_some() && t.elapsed() < max {
        std::thread::sleep(Duration::from_millis(50));
    }
    match active(sh) {
        None => log(&format!("power: session {id} ended after {} ms", t.elapsed().as_millis())),
        Some(_) => log(&format!("power: session {id} did not end within {} s", max.as_secs())),
    }
}

// ---------- one iPhone control connection ----------

struct Session {
    link: RadioLink,
    alive: Arc<AtomicBool>,
    stats: Arc<Stats>,
    events_connected: Arc<AtomicBool>,
    uri: String,
    torn_down: bool,
    /// The `opus` preset's audio streams (audio_session.rs); unused otherwise.
    audio: audio_session::AudioSess,
}

struct Conn {
    id: u64,
    sh: Arc<Shared>,
    s: TcpStream,
    peer: SocketAddr,
    chan: Option<crate::hap::Channel>,
    ikm: Option<Vec<u8>>,
    sess: Option<Session>,
    blocked: Arc<Mutex<Option<Block>>>,
    /// `/feedback` requests seen on this connection (only the first few are logged in full).
    feedback: u64,
    /// The current request is a routine one past its logging limit: its radio answer is not logged if 200.
    quiet: bool,
}

enum After {
    Nothing,
    Encrypt(crate::hap::Channel, Vec<u8>),
    EndSession,
}

fn plain_ip(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(IpAddr::V6(v6)),
        v4 => v4,
    }
}

/// "xxxxxxxx-xxxx-..." -> 16 bytes (the radio reads `sessionUUID` as data; iOS sends a string).
fn uuid_bytes(s: &str) -> Option<Vec<u8>> {
    let h: String = s.chars().filter(|c| *c != '-').collect();
    if h.len() != 32 {
        return None;
    }
    (0..32).step_by(2).map(|i| u8::from_str_radix(&h[i..i + 2], 16).ok()).collect()
}

fn reason_of(start: &str) -> String {
    start.splitn(3, ' ').nth(2).unwrap_or("").to_string()
}

impl Conn {
    fn new(s: TcpStream, sh: Arc<Shared>) -> Conn {
        let peer = s.peer_addr().unwrap_or_else(|_| SocketAddr::from(([0, 0, 0, 0], 0)));
        let peer = SocketAddr::new(plain_ip(peer.ip()), peer.port());
        let id = sh.next.fetch_add(1, Ordering::Relaxed);
        Conn { id, sh, s, peer, chan: None, ikm: None, sess: None, blocked: Arc::new(Mutex::new(None)), feedback: 0, quiet: false }
    }

    fn run(mut self) {
        log(&format!("[{}] connection from {}", self.id, self.peer));
        let _ = self.s.set_read_timeout(Some(Duration::from_secs(600)));
        keepalive(&self.s);
        let _ = self.s.set_nodelay(true);
        let mut pairing = crate::probe::pairing();
        let (mut raw, mut buf) = (Vec::new(), Vec::new());
        let mut tmp = [0u8; 16384];
        let mut requests = 0;
        'outer: loop {
            match self.s.read(&mut tmp) {
                Ok(0) => break,
                Ok(n) => raw.extend_from_slice(&tmp[..n]),
                Err(e) => {
                    log(&format!("[{}] read ended: {e}", self.id));
                    break;
                }
            }
            match self.chan.as_mut() {
                Some(c) => match c.decrypt(&mut raw) {
                    Ok(p) => buf.extend_from_slice(&p),
                    Err(()) => {
                        log(&format!("[{}] control data does not decrypt; closing", self.id));
                        break;
                    }
                },
                None => buf.append(&mut raw),
            }
            loop {
                let m = match Msg::take(&mut buf) {
                    Ok(Some(m)) => m,
                    Ok(None) => break,
                    Err(e) => {
                        log(&format!("[{}] not a request ({e}); closing", self.id));
                        break 'outer;
                    }
                };
                requests += 1;
                let (reply, after) = self.handle(&m, pairing.as_mut());
                let mut out = reply.to_bytes();
                if let Some(c) = self.chan.as_mut() {
                    out = c.encrypt(&out);
                }
                if self.s.write_all(&out).is_err() {
                    break 'outer;
                }
                match after {
                    After::Nothing => {}
                    After::Encrypt(c, ikm) => {
                        log(&format!("[{}] paired; control channel encrypted from here", self.id));
                        self.chan = Some(c);
                        self.ikm = Some(ikm);
                        raw.append(&mut buf);
                        if let Some(c) = self.chan.as_mut() {
                            match c.decrypt(&mut raw) {
                                Ok(p) => buf.extend_from_slice(&p),
                                Err(()) => break 'outer,
                            }
                        }
                    }
                    After::EndSession => self.end_session("TEARDOWN from the iPhone"),
                }
            }
        }
        let block = self.blocked.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let (Some(Block::Foreign(_)), Some(s)) = (&block, self.sess.as_mut()) {
            // A wired iPhone may have taken carplayd's session over: a TEARDOWN could end ITS session.
            s.torn_down = true;
            self.sh.control.lock().unwrap_or_else(|e| e.into_inner()).yield_to_wired();
        }
        let why = match block {
            Some(b) => format!("{b}"),
            None if STOPPING.load(Ordering::SeqCst) => "wcpd is stopping".into(),
            None if STANDBY.load(Ordering::SeqCst) => "the radio went to standby".into(),
            None => "the iPhone closed the control connection".into(),
        };
        self.end_session(&why);
        log(&format!("[{}] closed after {requests} request(s)", self.id));
    }

    fn handle(&mut self, m: &Msg, pairing: Option<&mut crate::hap::Pairing>) -> (Msg, After) {
        let enc = self.chan.is_some();
        let path = m.path().to_string();
        let method = m.method().to_string();
        self.quiet = false;
        if path == "/feedback" {
            self.feedback += 1;
            self.quiet = self.feedback > FEEDBACK_LOGGED;
            if let Some(s) = &self.sess {
                s.stats.feedback.fetch_add(1, Ordering::Relaxed);
            }
            if self.feedback == FEEDBACK_LOGGED {
                log(&format!("[{}] (further /feedback requests are only counted: fb= in the stat lines)", self.id));
            }
        }
        if !self.quiet {
            log(&format!("[{}] iPhone -> {}{}", self.id, m.summary(), if enc { " (encrypted)" } else { "" }));
        }
        let r = |st: u16, reason: &str| (m.reply(st, reason, None, Vec::new()), After::Nothing);
        match (method.as_str(), path.as_str()) {
            (_, "/pair-setup") | (_, "/pair-verify") => {
                let Some(p) = pairing else { return r(500, "Internal Server Error") };
                let d = if path == "/pair-setup" { p.setup(&m.body) } else { p.verify(&m.body) };
                for l in p.log.drain(..) {
                    log(&format!("[{}] {l}", self.id));
                }
                match d {
                    crate::hap::Done::Reply(b) => (m.reply(200, "OK", Some("application/octet-stream"), b), After::Nothing),
                    crate::hap::Done::Encrypt(b, shared) => (m.reply(200, "OK", Some("application/octet-stream"), b), After::Encrypt(crate::hap::Channel::accessory(&shared), shared.to_vec())),
                    crate::hap::Done::EncryptTransient(b, key) => {
                        log(&format!("[{}] transient pairing: the media keys use the SRP key (inferred)", self.id));
                        (m.reply(200, "OK", Some("application/octet-stream"), b), After::Encrypt(crate::hap::Channel::accessory(&key), key))
                    }
                }
            }
            ("OPTIONS", _) => {
                let mut rep = m.reply(200, "OK", None, Vec::new());
                rep.set_header("Public", "ANNOUNCE, SETUP, RECORD, PAUSE, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER, POST, GET");
                (rep, After::Nothing)
            }
            (_, "/info") => (m.reply(200, "OK", Some(PLIST), plist::encode(&self.info(enc))), After::Nothing),
            (_, "/fp-setup") => {
                log(&format!("[{}] FairPlay /fp-setup asked: the iPhone treats us as an AirPlay video receiver, not CarPlay (check the profile). Refused.", self.id));
                r(404, "Not Found")
            }
            _ if !enc => {
                log(&format!("[{}] {method} {path} before pairing: refused (no keys for the media)", self.id));
                r(403, "Forbidden")
            }
            ("POST", "/auth-setup") if self.sh.cfg.auth == Auth::Chip => match chip_auth_setup(&m.body) {
                Ok(b) => (m.reply(200, "OK", Some("application/octet-stream"), b), After::Nothing),
                Err(e) => {
                    log(&format!("[{}] auth-setup with the chip failed: {e}", self.id));
                    r(500, "Internal Server Error")
                }
            },
            ("POST", "/command") if command_type(&m.body).as_deref() == Some("disableBluetooth") => {
                log(&format!("[{}] disableBluetooth: answered here (the Bluetooth link is wcpd's own)", self.id));
                r(200, "OK")
            }
            ("SETUP", _) => self.setup(m),
            ("FLUSH" | "FLUSHBUFFERED", _) if self.sh.cfg.audio.transcodes() => {
                // the media being flushed is ours (102); the radio answers FLUSH with 501 (native emulator,
                // 14 Dec 2026), so it is answered here
                self.flush_media();
                r(200, "OK")
            }
            ("RECORD", _) => {
                if let Some(s) = &self.sess {
                    let t = Instant::now();
                    while !s.events_connected.load(Ordering::Relaxed) && t.elapsed() < Duration::from_secs(5) {
                        std::thread::sleep(Duration::from_millis(20));
                    }
                    if !s.events_connected.load(Ordering::Relaxed) {
                        log(&format!("[{}] RECORD: the iPhone has not opened the event channel after 5 s; going on", self.id));
                    }
                }
                self.relay(m, m.body.clone())
            }
            ("TEARDOWN", _) => {
                let full = plist::decode(&m.body).map(|v| v.get("streams").is_none()).unwrap_or(true);
                if !full && self.sh.cfg.audio.transcodes() && self.sess.is_some() {
                    let types = plist::decode(&m.body).and_then(|v| v.get("streams").and_then(Value::array).map(|l| l.iter().filter_map(|e| e.get("type").and_then(Value::int)).collect())).unwrap_or_default();
                    return (self.teardown_streams_opus(m, types), After::Nothing);
                }
                let (rep, _) = self.relay(m, m.body.clone());
                if full {
                    if let Some(s) = self.sess.as_mut() {
                        s.torn_down = true;
                    }
                    (rep, After::EndSession)
                } else {
                    (rep, After::Nothing)
                }
            }
            _ => self.relay(m, m.body.clone()),
        }
    }

    /// The `/info` for the iPhone. Encrypted (after pairing): the radio's own, asked on the session
    /// connection. Before pairing: what was cached, else the emulator's values.
    fn info(&mut self, enc: bool) -> Value {
        let cached = self.sh.radio_info.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let radio = match cached {
            Some(v) => v,
            None if enc => match self.session().and_then(|s| s.link.call(Msg::request("GET", "/info", vec![], vec![])).map_err(|e| e.to_string())) {
                Ok(rep) if rep.status() == 200 => match plist::decode(&rep.body) {
                    Some(v) => {
                        log(&format!("[{}] radio /info: {}", self.id, v.brief()));
                        *self.sh.radio_info.lock().unwrap_or_else(|e| e.into_inner()) = Some(v.clone());
                        v
                    }
                    None => info::radio_fallback(),
                },
                Ok(rep) => {
                    log(&format!("[{}] radio /info: {}", self.id, rep.start));
                    info::radio_fallback()
                }
                Err(e) => {
                    log(&format!("[{}] radio /info unavailable ({e}); using the values seen in the emulator", self.id));
                    info::radio_fallback()
                }
            },
            None => info::radio_fallback(),
        };
        let mut v = info::build(&radio, &self.sh.profile, &self.sh.ident, &self.sh.cfg.display);
        audio::apply_info(&mut v, &self.sh.cfg.audio);
        v
    }

    /// The radio session, opened on first use: guard check, claim, RadioControl::begin, connect to :5000.
    fn session(&mut self) -> Result<&mut Session, String> {
        if self.sess.is_none() {
            if STOPPING.load(Ordering::SeqCst) {
                return Err("wcpd is stopping: no new wireless session".into());
            }
            if STANDBY.load(Ordering::SeqCst) {
                return Err("the radio is in standby: no new wireless session until it wakes".into());
            }
            let guard = self.sh.cfg.guard();
            // Our own older session's connection to :5000 is not "someone else's": claim() ends it.
            if let Some(b) = guard.check(&self.sh.our_ports()) {
                log(&format!("[{}] not starting a wireless session: {b}", self.id));
                return Err(format!("{b}"));
            }
            self.sh.claim(self.id, &self.s)?;
            if let Err(e) = self.sh.control.lock().unwrap_or_else(|e| e.into_inner()).begin() {
                self.sh.release(self.id);
                return Err(format!("radio control: {e}"));
            }
            let link = match RadioLink::connect(self.sh.cfg.radio) {
                Ok(l) => l,
                Err(e) => {
                    self.sh.control.lock().unwrap_or_else(|e| e.into_inner()).end();
                    self.sh.release(self.id);
                    return Err(format!("radio AirPlay server {}: {e}", self.sh.cfg.radio));
                }
            };
            log(&format!("[{}] radio session open: {} (our port {})", self.id, link.addr, link.local_port()));
            self.sh.ours.lock().unwrap_or_else(|e| e.into_inner()).push(link.local_port());
            let alive = Arc::new(AtomicBool::new(true));
            self.watch(guard, alive.clone());
            let st = Arc::new(Stats::default());
            let cfg = &self.sh.cfg;
            stats::spawn(self.id, cfg.stat_root.clone(), cfg.iface.clone(), cfg.stat_every, st.clone(), alive.clone());
            self.sess = Some(Session { link, alive, stats: st, events_connected: Arc::new(AtomicBool::new(false)), uri: String::new(), torn_down: false, audio: Default::default() });
            if self.sh.cfg.audio.from != "default" {
                log(&format!("[{}] audio preset: {}", self.id, self.sh.cfg.audio.describe()));
            }
        }
        Ok(self.sess.as_mut().unwrap())
    }

    /// Every 0.5 s: wired CarPlay, another client on :5000, or the dongle gone -> end this session.
    fn watch(&self, guard: Guard, alive: Arc<AtomicBool>) {
        let (Ok(phone), blocked, id, sh) = (self.s.try_clone(), self.blocked.clone(), self.id, self.sh.clone()) else { return };
        std::thread::spawn(move || {
            while alive.load(Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(500));
                if !alive.load(Ordering::Relaxed) {
                    break;
                }
                if let Some(b) = guard.check(&sh.our_ports()) {
                    log(&format!("[{id}] stopping the wireless session: {b}"));
                    *blocked.lock().unwrap_or_else(|e| e.into_inner()) = Some(b);
                    let _ = phone.shutdown(std::net::Shutdown::Both);
                    break;
                }
                // never waits: a session that is ending holds the lock in `end`
                if let Ok(mut c) = sh.control.try_lock() {
                    if alive.load(Ordering::Relaxed) {
                        c.tick();
                    }
                }
            }
        });
    }

    fn end_session(&mut self, why: &str) {
        let Some(mut s) = self.sess.take() else { return };
        s.alive.store(false, Ordering::Relaxed);
        if !s.torn_down {
            let uri = if s.uri.is_empty() { "*".to_string() } else { s.uri.clone() };
            let req = Msg { start: format!("TEARDOWN {uri} RTSP/1.0"), headers: vec![], body: vec![] };
            s.link.set_timeout(Duration::from_secs(2));
            match s.link.call(req) {
                Ok(r) => log(&format!("[{}] TEARDOWN sent to the radio: {}", self.id, r.start)),
                Err(e) => log(&format!("[{}] TEARDOWN to the radio failed: {e}", self.id)),
            }
        }
        s.link.shutdown();
        let port = s.link.local_port();
        self.sh.ours.lock().unwrap_or_else(|e| e.into_inner()).retain(|p| *p != port);
        self.sh.control.lock().unwrap_or_else(|e| e.into_inner()).end();
        self.sh.release(self.id);
        let st = &s.stats;
        log(&format!("[{}] {}", self.id, stats::format_summary(st)));
        log(&format!(
            "[{}] wireless session ended ({why}): screen {} video frames, {} other, {} bad; audio {} in, {} bad, {} mic out",
            self.id,
            st.screen_frames.load(Ordering::Relaxed),
            st.screen_other.load(Ordering::Relaxed),
            st.screen_bad.load(Ordering::Relaxed),
            st.audio_down.load(Ordering::Relaxed),
            st.audio_bad.load(Ordering::Relaxed),
            st.audio_up.load(Ordering::Relaxed)
        ));
    }

    /// Send `m` (with `body`) to the radio and return its answer, as a reply to the iPhone's request.
    fn forward(&mut self, m: &Msg, body: Vec<u8>) -> Result<Msg, String> {
        let id = self.id;
        let s = self.session()?;
        let uri = m.start.split(' ').nth(1).unwrap_or("*").to_string();
        let headers: Vec<(String, String)> = m.headers.iter().filter(|(k, _)| !k.eq_ignore_ascii_case("cseq") && !k.eq_ignore_ascii_case("content-length")).cloned().collect();
        let req = Msg { start: format!("{} {uri} RTSP/1.0", m.method()), headers, body };
        let rep = s.link.call(req).map_err(|e| format!("radio: {e}"))?;
        if !self.quiet || rep.status() != 200 {
            log(&format!("[{id}] radio -> {}", rep.summary()));
        }
        let mut out = m.reply(rep.status(), &reason_of(&rep.start), rep.header("Content-Type"), rep.body.clone());
        for h in ["Audio-Latency", "Session", "Transport"] {
            if let Some(v) = rep.header(h) {
                out.set_header(h, v);
            }
        }
        Ok(out)
    }

    fn relay(&mut self, m: &Msg, body: Vec<u8>) -> (Msg, After) {
        match self.forward(m, body) {
            Ok(r) => (r, After::Nothing),
            Err(e) => {
                log(&format!("[{}] {} {}: {e}", self.id, m.method(), m.path()));
                (m.reply(503, "Service Unavailable", None, Vec::new()), After::Nothing)
            }
        }
    }

    fn setup(&mut self, m: &Msg) -> (Msg, After) {
        let Some(req) = plist::decode(&m.body) else {
            log(&format!("[{}] SETUP body is not a binary plist; forwarded as is", self.id));
            return self.relay(m, m.body.clone());
        };
        log(&format!("[{}] SETUP from the iPhone: {}", self.id, req.brief()));
        let r = if req.get("streams").is_some() { self.setup_streams(m, req) } else { self.setup_session(m, req) };
        match r {
            Ok(x) => (x, After::Nothing),
            Err(e) => {
                log(&format!("[{}] SETUP failed: {e}", self.id));
                (m.reply(503, "Service Unavailable", None, Vec::new()), After::Nothing)
            }
        }
    }

    fn setup_session(&mut self, m: &Msg, req: Value) -> Result<Msg, String> {
        let ikm = self.ikm.clone().ok_or("no pairing keys")?;
        let peer_ip = self.peer.ip();
        let id = self.id;
        let s = self.session()?;
        s.uri = m.start.split(' ').nth(1).unwrap_or("*").to_string();
        let radio_ip = s.link.addr.ip();
        let e = |x: std::io::Error| x.to_string();
        let phone_timing = udp_phone().map_err(e)?;
        let radio_timing = udp_radio(radio_ip).map_err(e)?;
        let events = tcp_phone().map_err(e)?;
        let mut out = req.clone();
        let iphone_tp = req.get("timingPort").and_then(Value::int).filter(|p| (1..=65535).contains(p));
        out.set("timingPort", Value::Int(radio_timing.local_addr().map_err(e)?.port() as i64));
        if let Some(u) = req.get("sessionUUID").and_then(Value::str).and_then(uuid_bytes) {
            out.set("sessionUUID", Value::Data(u));
        }
        for k in ["et", "ekey", "eiv", "timingProtocol", "timingPeerInfo", "timingPeerList"] {
            out.remove(k);
        }
        let rep = self.forward(m, plist::encode(&out))?;
        if rep.status() != 200 {
            return Ok(rep);
        }
        let rv = plist::decode(&rep.body).ok_or("radio SETUP reply is not a plist")?;
        log(&format!("[{id}] radio SETUP reply: {}", rv.brief()));
        let ep = rv.get("eventPort").and_then(Value::int).ok_or("radio gave no eventPort")?;
        let radio_ev = TcpStream::connect_timeout(&SocketAddr::new(radio_ip, ep as u16), Duration::from_secs(3)).map_err(|x| format!("radio event port {ep}: {x}"))?;
        let s = self.sess.as_mut().ok_or("session gone")?;
        let mut reply = rv.clone();
        reply.remove("timingPort");
        reply.set("eventPort", Value::Int(events.local_addr().map_err(e)?.port() as i64));
        reply.set("timingPort", Value::Int(phone_timing.local_addr().map_err(e)?.port() as i64));
        if req.get("keepAliveLowPower") == Some(&Value::Bool(true)) {
            let ka = udp_phone().map_err(e)?;
            reply.set("keepAlivePort", Value::Int(ka.local_addr().map_err(e)?.port() as i64));
            media::spawn_drain(ka, s.alive.clone());
        }
        events::spawn(events, radio_ev, ikm, s.events_connected.clone(), s.stats.clone(), s.alive.clone());
        media::spawn_timing(phone_timing, radio_timing, iphone_tp.map(|p| SocketAddr::new(peer_ip, p as u16)), s.alive.clone()).map_err(e)?;
        log(&format!("[{id}] SETUP reply to the iPhone: {}", reply.brief()));
        Ok(m.reply(200, "OK", Some(PLIST), plist::encode(&reply)))
    }

    fn setup_streams(&mut self, m: &Msg, req: Value) -> Result<Msg, String> {
        if self.sh.cfg.audio.transcodes() {
            return self.setup_streams_opus(m, req);
        }
        let ikm = self.ikm.clone().ok_or("no pairing keys")?;
        let peer_ip = self.peer.ip();
        let id = self.id;
        let radio_ip = self.session()?.link.addr.ip();
        enum Plan {
            Screen(TcpListener, u64),
            Audio(AudioRelay, Option<SocketAddr>, u64),
        }
        let e = |x: std::io::Error| x.to_string();
        let mut to_radio = Vec::new();
        let mut plans: Vec<(i64, Plan)> = Vec::new();
        for st in req.get("streams").and_then(Value::array).cloned().unwrap_or_default() {
            let ty = st.get("type").and_then(Value::int).unwrap_or(-1);
            let scid = st.get("streamConnectionID").and_then(Value::int).unwrap_or(0) as u64;
            match ty {
                110 => {
                    plans.push((ty, Plan::Screen(tcp_phone().map_err(e)?, scid)));
                    to_radio.push(st.clone());
                }
                100 | 101 => {
                    let relay = AudioRelay::new(radio_ip, ty).map_err(e)?;
                    let input = st.get("input") == Some(&Value::Bool(true));
                    let up = if input { st.get("dataPort").and_then(Value::int).map(|p| SocketAddr::new(peer_ip, p as u16)) } else { None };
                    let mut r = st.clone();
                    if input {
                        r.set("dataPort", Value::Int(relay.radio_port() as i64));
                    } else {
                        r.remove("dataPort");
                    }
                    r.remove("controlPort");
                    to_radio.push(r);
                    plans.push((ty, Plan::Audio(relay, up, scid)));
                }
                _ => log(&format!("[{id}] stream type {ty} ({}) is not supported by the radio: left out", st.get("audioType").and_then(Value::str).unwrap_or("-"))),
            }
        }
        if to_radio.is_empty() {
            return Ok(m.reply(200, "OK", Some(PLIST), plist::encode(&Value::dict(vec![("streams", Value::Array(vec![]))]))));
        }
        let mut out = req.clone();
        out.set("streams", Value::Array(to_radio));
        let rep = self.forward(m, plist::encode(&out))?;
        if rep.status() != 200 {
            return Ok(rep);
        }
        let rv = plist::decode(&rep.body).ok_or("radio SETUP reply is not a plist")?;
        log(&format!("[{id}] radio stream SETUP reply: {}", rv.brief()));
        let mut radio_streams: Vec<Option<Value>> = rv.get("streams").and_then(Value::array).cloned().unwrap_or_default().into_iter().map(Some).collect();
        let s = self.sess.as_mut().ok_or("session gone")?;
        let mut back = Vec::new();
        for (ty, plan) in plans {
            let Some(rs) = radio_streams.iter_mut().find(|x| x.as_ref().and_then(|v| v.get("type")).and_then(Value::int) == Some(ty)).and_then(Option::take) else {
                log(&format!("[{id}] the radio did not set up stream type {ty}"));
                continue;
            };
            let Some(dp) = rs.get("dataPort").and_then(Value::int) else {
                log(&format!("[{id}] radio stream {ty} has no dataPort"));
                continue;
            };
            let radio_data = SocketAddr::new(radio_ip, dp as u16);
            let mut b = rs.clone();
            b.remove("controlPort");
            match plan {
                Plan::Screen(l, scid) => {
                    let (output, _) = keys::stream_keys(&ikm, scid);
                    b.set("dataPort", Value::Int(l.local_addr().map_err(e)?.port() as i64));
                    media::spawn_screen(l, radio_data, scid, output, s.stats.clone(), s.alive.clone());
                }
                Plan::Audio(relay, up, scid) => {
                    b.set("dataPort", Value::Int(relay.phone_port() as i64));
                    if b.get("streamConnectionID").is_none() {
                        // the captured head unit echoed it in its 100/101 replies (docs 27 of the reference)
                        b.set("streamConnectionID", Value::Int(scid as i64));
                    }
                    relay.start(radio_data, up, keys::stream_keys(&ikm, scid), s.stats.clone(), s.alive.clone()).map_err(e)?;
                }
            }
            back.push(b);
        }
        let reply = Value::dict(vec![("streams", Value::Array(back))]);
        log(&format!("[{id}] stream SETUP reply to the iPhone: {}", reply.brief()));
        Ok(m.reply(200, "OK", Some(PLIST), plist::encode(&reply)))
    }
}

/// TCP keep-alive on the iPhone's control connection: a phone that leaves Wi-Fi without closing is noticed
/// after about 25 s instead of the 600 s read timeout (Linux socket options).
fn keepalive(s: &TcpStream) {
    use std::os::fd::AsRawFd;
    let fd = s.as_raw_fd();
    let set = |level: libc::c_int, opt: libc::c_int, v: libc::c_int| unsafe {
        libc::setsockopt(fd, level, opt, &v as *const _ as *const libc::c_void, std::mem::size_of::<libc::c_int>() as libc::socklen_t);
    };
    set(libc::SOL_SOCKET, libc::SO_KEEPALIVE, 1);
    set(libc::IPPROTO_TCP, libc::TCP_KEEPIDLE, 10);
    set(libc::IPPROTO_TCP, libc::TCP_KEEPINTVL, 5);
    set(libc::IPPROTO_TCP, libc::TCP_KEEPCNT, 3);
}

fn command_type(body: &[u8]) -> Option<String> {
    plist::decode(body)?.get("type")?.str().map(String::from)
}

// ---------- MFi-SAP (/auth-setup) answered with the chip (WCP_AUTH=chip) ----------

/// `/auth-setup` reply: `[our X25519 pub 32][cert len u32 BE][cert][sig len u32 BE][AES-CTR(sig)]`, the chip
/// signing SHA1(our pub | their pub), AES key/IV = SHA1("AES-KEY"/"AES-IV" | shared)[..16]. Layout from
/// lvalen91/carplayd receiver_core `mfi/src/sap.rs` and the radio's own reply in our emulator.
pub fn sap_reply(m1: &[u8], secret: [u8; 32], cert: &[u8], sign: impl FnOnce(&[u8]) -> Result<Vec<u8>, String>) -> Result<Vec<u8>, String> {
    use aes::cipher::{KeyIvInit, StreamCipher};
    use sha1::{Digest, Sha1};
    if m1.len() != 33 || m1[0] != 1 {
        return Err(format!("unexpected auth-setup body ({} bytes)", m1.len()));
    }
    let peer: [u8; 32] = m1[1..].try_into().unwrap();
    let sk = x25519_dalek::StaticSecret::from(secret);
    let ours = x25519_dalek::PublicKey::from(&sk);
    let shared = sk.diffie_hellman(&x25519_dalek::PublicKey::from(peer));
    let h = |a: &[u8], b: &[u8]| -> [u8; 20] {
        let mut d = Sha1::new();
        d.update(a);
        d.update(b);
        d.finalize().into()
    };
    let (k, iv) = (h(b"AES-KEY", shared.as_bytes()), h(b"AES-IV", shared.as_bytes()));
    let mut sig = sign(&h(ours.as_bytes(), &peer))?;
    keys::Aes128Ctr::new_from_slices(&k[..16], &iv[..16]).map_err(|e| e.to_string())?.apply_keystream(&mut sig);
    let mut o = ours.as_bytes().to_vec();
    o.extend_from_slice(&(cert.len() as u32).to_be_bytes());
    o.extend_from_slice(cert);
    o.extend_from_slice(&(sig.len() as u32).to_be_bytes());
    o.extend_from_slice(&sig);
    Ok(o)
}

fn chip_auth_setup(m1: &[u8]) -> Result<Vec<u8>, String> {
    let mut secret = [0u8; 32];
    std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut secret)).map_err(|e| e.to_string())?;
    let cert = crate::mfi::certificate().map_err(|e| format!("chip certificate: {e}"))?;
    sap_reply(m1, secret, &cert, |digest| crate::mfi::sign(digest).map_err(|e| format!("chip signature: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uuid_to_bytes() {
        assert_eq!(uuid_bytes("00112233-4455-6677-8899-AABBCCDDEEFF").unwrap(), (0..16).map(|i| i * 0x11).collect::<Vec<u8>>());
        assert!(uuid_bytes("nope").is_none());
    }

    #[test]
    fn mapped_addresses_become_ipv4() {
        let ip: IpAddr = "::ffff:192.168.43.10".parse().unwrap();
        assert_eq!(plain_ip(ip), "192.168.43.10".parse::<IpAddr>().unwrap());
        let ll: IpAddr = "fe80::1".parse().unwrap();
        assert_eq!(plain_ip(ll), ll);
    }

    /// The reply decrypts on the iPhone's side to the chip's signature of SHA1(server pub | client pub).
    #[test]
    fn sap_reply_layout_and_signature() {
        use aes::cipher::{KeyIvInit, StreamCipher};
        use sha1::{Digest, Sha1};
        let client = x25519_dalek::StaticSecret::from([9u8; 32]);
        let cpub = x25519_dalek::PublicKey::from(&client);
        let mut m1 = vec![1u8];
        m1.extend_from_slice(cpub.as_bytes());
        let cert = vec![0xCE; 608];
        let mut signed = Vec::new();
        let r = sap_reply(&m1, [3u8; 32], &cert, |d| {
            signed = d.to_vec();
            Ok(vec![0x5A; 128])
        })
        .unwrap();
        assert_eq!(r.len(), 32 + 4 + 608 + 4 + 128);
        let spub: [u8; 32] = r[..32].try_into().unwrap();
        assert_eq!(u32::from_be_bytes(r[32..36].try_into().unwrap()), 608);
        let mut want = Sha1::new();
        want.update(spub);
        want.update(cpub.as_bytes());
        assert_eq!(signed, want.finalize().to_vec());
        let shared = client.diffie_hellman(&x25519_dalek::PublicKey::from(spub));
        let h = |l: &[u8]| -> Vec<u8> {
            let mut d = Sha1::new();
            d.update(l);
            d.update(shared.as_bytes());
            d.finalize()[..16].to_vec()
        };
        let mut sig = r[32 + 4 + 608 + 4..].to_vec();
        keys::Aes128Ctr::new_from_slices(&h(b"AES-KEY"), &h(b"AES-IV")).unwrap().apply_keystream(&mut sig);
        assert_eq!(sig, vec![0x5A; 128]);
        assert!(sap_reply(&m1[..20], [3u8; 32], &cert, |_| Ok(vec![])).is_err());
    }
}
