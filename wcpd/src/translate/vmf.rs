//! `WCP_RADIO_HOOK=vmf`: gets the radio ready for a wireless session the way the radio itself does it for a cable
//! iPhone, with messages on its internal message bus VMF. The recipe was tested by hand in the emulator with `p3`
//! (docs/design/phase3-airplay-server.md §12–§15, runs M4, M5, C1, R1). Nothing here has run on the real radio.
//!
//! Begin (an iPhone is paired over Wi-Fi and needs the radio):
//! 1. write the dual-mode device plug-in's flag file (plugin/wcpdev.c: `/tmp/wcp/wireless-session`, pid/if/up),
//!    refreshed while we wait, so the plug-in reports "network ready" for this one start;
//! 2. 200:1 `[0,0,1,0x18,0]`: a device was added, type 0 (so `media` does not mount an iPod), USB device mode 1,
//!    apps CarPlay + the always-set bit;
//! 3. wait for connect_mgr's own 201:3 and 201:4 (its answers to the HMI's name and serial requests, all zeros /
//!    empty without a device), at most `WCP_VMF_SERIAL_WAIT_MS` (2 s) for both: ours must come after them;
//! 3a. 201:3 the iPhone's name (UTF-8, zero-terminated, `name_payload`), only when wcpd knows it (the phones list
//!    from Bluetooth, or `WCP_PHONE_NAME`): with device type 0 the HMI shows this text in the App-Connect tile.
//!    No name known: no 201:3 of ours (the tile stays empty, as before). Same order as a cable device: name, serial;
//! 4. 201:4 our serial, `WCP-` + the iPhone's Bluetooth address (12 hex digits) + a zero byte. Same phone, same
//!    text, always: the HMI keeps the last 10 phones keyed on this text (no random or per-session serials);
//! 5. 201:8 `[2,1]` (authenticated), 201:8 `[5,1]` (identified). A known phone: the HMI shows page 113 and sends
//!    129:14 + 129:20 itself. A new phone: page 115, and the HMI waits for the user's Connect;
//! 6. wait for 129:20 (or TCP 5000 starting to listen), then for carplayd's AirPlay server on TCP 5000.
//!    Nothing within `WCP_VMF_START_SECS`: logged, undone, and not tried again for this phone for
//!    `WCP_VMF_RETRY_SECS` (no loop).
//!
//! During the session (`tick`, every 0.5 s from the translator's guard): another 201:3 (connect_mgr answers the HMI
//! only after a 200:1 add) replaces our name in the tile, so ours is sent again, at most once per 2 s and 5 times a
//! session. Never with a cable device present or after the session yielded to a wired iPhone.
//!
//! End: 201:8 `[3,0]`, then the iOS-typed remove 200:1 `[1,1,0,0x18,0]` (clears the HMI's authenticated and
//! "connecting page shown" flags; harmless for `media` in run R1). **Not sent while a cable device is present**
//! (an Apple USB device or `usb0` in use in sysfs, or connect_mgr's own 200:1 add with type 1 or 2): connect_mgr has just
//! told the HMI and `media` about the real device, so step 3 could clear the real phone's authenticated flag, the
//! typed remove would reach `media` for the real phone, and any 200:1 overwrites the HMI's stored USB mode.
//! connect_mgr's own remove for that device clears the flags later. Every send re-checks this first.
//!
//! VMF access: `libvmf_client.so` is a glibc library and `wcpd` is static musl, so a small C helper (`wcp-vmf`,
//! radio/vmf/) links it and speaks lines on stdin/stdout:
//! - to it: `send <grp> <sub> <byte> ...` (decimal);
//! - from it: `ready ...`, `msg <grp> <sub> <len> <hex> ...` for the groups it spies, `sent <grp> <sub> <len> <rc>`,
//!   `err ...`.
use super::radio::{Guard, RadioControl};
use std::collections::VecDeque;
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

/// Groups the helper spies on: connect_mgr's device events and link steps (200, 201), HMI -> carplay_App (129),
/// carplay_App -> HMI (195), HMI -> connect_mgr (130, logged only).
pub const SPY_GROUPS: [u8; 5] = [200, 201, 129, 195, 130];
/// 200:1 apps byte: bit 4 = CarPlay offered (the HMI's `CM_CARPLAY`), bit 3 = always set by connect_mgr (§15).
pub const APPS_CARPLAY: u8 = 0x18;
/// 201:4 is read from byte 0, at most 50 bytes, zero-terminated (§15).
pub const SERIAL_MAX: usize = 49;
/// 201:3 (device name): connect_mgr always sends 20 bytes (its stored USB product name, zero-padded). Ours is
/// padded to the same 20 bytes and at most NAME_PAYLOAD_MAX long, the zero byte included (docs/design/translator-design.md
/// "Device name in the App-Connect tile": the HMI reads the text up to the first zero byte; its screen draws it as
/// UTF-8, seen in the emulator).
pub const NAME_PAYLOAD_MIN: usize = 20;
pub const NAME_PAYLOAD_MAX: usize = 32;
/// Re-sending our name after a foreign 201:3: not more often than this, and at most NAME_RESENDS per session.
const NAME_RESEND_GAP: Duration = Duration::from_secs(2);
const NAME_RESENDS: u32 = 5;
const HEARTBEAT: (u8, u8) = (129, 19);

// ---------- the VMF log (for car runs: on the SD card, size-capped, synced often) ----------

/// Everything the radio side sends and hears on VMF, with the uptime: every send, every spied message (heartbeats
/// included), cable detection, the serial, timeouts, errors and the helper's stderr. Written straight to the file
/// (no buffer) and synced at least every 2 s and after every send or error, so it survives the ignition going
/// off. At `max` bytes the file moves to `<file>.1` (one old file kept, so at most twice `max` on the card).
struct VmfLog {
    path: PathBuf,
    f: File,
    size: u64,
    max: u64,
    synced: Instant,
}

impl VmfLog {
    fn open(path: &Path, max: u64) -> std::io::Result<VmfLog> {
        if let Some(d) = path.parent() {
            std::fs::create_dir_all(d)?;
        }
        let f = OpenOptions::new().create(true).append(true).open(path)?;
        let size = f.metadata().map(|m| m.len()).unwrap_or(0);
        Ok(VmfLog { path: path.to_path_buf(), f, size, max: max.max(4096), synced: Instant::now() })
    }

    fn write(&mut self, line: &str, important: bool) {
        if self.size + line.len() as u64 > self.max {
            let old = PathBuf::from(format!("{}.1", self.path.display()));
            let _ = self.f.sync_all();
            let _ = std::fs::rename(&self.path, &old);
            match OpenOptions::new().create(true).write(true).truncate(true).open(&self.path) {
                Ok(f) => {
                    self.f = f;
                    self.size = 0;
                }
                Err(_) => return,
            }
        }
        if self.f.write_all(line.as_bytes()).is_ok() {
            self.size += line.len() as u64;
        }
        if important || self.synced.elapsed() >= Duration::from_secs(2) {
            let _ = self.f.sync_data();
            self.synced = Instant::now();
        }
    }
}

static VLOG: Mutex<Option<VmfLog>> = Mutex::new(None);

/// Open the VMF log at `want` (the card), else at `fallback` (/tmp). Returns where it went.
fn open_log(want: &Path, fallback: &Path, max: u64) -> Option<PathBuf> {
    let mut g = VLOG.lock().unwrap_or_else(|e| e.into_inner());
    if g.as_ref().is_some_and(|l| l.path == want) {
        return Some(want.to_path_buf());
    }
    for p in [want, fallback] {
        if let Ok(l) = VmfLog::open(p, max) {
            *g = Some(l);
            return Some(p.to_path_buf());
        }
    }
    None
}

fn vmf_file(m: &str, important: bool) {
    let up = std::fs::read_to_string("/proc/uptime").unwrap_or_default();
    let up = up.split_whitespace().next().unwrap_or("?").to_string();
    if let Some(l) = VLOG.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
        l.write(&format!("[{up}] {m}\n"), important);
    }
}

/// To the translator's log and the VMF log (synced at once).
fn say(m: &str) {
    super::log(m);
    vmf_file(m, true);
}

// ---------- messages ----------

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Msg {
    pub grp: u8,
    pub sub: u8,
    pub data: Vec<u8>,
}

impl Msg {
    pub fn new(grp: u8, sub: u8, data: &[u8]) -> Msg {
        Msg { grp, sub, data: data.to_vec() }
    }

    /// 200:1 `[0, 0, 1, apps, 0]`: device added, type 0 (not iOS: `media` ignores it), USB device mode 1 (CarPlay).
    pub fn device_added(apps: u8) -> Msg {
        Msg::new(200, 1, &[0, 0, 1, apps, 0])
    }

    /// 200:1 `[1, 1, 0, apps, 0]`: iOS device removed, as connect_mgr sends it for a cable iPhone. The only remove
    /// that clears the HMI's "connecting page already shown" flag (run R1).
    pub fn device_removed_ios(apps: u8) -> Msg {
        Msg::new(200, 1, &[1, 1, 0, apps, 0])
    }

    /// 201:4: the phone's serial text and a zero byte. Only plain characters (the HMI compares it as a C string,
    /// and it is the key of the HMI's phone list).
    pub fn serial(text: &str) -> Result<Msg, String> {
        if text.is_empty() || text.len() > SERIAL_MAX {
            return Err(format!("serial {text:?}: must be 1..={SERIAL_MAX} characters"));
        }
        if !text.bytes().all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b)) {
            return Err(format!("serial {text:?}: only letters, digits and . _ : -"));
        }
        let mut d = text.as_bytes().to_vec();
        d.push(0);
        Ok(Msg::new(201, 4, &d))
    }

    /// 201:3: the phone's name for the App-Connect tile (`name_payload`); None when nothing printable is left.
    pub fn device_name(name: &str) -> Option<Msg> {
        name_payload(name).map(|d| Msg::new(201, 3, &d))
    }

    /// The text of a 201:3 (UTF-8, up to its zero byte).
    pub fn name_text(&self) -> String {
        let end = self.data.iter().position(|b| *b == 0).unwrap_or(self.data.len());
        String::from_utf8_lossy(&self.data[..end]).into_owned()
    }

    /// 201:8 `[step, avail]`: iOS link step (2 authenticated, 3 authentication failed, 5 identified).
    pub fn link_step(step: u8, avail: u8) -> Msg {
        Msg::new(201, 8, &[step, avail])
    }

    /// The helper's input line.
    pub fn to_line(&self) -> String {
        let mut s = format!("send {} {}", self.grp, self.sub);
        for b in &self.data {
            s += &format!(" {b}");
        }
        s + "\n"
    }

    /// A spied message: `msg <grp> <sub> <len> <hex bytes...>` (the helper may print fewer bytes than `len`).
    pub fn parse(line: &str) -> Option<Msg> {
        let mut w = line.split_whitespace();
        if w.next()? != "msg" {
            return None;
        }
        let grp = w.next()?.parse().ok()?;
        let sub = w.next()?.parse().ok()?;
        let _len: usize = w.next()?.parse().ok()?;
        let data = w.map(|h| u8::from_str_radix(h, 16).ok()).collect::<Option<Vec<u8>>>()?;
        Some(Msg { grp, sub, data })
    }

    /// The text of a 201:4, up to its zero byte.
    pub fn serial_text(&self) -> String {
        let end = self.data.iter().position(|b| *b == 0).unwrap_or(self.data.len());
        String::from_utf8_lossy(&self.data[..end]).into_owned()
    }

    fn name(&self) -> &'static str {
        match (self.grp, self.sub) {
            (200, 1) => "device event",
            (201, 3) => "device name",
            (201, 4) => "serial",
            (201, 8) => "iOS link step",
            (129, 2) => "HMI: REQ_RELEASE_SCREEN",
            (129, 4) => "HMI: RES_RELEASE_SCREEN",
            (129, 14) => "HMI: NOTIFY_CONNECTED",
            (129, 15) => "HMI: NOTIFY_DISCONNECTED",
            (129, 20) => "HMI: REQ_ESTABLISH_CARPLAY",
            (195, 2) => "carplay_App: NOTIFY_DISCONNECT",
            (195, 4) => "carplay_App: RES_START_CARPLAY",
            (195, 5) => "carplay_App: REQ_RELEASE_SCREEN",
            (195, 9) => "carplay_App: REQ_RELEASE_AUDIO",
            (195, 21) => "carplay_App: RES_ESTABLISH_CARPLAY",
            (130, 2) => "HMI asks connect_mgr for the name",
            (130, 3) => "HMI asks connect_mgr for the serial",
            // the HMI's USB requests (docs/research/desay-mod-comparison.md rows 1 and 2): a reset of the current USB
            // device, and a USB role switch (the port to device mode for an iPhone; it would cut the dongle off)
            (130, 7) => "HMI asks connect_mgr for a USB device reset (dongle trip?)",
            (130, 8) => "HMI asks connect_mgr for a USB ROLE SWITCH (dongle trip?)",
            _ => "",
        }
    }

    pub fn describe(&self) -> String {
        let body = if self.grp == 201 && self.sub == 4 {
            format!("{:?}", self.serial_text())
        } else if self.grp == 201 && self.sub == 3 {
            format!("{:?} ({} bytes)", self.name_text(), self.data.len())
        } else {
            let shown: Vec<String> = self.data.iter().take(16).map(|b| b.to_string()).collect();
            format!("[{}{}]", shown.join(","), if self.data.len() > 16 { ",..." } else { "" })
        };
        let n = self.name();
        format!("{}:{} {body}{}{n}", self.grp, self.sub, if n.is_empty() { "" } else { " " })
    }
}

/// The serial for an iPhone: `WCP-` and its Bluetooth address as 12 upper-case hex digits, in the usual written
/// order. `addr` is in the kernel's order (last byte first), as everywhere in wcpd (phones.rs). Never change this
/// format: every new text costs one of the HMI's 10 phone-list slots.
pub fn serial_for(addr: &[u8; 6]) -> String {
    format!("WCP-{}", addr.iter().rev().map(|b| format!("{b:02X}")).collect::<String>())
}

/// The iPhone's name as the HMI shows a 201:3: UTF-8, a zero byte, zero-padded to NAME_PAYLOAD_MIN, at most
/// NAME_PAYLOAD_MAX in all (cut between characters). The 5614 HMI passes the bytes through to a UTF-8 text renderer
/// (native emulator, 14 Dec 2026: "J\xc3\xbcrgen" showed as Jürgen, a Latin-1 0xFC as a box; Polish, Czech, Cyrillic
/// and Chinese letters drew; an emoji drew as two boxes; a tab as a box). So: control characters are dropped, the
/// curly apostrophes iOS puts in "Anna\u{2019}s iPhone" become ' (the owner's rule; they would draw too), characters
/// outside the Basic Multilingual Plane (emoji) become ?, everything else is kept; spaces at either end are trimmed.
/// None if nothing but spaces and ? is left (a tile full of question marks says less than an empty one).
pub fn name_payload(name: &str) -> Option<Vec<u8>> {
    let blank = |c: char| c == ' ' || c == '\u{a0}';
    let chars: Vec<char> = name
        .chars()
        .filter(|c| !c.is_control())
        .map(|c| match c {
            '\u{2018}' | '\u{2019}' => '\'',
            c if (c as u32) > 0xffff => '?',
            c => c,
        })
        .collect();
    let text: String = chars.into_iter().collect::<String>().trim_matches(blank).to_string();
    let mut b = Vec::new();
    for c in text.chars() {
        let mut buf = [0u8; 4];
        let e = c.encode_utf8(&mut buf).as_bytes();
        if b.len() + e.len() > NAME_PAYLOAD_MAX - 1 {
            break;
        }
        b.extend_from_slice(e);
    }
    let mut t = String::from_utf8(b).ok()?.trim_end_matches(blank).to_string();
    if t.chars().all(|c| blank(c) || c == '?') {
        return None;
    }
    t.push('\0');
    let mut b = t.into_bytes();
    b.resize(b.len().max(NAME_PAYLOAD_MIN), 0);
    Some(b)
}

// ---------- which iPhone ----------

static BT_PHONE: Mutex<Option<[u8; 6]>> = Mutex::new(None);
static BT_NAMES: Mutex<Vec<([u8; 6], String)>> = Mutex::new(Vec::new());

/// The phones list (ui.rs) learnt a phone's Bluetooth name: kept for its next wireless start.
pub fn note_bt_name(addr: [u8; 6], name: &str) {
    if name.trim().is_empty() {
        return;
    }
    let mut v = BT_NAMES.lock().unwrap_or_else(|e| e.into_inner());
    v.retain(|(a, _)| *a != addr);
    v.push((addr, name.to_string()));
    let n = v.len();
    if n > 16 {
        v.drain(..n - 16);
    }
}

/// The Bluetooth flow calls this when a phone opens iAP2 with the car: that phone gets the Wi-Fi details (0x4301)
/// and is the one that comes to the translator.
pub fn note_bt_phone(addr: [u8; 6]) {
    *BT_PHONE.lock().unwrap_or_else(|e| e.into_inner()) = Some(addr);
}

// ---------- settings ----------

#[derive(Clone, Debug)]
pub struct Settings {
    /// WCP_VMF_HELPER: the helper program (radio/vmf/wcp-vmf.c).
    pub helper: String,
    /// WCP_WIRELESS_FLAG: the dual-mode device plug-in's flag file.
    pub flag: PathBuf,
    /// WCP_PHONE_BT: the iPhone's Bluetooth address, for `--translate` without Bluetooth (tests, emulator only).
    pub phone: Option<[u8; 6]>,
    /// WCP_PHONE_NAME: the iPhone's name, for `--translate` without Bluetooth (tests, emulator only). Otherwise the
    /// name comes from the Bluetooth flow (`note_bt_name`) or the phones list file.
    pub name: Option<String>,
    /// WCP_PHONES_FILE: the phones list (phones.rs), read for the name when the Bluetooth flow gave none.
    pub phones_file: PathBuf,
    /// WCP_VMF_SERIAL_WAIT_MS: longest wait for connect_mgr's own serial after our "device added".
    pub serial_wait: Duration,
    /// WCP_VMF_STEP_MS: gap between serial, step 2 and step 5 (1 s, as the tested `p3` kit).
    pub step_gap: Duration,
    /// WCP_VMF_START_SECS: longest wait for the HMI to start CarPlay (a new phone needs the user's Connect).
    pub start_wait: Duration,
    /// WCP_VMF_PORT_SECS: longest wait for TCP 5000 after 129:20.
    pub port_wait: Duration,
    /// WCP_VMF_RETRY_SECS: after a start that failed, no new try for the same phone for this long.
    pub retry_after: Duration,
    /// WCP_VMF_CLOSE_WAIT_MS: at the end of a session, longest wait for carplay_App's 195:2 (it has closed and
    /// told the HMI) before step 3 and the remove; the tested kit waited 3 s after the session.
    pub close_wait: Duration,
    /// WCP_VMF_CABLE_TYPES: 200:1 device types from connect_mgr that mean "a real USB device is in" (1 iOS, 2 Android).
    pub cable_types: Vec<u8>,
    /// The VMF log: WCP_VMF_LOG, else `<WCP_CARD_DIR>/wcp-vmf.txt` when that folder exists (the SD card), else
    /// /tmp/run/wcp/vmf.log. If the card cannot be written, /tmp/run/wcp/vmf.log.
    pub log: PathBuf,
    /// WCP_VMF_LOG_MAX: bytes per VMF log file before it moves to `.1` (default 1 MiB, so at most 2 MiB).
    pub log_max: u64,
}

pub const TMP_LOG: &str = "/tmp/run/wcp/vmf.log";

impl Settings {
    pub fn from_lookup(get: &dyn Fn(&str) -> Option<String>) -> Settings {
        let ms = |k: &str, d: u64| Duration::from_millis(get(k).and_then(|v| v.trim().parse().ok()).unwrap_or(d));
        let secs = |k: &str, d: u64| Duration::from_secs(get(k).and_then(|v| v.trim().parse().ok()).unwrap_or(d));
        Settings {
            helper: get("WCP_VMF_HELPER").unwrap_or_else(|| "/opt/wcp/wcp-vmf".into()),
            flag: PathBuf::from(get("WCP_WIRELESS_FLAG").unwrap_or_else(|| "/tmp/wcp/wireless-session".into())),
            phone: get("WCP_PHONE_BT").and_then(|v| crate::phones::parse_addr(&v)),
            name: get("WCP_PHONE_NAME").filter(|v| !v.trim().is_empty()),
            phones_file: PathBuf::from(get("WCP_PHONES_FILE").unwrap_or_else(|| crate::phones::PHONES.into())),
            serial_wait: ms("WCP_VMF_SERIAL_WAIT_MS", 2000),
            step_gap: ms("WCP_VMF_STEP_MS", 1000),
            start_wait: secs("WCP_VMF_START_SECS", 45),
            port_wait: secs("WCP_VMF_PORT_SECS", 15),
            retry_after: secs("WCP_VMF_RETRY_SECS", 120),
            close_wait: ms("WCP_VMF_CLOSE_WAIT_MS", 2000),
            cable_types: get("WCP_VMF_CABLE_TYPES")
                .map(|v| v.split(|c: char| c == ',' || c.is_whitespace()).filter_map(|t| t.parse().ok()).collect())
                .unwrap_or_else(|| vec![1, 2]),
            log: get("WCP_VMF_LOG").map(PathBuf::from).unwrap_or_else(|| match get("WCP_CARD_DIR").map(PathBuf::from) {
                Some(d) if d.is_dir() => d.join("wcp-vmf.txt"),
                _ => PathBuf::from(TMP_LOG),
            }),
            log_max: get("WCP_VMF_LOG_MAX").and_then(|v| v.trim().parse().ok()).unwrap_or(1 << 20),
        }
    }
}

// ---------- the helper and what it hears ----------

struct Seen {
    next: u64,
    /// (sequence number, message, our own message coming back)
    log: VecDeque<(u64, Msg, bool)>,
}

pub struct Bus {
    out: Mutex<Option<Box<dyn Write + Send>>>,
    child: Mutex<Option<Child>>,
    seen: Mutex<Seen>,
    cv: Condvar,
    cable: Mutex<Option<String>>,
    /// Our sends of the last few seconds: a VMF client may get its own messages back (unknown); those must not
    /// count as connect_mgr's.
    own: Mutex<VecDeque<(Instant, Msg)>>,
    alive: AtomicBool,
    ready: AtomicBool,
    echo_noted: AtomicBool,
    gen: std::sync::atomic::AtomicU64,
    cable_types: Vec<u8>,
    /// Messages handed to the current helper, and its `sent` answers (it prints one after each send to VMF):
    /// at a stop, wcpd exits only once both match (`finish`).
    handed: std::sync::atomic::AtomicU64,
    acked: std::sync::atomic::AtomicU64,
}

static BUS: OnceLock<Arc<Bus>> = OnceLock::new();

/// connect_mgr reports a real USB device (Guard::check, every 0.5 s). Only with WCP_RADIO_HOOK=vmf.
pub fn cable_now() -> Option<String> {
    BUS.get()?.cable()
}

impl Bus {
    pub fn new(cable_types: Vec<u8>) -> Bus {
        Bus {
            out: Mutex::new(None),
            child: Mutex::new(None),
            seen: Mutex::new(Seen { next: 1, log: VecDeque::new() }),
            cv: Condvar::new(),
            cable: Mutex::new(None),
            own: Mutex::new(VecDeque::new()),
            alive: AtomicBool::new(false),
            ready: AtomicBool::new(false),
            echo_noted: AtomicBool::new(false),
            gen: std::sync::atomic::AtomicU64::new(0),
            cable_types,
            handed: std::sync::atomic::AtomicU64::new(0),
            acked: std::sync::atomic::AtomicU64::new(0),
        }
    }

    /// Start (or restart) the helper with the spy groups; its lines go to `feed` on a thread.
    pub fn spawn(self: &Arc<Self>, program: &str) -> Result<(), String> {
        if let Some(mut c) = self.child.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        // Its own process group: a TERM or Ctrl-C meant for wcpd's group must not end the helper before wcpd's
        // clean stop has sent the end messages through it (it ends with `quit` or when wcpd's pipe closes).
        let mut c = Command::new(program)
            .args(SPY_GROUPS.iter().map(|g| g.to_string()))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .spawn()
            .map_err(|e| format!("VMF helper {program}: {e}"))?;
        let (Some(stdin), Some(stdout), Some(stderr)) = (c.stdin.take(), c.stdout.take(), c.stderr.take()) else { return Err("VMF helper: no pipes".into()) };
        std::thread::spawn(move || {
            for l in BufReader::new(stderr).lines().map_while(Result::ok) {
                say(&format!("vmf: helper stderr: {l}"));
            }
        });
        // What connect_mgr said before this helper ran is unknown: a cable is judged again from here (sysfs still counts).
        if let Some(w) = self.cable.lock().unwrap_or_else(|e| e.into_inner()).take() {
            say(&format!("vmf: forgetting the old cable state ({w}) with the new helper"));
        }
        *self.out.lock().unwrap_or_else(|e| e.into_inner()) = Some(Box::new(stdin));
        *self.child.lock().unwrap_or_else(|e| e.into_inner()) = Some(c);
        self.ready.store(false, Ordering::SeqCst);
        self.alive.store(true, Ordering::SeqCst);
        self.handed.store(0, Ordering::SeqCst);
        self.acked.store(0, Ordering::SeqCst);
        let gen = self.gen.fetch_add(1, Ordering::SeqCst) + 1;
        say(&format!("vmf: helper {program} started, spying on groups {SPY_GROUPS:?}"));
        let me = self.clone();
        std::thread::spawn(move || {
            for l in BufReader::new(stdout).lines() {
                match l {
                    Ok(l) if me.gen.load(Ordering::SeqCst) == gen => me.feed(&l),
                    Ok(_) => {} // an older helper's last words after a restart
                    Err(_) => break,
                }
            }
            if me.gen.load(Ordering::SeqCst) != gen {
                return; // replaced by a newer helper: its state is not ours to clear
            }
            me.alive.store(false, Ordering::SeqCst);
            me.ready.store(false, Ordering::SeqCst);
            *me.out.lock().unwrap_or_else(|e| e.into_inner()) = None;
            if let Some(mut c) = me.child.lock().unwrap_or_else(|e| e.into_inner()).take() {
                let st = c.wait().map(|s| s.to_string()).unwrap_or_default();
                say(&format!("vmf: helper ended ({st}); no radio messages until the next wireless start restarts it"));
            }
            me.cv.notify_all();
        });
        Ok(())
    }

    /// One line from the helper.
    pub fn feed(&self, line: &str) {
        let line = line.trim_end();
        if line.starts_with("ready") {
            self.ready.store(true, Ordering::SeqCst);
            self.alive.store(true, Ordering::SeqCst);
            say(&format!("vmf: helper {line}"));
        } else if let Some(m) = Msg::parse(line) {
            let echo = self.take_own(&m);
            if echo && !self.echo_noted.swap(true, Ordering::Relaxed) {
                say("vmf: note: VMF hands our own messages back to us (ignored for the cable check)");
            }
            if !echo {
                self.track_cable(&m);
            }
            if (m.grp, m.sub) != HEARTBEAT && !echo {
                say(&format!("vmf <- {}", m.describe()));
            } else {
                // heartbeats and our own messages coming back: the VMF log only
                vmf_file(&format!("vmf <- {}{}", m.describe(), if echo { " (our own, back)" } else { "" }), false);
            }
            let mut s = self.seen.lock().unwrap_or_else(|e| e.into_inner());
            let n = s.next;
            s.next += 1;
            s.log.push_back((n, m, echo));
            while s.log.len() > 512 {
                s.log.pop_front();
            }
        } else if let Some(r) = line.strip_prefix("sent ") {
            self.acked.fetch_add(1, Ordering::SeqCst);
            vmf_file(&format!("vmf: helper: {line}"), false);
            if r.split_whitespace().nth(3).and_then(|v| v.parse::<i64>().ok()).is_some_and(|rc| rc < 0) {
                say(&format!("vmf: the helper's send failed: {line}"));
            }
        } else if !line.is_empty() {
            say(&format!("vmf: helper: {line}"));
        }
        self.cv.notify_all();
    }

    fn take_own(&self, m: &Msg) -> bool {
        let mut own = self.own.lock().unwrap_or_else(|e| e.into_inner());
        own.retain(|(t, _)| t.elapsed() < Duration::from_secs(3));
        match own.iter().position(|(_, o)| o == m) {
            Some(i) => {
                own.remove(i);
                true
            }
            None => false,
        }
    }

    /// connect_mgr's 200:1 `[event, type, usb_mode, apps, x]`: an add of an iOS (1) or Android (2) device means a real
    /// USB device (a cable). Its remove of that type clears it. Our own adds are type 0.
    fn track_cable(&self, m: &Msg) {
        if (m.grp, m.sub) != (200, 1) || m.data.len() < 2 || !self.cable_types.contains(&m.data[1]) {
            return;
        }
        let kind = match m.data[1] {
            1 => "iOS",
            2 => "Android",
            _ => "other",
        };
        let mut c = self.cable.lock().unwrap_or_else(|e| e.into_inner());
        match m.data[0] {
            0 => {
                say(&format!("vmf: connect_mgr reports a USB {kind} device ({}): treated as a cable, wireless yields", m.describe()));
                *c = Some(format!("connect_mgr reports a USB {kind} device (VMF 200:1 {:?})", m.data));
            }
            1 if c.is_some() => {
                say(&format!("vmf: connect_mgr reports the USB {kind} device removed: no cable from VMF's point of view"));
                *c = None;
            }
            _ => {}
        }
    }

    pub fn cable(&self) -> Option<String> {
        self.cable.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn alive(&self) -> bool {
        self.alive.load(Ordering::SeqCst)
    }

    pub fn seq(&self) -> u64 {
        self.seen.lock().unwrap_or_else(|e| e.into_inner()).next - 1
    }

    /// The first message after `after` (not our own coming back) that `pred` accepts.
    pub fn find_since(&self, after: u64, pred: impl Fn(&Msg) -> bool) -> Option<Msg> {
        self.find_between(after, u64::MAX, pred)
    }

    /// The same, among the messages numbered `after + 1 ..= upto`.
    pub fn find_between(&self, after: u64, upto: u64, pred: impl Fn(&Msg) -> bool) -> Option<Msg> {
        let s = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        s.log.iter().find(|(n, m, echo)| *n > after && *n <= upto && !*echo && pred(m)).map(|(_, m, _)| m.clone())
    }

    /// Sleep until something is heard or `d` passes.
    fn nap(&self, d: Duration) {
        let g = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        let _ = self.cv.wait_timeout(g, d);
    }

    pub fn send(&self, m: &Msg) -> Result<(), String> {
        let mut o = self.out.lock().unwrap_or_else(|e| e.into_inner());
        let w = o.as_mut().ok_or("the VMF helper is not running")?;
        self.own.lock().unwrap_or_else(|e| e.into_inner()).push_back((Instant::now(), m.clone()));
        w.write_all(m.to_line().as_bytes()).and_then(|_| w.flush()).map_err(|e| format!("VMF helper: {e}"))?;
        self.handed.fetch_add(1, Ordering::SeqCst);
        say(&format!("vmf -> {}", m.describe()));
        Ok(())
    }

    /// wcpd is stopping: wait (at most `max`) until the helper has answered `sent` for everything handed to it,
    /// then ask it to disconnect and end (`quit`) and wait for that too.
    pub fn finish(&self, max: Duration) {
        let t = Instant::now();
        let all = |b: &Bus| b.acked.load(Ordering::SeqCst) >= b.handed.load(Ordering::SeqCst);
        while self.alive() && !all(self) && t.elapsed() < max {
            self.nap(Duration::from_millis(50));
        }
        if !self.alive() {
            return;
        }
        let (h, a) = (self.handed.load(Ordering::SeqCst), self.acked.load(Ordering::SeqCst));
        if a < h {
            say(&format!("vmf: stopping: the helper answered {a} of {h} sends within {} ms", max.as_millis()));
        }
        if let Some(w) = self.out.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
            let _ = w.write_all(b"quit\n").and_then(|_| w.flush());
        }
        let t = Instant::now();
        while self.alive() && t.elapsed() < Duration::from_secs(2) {
            self.nap(Duration::from_millis(50));
        }
        say(&format!("vmf: stopping: helper {}", if self.alive() { "still running (its pipe closes when wcpd exits)" } else { "ended" }));
    }
}

/// carplayd's AirPlay server listens: a LISTEN row (state 0A) with local port `port` in proc/net/tcp or tcp6 under
/// `root`. Read only; never probe-connect (carplayd has its own second-client policy).
pub fn listening(root: &Path, port: u16) -> bool {
    ["proc/net/tcp", "proc/net/tcp6"].iter().any(|t| {
        std::fs::read_to_string(root.join(t)).unwrap_or_default().lines().skip(1).any(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            f.len() > 3 && f[3] == "0A" && f[1].rsplit(':').next().and_then(|p| u16::from_str_radix(p, 16).ok()) == Some(port)
        })
    })
}

// ---------- the radio control ----------

/// At wcpd start: a flag left by an earlier wcpd (crash, kill) must not make the plug-in report a Wi-Fi network for a
/// cable start (the plug-in also checks pid= and the age, docs/design/dual-mode-plugin.md §4).
fn clear_stale_flag(p: &Path) {
    if std::fs::remove_file(p).is_ok() {
        say(&format!("vmf: removed a stale plug-in flag {} from an earlier run", p.display()));
    }
    let _ = std::fs::remove_file(p.with_extension("tmp"));
}

enum Stop {
    /// A cable device appeared: send nothing more.
    Cable(String),
    /// Anything else: undo what was sent.
    Failed(String),
}

pub struct VmfControl {
    bus: Arc<Bus>,
    s: Settings,
    guard: Guard,
    /// Our "device added" is on the radio (sent, not yet undone): the serial.
    started: Option<String>,
    /// The sequence number when CarPlay came up (for carplay_App's 195:2 at the end).
    up_at: Option<u64>,
    /// `Block::Foreign` ended the session: the next end sends nothing.
    yielded: bool,
    failed: Option<([u8; 6], Instant)>,
    /// Our 201:3 of this session (None: name unknown), messages checked for a foreign 201:3 up to this number,
    /// the last re-send and how many there were.
    name: Option<Msg>,
    name_seq: u64,
    name_sent: Option<Instant>,
    name_resends: u32,
    name_noted: bool,
}

impl VmfControl {
    /// Start the helper now (so cable messages are heard while no session runs).
    pub fn start(cfg: &super::Config) -> VmfControl {
        match open_log(&cfg.vmf.log, Path::new(TMP_LOG), cfg.vmf.log_max) {
            Some(p) if p == cfg.vmf.log => super::log(&format!("vmf: logging every VMF message to {}", p.display())),
            Some(p) => super::log(&format!("vmf: cannot write {}; VMF log in {} instead", cfg.vmf.log.display(), p.display())),
            None => super::log("vmf: no VMF log file could be opened"),
        }
        say(&format!(
            "vmf: radio side by VMF; cable types {:?}, serial wait {} ms, step gap {} ms, start wait {} s, port wait {} s, retry after {} s",
            cfg.vmf.cable_types,
            cfg.vmf.serial_wait.as_millis(),
            cfg.vmf.step_gap.as_millis(),
            cfg.vmf.start_wait.as_secs(),
            cfg.vmf.port_wait.as_secs(),
            cfg.vmf.retry_after.as_secs()
        ));
        clear_stale_flag(&cfg.vmf.flag);
        let bus = BUS.get_or_init(|| Arc::new(Bus::new(cfg.vmf.cable_types.clone()))).clone();
        if let Err(e) = bus.spawn(&cfg.vmf.helper) {
            say(&format!("vmf: {e}; tried again at the next wireless start"));
        }
        VmfControl::with_bus(bus, cfg.vmf.clone(), cfg.guard())
    }

    fn with_bus(bus: Arc<Bus>, s: Settings, guard: Guard) -> VmfControl {
        VmfControl {
            bus,
            s,
            guard,
            started: None,
            up_at: None,
            yielded: false,
            failed: None,
            name: None,
            name_seq: 0,
            name_sent: None,
            name_resends: 0,
            name_noted: false,
        }
    }

    fn phone(&self) -> Option<[u8; 6]> {
        self.s.phone.or(*BT_PHONE.lock().unwrap_or_else(|e| e.into_inner()))
    }

    /// The iPhone's name and where it came from: the test setting, the Bluetooth flow, the phones list file.
    fn phone_name(&self, addr: &[u8; 6]) -> Option<(String, &'static str)> {
        if let Some(n) = &self.s.name {
            return Some((n.clone(), "WCP_PHONE_NAME, test setting"));
        }
        let bt = BT_NAMES.lock().unwrap_or_else(|e| e.into_inner()).iter().find(|(a, _)| a == addr).map(|(_, n)| n.clone());
        if let Some(n) = bt {
            return Some((n, "Bluetooth"));
        }
        let path = self.s.phones_file.to_string_lossy().into_owned();
        crate::phones::Registry::load_from(&path).get(addr).map(|p| p.name.clone()).filter(|n| !n.is_empty()).map(|n| (n, "phones list"))
    }

    /// A cable device right now: sysfs (Apple USB device, usb0 in use) or connect_mgr's own add.
    fn cable(&self) -> Option<String> {
        self.guard.wired().or_else(|| self.bus.cable())
    }

    fn port_up(&self) -> bool {
        listening(&self.guard.root, self.guard.airplay_port)
    }

    /// The plug-in's flag (plugin/wcpdev.c `wireless_ok`): pid, Wi-Fi interface, uptime when written.
    fn flag(&self, on: bool) -> bool {
        let p = &self.s.flag;
        if !on {
            let _ = std::fs::remove_file(p);
            return true;
        }
        let up = std::fs::read_to_string("/proc/uptime").unwrap_or_default();
        let up = up.split_whitespace().next().unwrap_or("0");
        let text = format!("pid={}\nif={}\nup={up}\n", std::process::id(), self.guard.iface);
        let tmp = p.with_extension("tmp");
        let r = p.parent().map_or(Ok(()), std::fs::create_dir_all).and_then(|_| std::fs::write(&tmp, text)).and_then(|_| std::fs::rename(&tmp, p));
        if let Err(e) = &r {
            say(&format!("vmf: cannot write the plug-in flag {}: {e}", p.display()));
        }
        r.is_ok()
    }

    fn ensure_helper(&self) -> Result<(), String> {
        if !self.bus.alive() {
            self.bus.spawn(&self.s.helper)?;
        }
        let t = Instant::now();
        while !self.bus.ready.load(Ordering::SeqCst) {
            if !self.bus.alive() || t.elapsed() > Duration::from_secs(12) {
                return Err("vmf: the helper did not connect to VMF".into());
            }
            self.bus.nap(Duration::from_millis(100));
        }
        Ok(())
    }

    /// Wait up to `d` for `done`, checking every 100 ms (or at each message) that no cable came, the dongle is
    /// still in and the helper still runs.
    fn wait(&self, d: Duration, mut done: impl FnMut(&Self) -> bool) -> Result<bool, Stop> {
        let t = Instant::now();
        loop {
            if let Some(w) = self.cable() {
                return Err(Stop::Cable(w));
            }
            if let Some(b) = self.guard.dongle() {
                return Err(Stop::Failed(format!("{b}")));
            }
            if !self.bus.alive() {
                return Err(Stop::Failed("the VMF helper ended".into()));
            }
            if super::STOPPING.load(Ordering::SeqCst) {
                return Err(Stop::Failed("wcpd is stopping".into()));
            }
            if super::STANDBY.load(Ordering::SeqCst) {
                return Err(Stop::Failed("the radio went to standby".into()));
            }
            if done(self) {
                return Ok(true);
            }
            if t.elapsed() >= d {
                return Ok(false);
            }
            self.bus.nap(Duration::from_millis(100).min(d.saturating_sub(t.elapsed())).max(Duration::from_millis(1)));
        }
    }

    fn pause(&self, d: Duration) -> Result<(), Stop> {
        self.wait(d, |_| false).map(|_| ())
    }

    fn send(&self, m: &Msg) -> Result<(), Stop> {
        if let Some(w) = self.cable() {
            return Err(Stop::Cable(w));
        }
        self.bus.send(m).map_err(Stop::Failed)
    }

    fn sequence(&mut self, serial: &str, name: Option<Msg>, seq0: u64, before: bool) -> Result<(), Stop> {
        self.send(&Msg::device_added(APPS_CARPLAY))?;
        self.started = Some(serial.to_string());
        // connect_mgr answers the HMI's name and serial requests with its own 201:3 and 201:4 (zeros / empty with no
        // device). Ours must come after them, or the HMI shows and keys the phone on connect_mgr's texts.
        let (mut cm, mut cm_name) = (None, None);
        self.wait(self.s.serial_wait, |me| {
            cm = me.bus.find_since(seq0, |m| (m.grp, m.sub) == (201, 4));
            cm_name = me.bus.find_since(seq0, |m| (m.grp, m.sub) == (201, 3));
            cm.is_some() && cm_name.is_some()
        })?;
        match &cm_name {
            Some(m) if m.name_text().is_empty() => say(&format!("vmf: connect_mgr's own (empty) name came first ({} bytes)", m.data.len())),
            Some(m) => say(&format!("vmf: connect_mgr sent a name of its own ({:?}) with no cable seen; ours follows", m.name_text())),
            None => say(&format!("vmf: no name (201:3) from connect_mgr within {} ms", self.s.serial_wait.as_millis())),
        }
        match &cm {
            Some(m) if m.serial_text().is_empty() => say("vmf: connect_mgr's own (empty) serial came first, as in the emulator"),
            Some(m) => say(&format!("vmf: connect_mgr sent a serial of its own ({:?}) with no cable seen; ours follows and replaces it", m.serial_text())),
            None => say(&format!("vmf: no serial from connect_mgr within {} ms; sending ours", self.s.serial_wait.as_millis())),
        }
        if cm.is_some() || cm_name.is_some() {
            self.pause(Duration::from_millis(300))?;
        }
        let ours = Msg::serial(serial).map_err(Stop::Failed)?;
        if let Some(n) = &name {
            self.send(n)?;
        }
        self.name_seq = self.bus.seq();
        self.send(&ours)?;
        let seq_ours = self.bus.seq();
        self.pause(self.s.step_gap)?;
        self.send(&Msg::link_step(2, 1))?;
        self.pause(self.s.step_gap)?;
        self.send(&Msg::link_step(5, 1))?;
        say(&format!(
            "vmf: waiting up to {} s for the radio to start CarPlay (a known phone: page 113 \"Connecting through Apple CarPlay\" and the HMI starts it; a new phone: page 115, press Connect on the radio)",
            self.s.start_wait.as_secs()
        ));
        let mut refreshed = Instant::now();
        let mut late_noted = false;
        let started = self.wait(self.s.start_wait, |me| {
            if refreshed.elapsed() > Duration::from_secs(5) {
                let _ = me.flag(true); // the plug-in takes the flag only if it is under 60 s old
                refreshed = Instant::now();
            }
            if !late_noted && me.bus.find_since(seq_ours, |m| (m.grp, m.sub) == (201, 4) && *m != ours).is_some() {
                say("vmf: WARNING: another serial (201:4) came after ours; the HMI may not know this phone");
                late_noted = true;
            }
            me.bus.find_since(seq0, |m| (m.grp, m.sub) == (129, 20)).is_some() || (!before && me.port_up())
        })?;
        if !started {
            return Err(Stop::Failed(format!(
                "CarPlay did not start within {} s for {serial} (no 129:20 from the HMI, TCP {} not listening). A new phone needs Connect on the radio's screen; or CarPlay is off in the App-Connect settings; or carplay_App was busy",
                self.s.start_wait.as_secs(),
                self.guard.airplay_port
            )));
        }
        let hmi = self.bus.find_since(seq0, |m| (m.grp, m.sub) == (129, 20)).is_some();
        say(&format!("vmf: {}", if hmi { "the HMI asked carplay_App to start CarPlay (129:20)" } else { "TCP 5000 started listening" }));
        if before {
            say("vmf: TCP 5000 was already listening before this start; giving carplayd 1 s");
            self.pause(Duration::from_secs(1))?;
        }
        if !self.wait(self.s.port_wait, |me| me.port_up())? {
            return Err(Stop::Failed(format!(
                "carplayd's AirPlay server did not listen on TCP {} within {} s after 129:20 (is the dual-mode device plug-in in place? see /tmp/wcp/devplugin.log)",
                self.guard.airplay_port,
                self.s.port_wait.as_secs()
            )));
        }
        say(&format!("vmf: carplayd listens on TCP {}: connecting", self.guard.airplay_port));
        Ok(())
    }

    fn undo(&mut self, why: &str) {
        let _ = self.flag(false);
        self.name = None;
        let up_at = self.up_at.take();
        let yielded = std::mem::take(&mut self.yielded);
        let Some(serial) = self.started.take() else { return };
        if yielded {
            say(&format!("vmf: {why}; another client holds carplayd's session (wired): sending nothing on VMF"));
            return;
        }
        // After a real session: let carplay_App close and tell the HMI (195:2) first, as the tested kit did
        // (it waited 3 s), so the next start does not find carplay_App still busy. Cable checks go on meanwhile.
        if let (Some(seq), true) = (up_at, self.bus.alive()) {
            let t = Instant::now();
            while t.elapsed() < self.s.close_wait && self.cable().is_none() && self.bus.alive() {
                if self.bus.find_since(seq, |m| (m.grp, m.sub) == (195, 2)).is_some() {
                    break;
                }
                self.bus.nap(Duration::from_millis(100));
            }
            match self.bus.find_since(seq, |m| (m.grp, m.sub) == (195, 2)) {
                Some(_) => say(&format!("vmf: carplay_App closed (195:2) after {} ms", t.elapsed().as_millis())),
                None if self.cable().is_some() => say("vmf: cable present: not waiting for carplay_App's 195:2"),
                None => say(&format!("vmf: no 195:2 from carplay_App within {} ms; going on", self.s.close_wait.as_millis())),
            }
        }
        if let Some(w) = self.cable() {
            say(&format!(
                "vmf: {why}; {w}: sending nothing on VMF (connect_mgr's own messages about the cable device take over; step 3 or a typed remove now would hit the real phone)"
            ));
            return;
        }
        if !self.bus.alive() {
            say(&format!("vmf: {why}; the helper is not running, so {serial} stays \"authenticated\" in the HMI until the next remove"));
            return;
        }
        say(&format!("vmf: {why}; telling the HMI that {serial} has gone"));
        // A plain sleep, not `pause`: a missing dongle (the usual reason to be here) must not stop the undo; a cable
        // still does (send checks it).
        let r = self.send(&Msg::link_step(3, 0)).and_then(|_| {
            std::thread::sleep(Duration::from_millis(300));
            self.send(&Msg::device_removed_ios(APPS_CARPLAY))
        });
        match r {
            Ok(()) => {}
            Err(Stop::Cable(w)) => say(&format!("vmf: {w}: stopped undoing, sending nothing more")),
            Err(Stop::Failed(e)) => say(&format!("vmf: undo incomplete: {e}")),
        }
    }
}

impl RadioControl for VmfControl {
    fn name(&self) -> String {
        format!("vmf (helper {})", self.s.helper)
    }

    fn begin(&mut self) -> Result<(), String> {
        if self.started.is_some() {
            self.undo("an older start was never ended");
        }
        let addr = self.phone().ok_or(
            "vmf: no Bluetooth address for this iPhone, so no fixed serial for the radio's phone list; not starting (no made-up serials)",
        )?;
        let serial = serial_for(&addr);
        if let Some((a, t)) = self.failed {
            if a == addr && t.elapsed() < self.s.retry_after {
                return Err(format!(
                    "vmf: the last start for {serial} failed {} s ago; not trying again for {} s",
                    t.elapsed().as_secs(),
                    (self.s.retry_after - t.elapsed()).as_secs()
                ));
            }
        }
        if let Some(w) = self.cable() {
            // the plug-in would refuse too: it never reports Wi-Fi while usb0 is in use (link up) or an Apple (05ac) USB device exists
            say(&format!("vmf: not starting: {w}; no flag, nothing sent on VMF"));
            return Err(format!("vmf: {w}; sending nothing"));
        }
        if let Some(b) = self.guard.dongle() {
            return Err(format!("vmf: {b}"));
        }
        self.ensure_helper()?;
        let before = self.port_up();
        let seq0 = self.bus.seq();
        say(&format!("vmf: starting CarPlay on the radio for {serial}{}", if self.s.phone.is_some() { " (from WCP_PHONE_BT, test setting)" } else { "" }));
        let name = match self.phone_name(&addr) {
            Some((n, from)) => match Msg::device_name(&n) {
                Some(m) => {
                    say(&format!("vmf: name for the App-Connect tile: {:?} ({from}) -> {:?}", n, m.name_text()));
                    Some(m)
                }
                None => {
                    say(&format!("vmf: the name {n:?} ({from}) has nothing the radio can show; no name (201:3) of ours"));
                    None
                }
            },
            None => {
                say("vmf: this iPhone's name is not known yet; no name (201:3) of ours, the App-Connect tile stays empty");
                None
            }
        };
        self.name = name.clone();
        self.name_sent = None;
        self.name_resends = 0;
        self.name_noted = false;
        // Before anything on VMF (a known phone's 129:20 follows step 5 within a second): without the flag the
        // plug-in stays stock and carplayd never listens, so a failed write ends the start here.
        if !self.flag(true) {
            return Err("vmf: cannot write the dual-mode plug-in's flag; not starting".into());
        }
        say(&format!("vmf: plug-in flag {} written (pid {}, if {})", self.s.flag.display(), std::process::id(), self.guard.iface));
        match self.sequence(&serial, name, seq0, before) {
            Ok(()) => {
                self.failed = None;
                self.up_at = Some(seq0);
                Ok(())
            }
            Err(Stop::Cable(w)) => {
                let _ = self.flag(false);
                self.started = None;
                say(&format!("vmf: {w}: wireless start abandoned, sending nothing more"));
                Err(format!("vmf: {w}"))
            }
            Err(Stop::Failed(e)) => {
                say(&format!("vmf: start failed: {e}"));
                // Standby is not the phone's or the radio's fault: the phone may try again as soon as the radio wakes.
                if !super::STANDBY.load(Ordering::SeqCst) {
                    self.failed = Some((addr, Instant::now()));
                }
                self.undo("start failed");
                Err(format!("vmf: {e}"))
            }
        }
    }

    fn end(&mut self) {
        self.undo("wireless session over");
    }

    fn finish(&mut self) {
        self.bus.finish(Duration::from_secs(2));
    }

    fn yield_to_wired(&mut self) {
        self.yielded = true;
    }

    /// During the session: a foreign 201:3 (connect_mgr's answer to the HMI after another 200:1 add) replaced our
    /// name in the tile: send ours again. Not with a cable device present (then connect_mgr's name is the right one
    /// and the translator yields), not after a yield, not more than NAME_RESENDS times, at most every 2 s.
    fn tick(&mut self) {
        let Some(ours) = self.name.clone() else { return };
        if self.started.is_none() || self.up_at.is_none() || self.yielded || !self.bus.alive() {
            return;
        }
        if self.name_sent.is_some_and(|t| t.elapsed() < NAME_RESEND_GAP) {
            return;
        }
        let upto = self.bus.seq();
        let text = ours.name_text();
        let foreign = self.bus.find_between(self.name_seq, upto, |m| (m.grp, m.sub) == (201, 3) && m.name_text() != text);
        self.name_seq = upto;
        let Some(f) = foreign else { return };
        if let Some(w) = self.cable() {
            say(&format!("vmf: another name {:?} came during the session, with {w}: not sending ours", f.name_text()));
            return;
        }
        if self.name_resends >= NAME_RESENDS {
            if !self.name_noted {
                say(&format!("vmf: another name {:?} came; ours was sent again {NAME_RESENDS} times already: leaving it", f.name_text()));
                self.name_noted = true;
            }
            return;
        }
        say(&format!("vmf: another name {:?} replaced ours in the App-Connect tile: sending ours again", f.name_text()));
        match self.send(&ours) {
            Ok(()) => {
                self.name_resends += 1;
                self.name_sent = Some(Instant::now());
                self.name_seq = self.bus.seq();
            }
            Err(Stop::Cable(w)) => say(&format!("vmf: {w}: not sending our name")),
            Err(Stop::Failed(e)) => say(&format!("vmf: our name could not be sent again: {e}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn message_bytes() {
        assert_eq!(Msg::device_added(APPS_CARPLAY), Msg { grp: 200, sub: 1, data: vec![0, 0, 1, 0x18, 0] });
        assert_eq!(Msg::device_removed_ios(APPS_CARPLAY), Msg { grp: 200, sub: 1, data: vec![1, 1, 0, 0x18, 0] });
        assert_eq!(Msg::link_step(2, 1), Msg { grp: 201, sub: 8, data: vec![2, 1] });
        assert_eq!(Msg::link_step(5, 1).data, vec![5, 1]);
        assert_eq!(Msg::link_step(3, 0).data, vec![3, 0]);
        assert_eq!(Msg::device_added(APPS_CARPLAY).to_line(), "send 200 1 0 0 1 24 0\n");
        assert_eq!(Msg::device_removed_ios(APPS_CARPLAY).to_line(), "send 200 1 1 1 0 24 0\n");
        assert_eq!(Msg::link_step(3, 0).to_line(), "send 201 8 3 0\n");
    }

    #[test]
    fn serial_from_bluetooth_address() {
        // kernel order (last byte first) in, written order out
        assert_eq!(serial_for(&[1, 2, 3, 4, 5, 6]), "WCP-060504030201");
        let a = crate::phones::parse_addr("AA:BB:CC:0D:0E:0F").unwrap();
        assert_eq!(serial_for(&a), "WCP-AABBCC0D0E0F");
        assert_eq!(serial_for(&a), serial_for(&a.clone()), "same phone, same serial");
        let m = Msg::serial(&serial_for(&a)).unwrap();
        assert_eq!((m.grp, m.sub), (201, 4));
        assert_eq!(m.data, b"WCP-AABBCC0D0E0F\0".to_vec());
        assert_eq!(m.data.len(), 17);
        assert_eq!(m.to_line(), "send 201 4 87 67 80 45 65 65 66 66 67 67 48 68 48 69 48 70 0\n");
    }

    #[test]
    fn serial_limits() {
        assert_eq!(Msg::serial(&"A".repeat(49)).unwrap().data.len(), 50);
        assert!(Msg::serial(&"A".repeat(50)).is_err());
        assert!(Msg::serial("").is_err());
        assert!(Msg::serial("WCP 1").is_err());
        assert!(Msg::serial("WCP-\u{e9}").is_err());
        assert!(Msg::serial("a.b_c:d-1").is_ok());
    }

    #[test]
    fn spied_lines() {
        assert_eq!(Msg::parse("msg 200 1 5 00 01 01 18 01"), Some(Msg::new(200, 1, &[0, 1, 1, 0x18, 1])));
        assert_eq!(Msg::parse("msg 129 20 0"), Some(Msg::new(129, 20, &[])));
        assert_eq!(Msg::parse("msg 201 4 1 00").unwrap().serial_text(), "");
        assert_eq!(Msg::parse("msg 201 4 4 41 42 00 43").unwrap().serial_text(), "AB");
        assert_eq!(Msg::parse("msg 300 1 0"), None);
        assert_eq!(Msg::parse("msg 200 1 1 zz"), None);
        assert_eq!(Msg::parse("sent 200 1 5 0"), None);
    }

    #[test]
    fn settings_defaults_and_overrides() {
        let s = Settings::from_lookup(&|_| None);
        assert_eq!(s.helper, "/opt/wcp/wcp-vmf");
        assert_eq!(s.flag, PathBuf::from("/tmp/wcp/wireless-session"));
        assert_eq!((s.serial_wait, s.step_gap), (Duration::from_secs(2), Duration::from_secs(1)));
        assert_eq!((s.start_wait.as_secs(), s.port_wait.as_secs(), s.retry_after.as_secs()), (45, 15, 120));
        assert_eq!(s.cable_types, vec![1, 2]);
        assert_eq!(s.phone, None);
        assert_eq!((s.log.clone(), s.log_max), (PathBuf::from(TMP_LOG), 1 << 20));
        let card = std::env::temp_dir();
        let s2 = Settings::from_lookup(&|k| (k == "WCP_CARD_DIR").then(|| card.display().to_string()));
        assert_eq!(s2.log, card.join("wcp-vmf.txt"));
        let s2 = Settings::from_lookup(&|k| (k == "WCP_CARD_DIR").then(|| "/no/such/card".to_string()));
        assert_eq!(s2.log, PathBuf::from(TMP_LOG), "no card: /tmp only");
        let s = Settings::from_lookup(&|k| match k {
            "WCP_VMF_CABLE_TYPES" => Some("1".into()),
            "WCP_PHONE_BT" => Some("06:05:04:03:02:01".into()),
            "WCP_VMF_STEP_MS" => Some("50".into()),
            _ => None,
        });
        assert_eq!((s.cable_types, s.phone, s.step_gap), (vec![1], Some([1, 2, 3, 4, 5, 6]), Duration::from_millis(50)));
    }

    #[test]
    fn cable_from_connect_mgr() {
        let b = Bus::new(vec![1, 2]);
        b.feed("msg 200 1 5 01 01 00 ff 00"); // boot-time removes
        b.feed("msg 200 1 5 01 02 00 ff 00");
        assert_eq!(b.cable(), None);
        b.feed("msg 200 1 5 00 00 01 18 00"); // a type-0 add (ours, or anyone's): not a cable
        assert_eq!(b.cable(), None);
        b.feed("msg 200 1 5 00 01 01 18 00"); // connect_mgr: iOS added
        assert!(b.cable().unwrap().contains("iOS"));
        b.feed("msg 200 1 5 01 01 00 18 00");
        assert_eq!(b.cable(), None);
        b.feed("msg 200 1 5 00 02 00 00 00"); // Android added
        assert!(b.cable().unwrap().contains("Android"));
        b.feed("msg 200 1 5 01 02 00 00 00");
        assert_eq!(b.cable(), None);
        let only_ios = Bus::new(vec![1]);
        only_ios.feed("msg 200 1 5 00 02 00 00 00");
        assert_eq!(only_ios.cable(), None, "WCP_VMF_CABLE_TYPES=1 ignores Android adds");
    }

    #[derive(Clone, Default)]
    struct Sink(Arc<Mutex<Vec<u8>>>);
    impl Write for Sink {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(b);
            Ok(b.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn own_messages_coming_back_are_not_connect_mgrs() {
        let b = Bus::new(vec![1, 2]);
        let sink = Sink::default();
        *b.out.lock().unwrap() = Some(Box::new(sink.clone()));
        b.alive.store(true, Ordering::SeqCst);
        b.send(&Msg::device_removed_ios(APPS_CARPLAY)).unwrap();
        assert_eq!(String::from_utf8(sink.0.lock().unwrap().clone()).unwrap(), "send 200 1 1 1 0 24 0\n");
        *b.cable.lock().unwrap() = Some("test".into());
        b.feed("msg 200 1 5 01 01 00 18 00"); // the echo of our own remove does not clear a real cable
        assert_eq!(b.cable().as_deref(), Some("test"));
        let s = b.seq();
        b.send(&Msg::serial("WCP-X").unwrap()).unwrap();
        b.feed("msg 201 4 6 57 43 50 2d 58 00");
        assert_eq!(b.find_since(s, |m| (m.grp, m.sub) == (201, 4)), None, "our own serial coming back is not connect_mgr's");
        b.feed("msg 201 4 1 00");
        assert_eq!(b.find_since(s, |m| (m.grp, m.sub) == (201, 4)).unwrap().serial_text(), "");
    }

    fn scratch(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("wcpd-vmf-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("sys/bus/usb/devices")).unwrap();
        fs::create_dir_all(d.join("sys/class/net/wlan0")).unwrap();
        fs::create_dir_all(d.join("proc/net")).unwrap();
        fs::write(d.join("proc/net/tcp"), HEAD).unwrap();
        d
    }
    const HEAD: &str = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n";
    const LISTEN_5000: &str = "   0: 00000000:1388 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 3\n";

    #[test]
    fn log_file_is_capped_and_rotated() {
        let d = scratch("log");
        let p = d.join("card/wcp-vmf.txt");
        let mut l = VmfLog::open(&p, 4096).unwrap();
        for i in 0..200 {
            l.write(&format!("[1.00] line {i:04} {}\n", "x".repeat(40)), i % 10 == 0);
        }
        let now = fs::metadata(&p).unwrap().len();
        let old = fs::metadata(d.join("card/wcp-vmf.txt.1")).unwrap().len();
        assert!(now <= 4096 && old <= 4096 && now > 0, "{now} {old}");
        assert!(fs::read_to_string(&p).unwrap().ends_with("line 0199 xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n"));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn port_listening_from_proc() {
        let d = scratch("listen");
        assert!(!listening(&d, 5000));
        fs::write(d.join("proc/net/tcp"), format!("{HEAD}   0: 0100007F:1388 0100007F:9C40 01 00000000:00000000 00:00000000 00000000 0 0 1\n")).unwrap();
        assert!(!listening(&d, 5000), "an established connection is not a listener");
        fs::write(d.join("proc/net/tcp6"), format!("{HEAD}   0: 00000000000000000000000000000000:1388 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 0 0 2\n")).unwrap();
        assert!(listening(&d, 5000));
        assert!(!listening(&d, 5001));
        let _ = fs::remove_dir_all(&d);
    }

    /// A stand-in HMI behind the helper's pipe: answers our sends the way the emulator's radio did (run R1).
    struct Hmi {
        bus: std::sync::Weak<Bus>,
        root: PathBuf,
        lines: Arc<Mutex<Vec<String>>>,
        known: bool,
        cable_after_auth: bool,
    }
    impl Write for Hmi {
        fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
            let line = String::from_utf8_lossy(b).trim().to_string();
            self.lines.lock().unwrap().push(line.clone());
            let bus = self.bus.upgrade().unwrap();
            match line.as_str() {
                "send 200 1 0 0 1 24 0" => {
                    // connect_mgr answers the HMI's 130:2 and 130:3: 20 zero bytes of name, then an empty serial
                    bus.feed(&format!("msg 201 3 20{}", " 00".repeat(20)));
                    bus.feed("msg 201 4 1 00");
                }
                "send 201 8 2 1" if self.cable_after_auth => bus.feed("msg 200 1 5 00 01 01 18 00"),
                "send 201 8 5 1" if self.known => {
                    bus.feed("msg 129 14 0");
                    bus.feed("msg 129 20 0");
                    fs::write(self.root.join("proc/net/tcp"), format!("{HEAD}{LISTEN_5000}")).unwrap();
                }
                _ => {}
            }
            Ok(b.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    fn control(name: &str, known: bool, cable_after_auth: bool) -> (VmfControl, Arc<Mutex<Vec<String>>>, PathBuf) {
        let root = scratch(name);
        let bus = Arc::new(Bus::new(vec![1, 2]));
        let lines = Arc::new(Mutex::new(Vec::new()));
        *bus.out.lock().unwrap() = Some(Box::new(Hmi { bus: Arc::downgrade(&bus), root: root.clone(), lines: lines.clone(), known, cable_after_auth }));
        bus.alive.store(true, Ordering::SeqCst);
        bus.ready.store(true, Ordering::SeqCst);
        let mut s = Settings::from_lookup(&|_| None);
        s.phone = Some([1, 2, 3, 4, 5, 6]);
        s.name = Some("Test\u{2019}s iPhone".into());
        s.phones_file = root.join("pss2/wcp/phones");
        s.flag = root.join("tmp/wcp/wireless-session");
        s.step_gap = Duration::from_millis(20);
        s.start_wait = Duration::from_millis(600);
        s.port_wait = Duration::from_millis(300);
        s.close_wait = Duration::from_millis(200);
        let guard = Guard { root: root.clone(), iface: "wlan0".into(), airplay_port: 5000 };
        (VmfControl::with_bus(bus, s, guard), lines, root)
    }

    #[test]
    fn known_phone_full_sequence_then_end() {
        let (mut c, lines, root) = control("known", true, false);
        c.begin().unwrap();
        // docs/design/dual-mode-plugin.md §4: exactly pid=, if=, up= (first field of /proc/uptime), renamed into place
        let flag = fs::read_to_string(root.join("tmp/wcp/wireless-session")).unwrap();
        let l: Vec<&str> = flag.lines().collect();
        assert_eq!(l.len(), 3, "{flag}");
        assert_eq!(l[0], format!("pid={}", std::process::id()));
        assert_eq!(l[1], "if=wlan0");
        let up = l[2].strip_prefix("up=").unwrap();
        assert!(up.split('.').all(|x| !x.is_empty() && x.bytes().all(|b| b.is_ascii_digit())), "{up}");
        assert!(!root.join("tmp/wcp/wireless-session.tmp").exists(), "written under a temporary name, then renamed");
        c.end();
        assert!(!root.join("tmp/wcp/wireless-session").exists());
        assert_eq!(
            *lines.lock().unwrap(),
            [
                "send 200 1 0 0 1 24 0",
                "send 201 3 84 101 115 116 39 115 32 105 80 104 111 110 101 0 0 0 0 0 0 0",
                "send 201 4 87 67 80 45 48 54 48 53 48 52 48 51 48 50 48 49 0",
                "send 201 8 2 1",
                "send 201 8 5 1",
                "send 201 8 3 0",
                "send 200 1 1 1 0 24 0"
            ]
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn nothing_starts_is_undone_once_and_not_retried() {
        let (mut c, lines, root) = control("new", false, false);
        let e = c.begin().unwrap_err();
        assert!(e.contains("did not start"), "{e}");
        assert_eq!(lines.lock().unwrap()[5..], ["send 201 8 3 0", "send 200 1 1 1 0 24 0"]);
        let e = c.begin().unwrap_err();
        assert!(e.contains("not trying again"), "{e}");
        assert_eq!(lines.lock().unwrap().len(), 7, "no second try");
        c.end();
        assert_eq!(lines.lock().unwrap().len(), 7, "nothing left to undo");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn cable_during_start_stops_all_sends() {
        let (mut c, lines, root) = control("cable", true, false);
        // connect_mgr reports an iPhone right after our step 2
        let (mut c2, lines2, root2) = control("cable2", true, true);
        let e = c2.begin().unwrap_err();
        assert!(e.contains("iOS"), "{e}");
        assert_eq!(lines2.lock().unwrap().last().unwrap(), "send 201 8 2 1", "nothing after the cable add");
        c2.end();
        assert_eq!(lines2.lock().unwrap().len(), 4);
        // an Apple device in sysfs before the start: nothing at all
        fs::create_dir_all(root.join("sys/bus/usb/devices/1-1")).unwrap();
        fs::write(root.join("sys/bus/usb/devices/1-1/idVendor"), "05ac\n").unwrap();
        assert!(c.begin().is_err());
        assert!(lines.lock().unwrap().is_empty());
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&root2);
    }

    #[test]
    fn flag_removed_on_every_exit_and_stale_one_cleared() {
        let f = |r: &PathBuf| r.join("tmp/wcp/wireless-session");
        // start failed
        let (mut c, _, root) = control("flagfail", false, false);
        assert!(c.begin().is_err());
        assert!(!f(&root).exists());
        // cable during the start
        let (mut c, _, root2) = control("flagcable", true, true);
        assert!(c.begin().is_err());
        assert!(!f(&root2).exists());
        // left over from an earlier wcpd
        fs::create_dir_all(f(&root).parent().unwrap()).unwrap();
        fs::write(f(&root), "pid=1\nif=wlan0\nup=1.00\n").unwrap();
        clear_stale_flag(&f(&root));
        assert!(!f(&root).exists());
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&root2);
    }

    #[test]
    fn foreign_session_at_end_sends_nothing() {
        let (mut c, lines, root) = control("foreign", true, false);
        c.begin().unwrap();
        c.yield_to_wired();
        c.end();
        assert_eq!(lines.lock().unwrap().len(), 5, "no step 3, no remove while a wired iPhone may own carplayd");
        c.begin().unwrap();
        c.end();
        assert_eq!(lines.lock().unwrap().len(), 5 + 7, "the yield was for that one end only");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn end_waits_for_carplay_app_to_close() {
        let (mut c, lines, root) = control("close", true, false);
        c.s.close_wait = Duration::from_secs(5);
        c.begin().unwrap();
        let bus = c.bus.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            bus.feed("msg 195 2 1 00");
        });
        let t = Instant::now();
        c.end();
        let e = t.elapsed();
        assert!(e >= Duration::from_millis(250) && e < Duration::from_secs(2), "{e:?}");
        assert_eq!(lines.lock().unwrap()[5..], ["send 201 8 3 0", "send 200 1 1 1 0 24 0"]);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn dongle_gone_at_session_end_still_undoes() {
        let (mut c, lines, root) = control("enddongle", true, false);
        c.begin().unwrap();
        fs::remove_dir_all(root.join("sys/class/net/wlan0")).unwrap();
        c.end();
        assert_eq!(lines.lock().unwrap()[5..], ["send 201 8 3 0", "send 200 1 1 1 0 24 0"]);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn cable_at_session_end_sends_nothing() {
        let (mut c, lines, root) = control("endcable", true, false);
        c.begin().unwrap();
        c.bus.feed("msg 200 1 5 00 01 01 18 00");
        c.end();
        assert_eq!(lines.lock().unwrap().len(), 5, "no step 3, no typed remove with a cable device present");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn no_bluetooth_address_no_start() {
        let (mut c, lines, root) = control("nophone", true, false);
        c.s.phone = None;
        if BT_PHONE.lock().unwrap().is_none() {
            assert!(c.begin().unwrap_err().contains("no Bluetooth address"));
            assert!(lines.lock().unwrap().is_empty());
        }
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn name_to_utf8() {
        let text = |n: &str| name_payload(n).map(|d| Msg::new(201, 3, &d).name_text());
        assert_eq!(text("Anna\u{2019}s iPhone").as_deref(), Some("Anna's iPhone"));
        assert_eq!(text("\u{2018}Q\u{2019}").as_deref(), Some("'Q'"));
        assert_eq!(text("J\u{fc}rgen\u{e9}\u{df}").as_deref(), Some("J\u{fc}rgen\u{e9}\u{df}"));
        assert_eq!(name_payload("J\u{fc}").unwrap()[..4], [b'J', 0xc3, 0xbc, 0], "UTF-8, as the HMI draws it");
        assert_eq!(text("Ma\u{142}gorzata \u{10c}ech \u{416} \u{4e2d}").as_deref(), Some("Ma\u{142}gorzata \u{10c}ech \u{416} \u{4e2d}"), "drawn in the emulator: kept");
        assert_eq!(text("Anna\u{1f600}").as_deref(), Some("Anna?"), "emoji (outside the BMP): ?");
        assert_eq!(text("a\tb\nc\u{0}d\u{85}e\u{7f}").as_deref(), Some("abcde"), "control characters (C0, C1, DEL) dropped");
        assert_eq!(text("  Sam \u{a0}").as_deref(), Some("Sam"), "spaces at either end trimmed");
        assert_eq!(text(""), None);
        assert_eq!(text(" \t "), None);
        assert_eq!(text("\u{1f600}\u{1f600} \u{1f600}"), None, "nothing but ? and spaces: no name at all");
    }

    #[test]
    fn name_payload_size() {
        let d = name_payload("Anna\u{2019}s iPhone").unwrap();
        assert_eq!(d.len(), NAME_PAYLOAD_MIN, "padded to connect_mgr's 20 bytes");
        assert_eq!(&d[..14], b"Anna's iPhone\0");
        assert!(d[13..].iter().all(|b| *b == 0));
        let long = name_payload(&"x".repeat(100)).unwrap();
        assert_eq!(long.len(), NAME_PAYLOAD_MAX);
        assert_eq!((long[NAME_PAYLOAD_MAX - 2], long[NAME_PAYLOAD_MAX - 1]), (b'x', 0), "cut, then the zero byte");
        let exact = name_payload(&"y".repeat(NAME_PAYLOAD_MAX - 1)).unwrap();
        assert_eq!(exact.len(), NAME_PAYLOAD_MAX);
        let cut_at_space = name_payload(&format!("{} {}", "a".repeat(NAME_PAYLOAD_MAX - 2), "b")).unwrap();
        assert_eq!(cut_at_space.iter().position(|b| *b == 0), Some(NAME_PAYLOAD_MAX - 2), "no space left before the cut");
        // 30 bytes of text, then a two-byte letter that would not fit with the zero byte: cut before it, never inside
        let wide = name_payload(&format!("{}\u{fc}", "a".repeat(NAME_PAYLOAD_MAX - 2))).unwrap();
        assert_eq!(wide.iter().position(|b| *b == 0), Some(NAME_PAYLOAD_MAX - 2));
        assert!(std::str::from_utf8(&wide[..NAME_PAYLOAD_MAX - 2]).is_ok());
        let fits = name_payload(&format!("{}\u{fc}", "a".repeat(NAME_PAYLOAD_MAX - 3))).unwrap();
        assert_eq!(&fits[NAME_PAYLOAD_MAX - 3..], &[0xc3, 0xbc, 0]);
        let m = Msg::device_name("Sam").unwrap();
        assert_eq!((m.grp, m.sub), (201, 3));
        assert_eq!(m.to_line(), "send 201 3 83 97 109 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n");
        assert_eq!(m.describe(), "201:3 \"Sam\" (20 bytes) device name");
        assert_eq!(Msg::parse("msg 201 3 20 69 50 68 6f 6e 65 00 00 00 00 00 00 00 00 00 00 00 00 00 00").unwrap().name_text(), "iPhone");
    }

    #[test]
    fn name_from_bluetooth_or_phones_list_or_none() {
        let (mut c, lines, root) = control("namesrc", true, false);
        c.s.name = None;
        c.s.phone = Some([9, 8, 7, 6, 5, 4]);
        // nothing known: no 201:3 at all
        c.begin().unwrap();
        c.end();
        assert!(!lines.lock().unwrap().iter().any(|l| l.starts_with("send 201 3")), "{:?}", lines.lock().unwrap());
        assert_eq!(lines.lock().unwrap().len(), 6);
        // the phones list file
        fs::create_dir_all(root.join("pss2/wcp")).unwrap();
        fs::write(root.join("pss2/wcp/phones"), "04:05:06:07:08:09\t3\t-\tListed\u{2019}s iPhone\n").unwrap();
        lines.lock().unwrap().clear();
        c.begin().unwrap();
        c.end();
        assert_eq!(lines.lock().unwrap()[1], "send 201 3 76 105 115 116 101 100 39 115 32 105 80 104 111 110 101 0 0 0 0 0");
        // the Bluetooth flow wins over the file
        note_bt_name([9, 8, 7, 6, 5, 4], "Blue");
        lines.lock().unwrap().clear();
        c.begin().unwrap();
        c.end();
        assert_eq!(lines.lock().unwrap()[1], "send 201 3 66 108 117 101 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0");
        assert!(lines.lock().unwrap()[2].starts_with("send 201 4 "), "name, then serial");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn foreign_name_mid_session_is_replaced_once() {
        let (mut c, lines, root) = control("resend", true, false);
        c.begin().unwrap();
        let ours = lines.lock().unwrap()[1].clone();
        c.tick();
        assert_eq!(lines.lock().unwrap().len(), 5, "nothing foreign: nothing sent");
        c.bus.feed(&format!("msg 201 3 20 69 50 68 6f 6e 65{}", " 00".repeat(14))); // a foreign "iPhone", no cable
        c.tick();
        assert_eq!(lines.lock().unwrap().len(), 6);
        assert_eq!(lines.lock().unwrap()[5], ours, "our name again");
        c.tick();
        assert_eq!(lines.lock().unwrap().len(), 6, "once per foreign name");
        c.bus.feed(&format!("msg 201 3 20{}", " 00".repeat(20)));
        c.tick();
        assert_eq!(lines.lock().unwrap().len(), 6, "not again within 2 s");
        c.name_sent = Some(Instant::now() - Duration::from_secs(3));
        c.tick();
        assert_eq!(lines.lock().unwrap().len(), 7, "after 2 s: the later foreign name is answered");
        c.end();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn no_name_after_cable_or_yield() {
        // cable add, then connect_mgr's name of the cable iPhone: nothing
        let (mut c, lines, root) = control("namecable", true, false);
        c.begin().unwrap();
        c.bus.feed("msg 200 1 5 00 01 01 18 00");
        c.bus.feed(&format!("msg 201 3 20 69 50 68 6f 6e 65{}", " 00".repeat(14)));
        c.tick();
        c.end();
        assert_eq!(lines.lock().unwrap().len(), 5, "start only: no name, no end messages {:?}", lines.lock().unwrap());
        // yielded to a wired session: nothing
        let (mut c, lines, root2) = control("nameyield", true, false);
        c.begin().unwrap();
        c.yield_to_wired();
        c.bus.feed(&format!("msg 201 3 20 69 50 68 6f 6e 65{}", " 00".repeat(14)));
        c.tick();
        c.end();
        assert_eq!(lines.lock().unwrap().len(), 5);
        // after the end: nothing
        let n = lines.lock().unwrap().len();
        c.bus.feed(&format!("msg 201 3 20 69 50 68 6f 6e 65{}", " 00".repeat(14)));
        c.tick();
        assert_eq!(lines.lock().unwrap().len(), n);
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&root2);
    }
}
