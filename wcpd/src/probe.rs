//! Phase 1 "listen" test: a stand-in for the CarPlay receiver on the Wi-Fi side.
//!
//! - The car's long-term Ed25519 pairing key, created once and kept on /pss2.
//! - A TCP server on the AirPlay port that logs every request the iPhone sends, answers `GET /info`,
//!   does HomeKit pairing (/pair-setup, /pair-verify, hap.rs) and replies 404 to the rest, so the log
//!   shows whether the phone asks for pairing or the older wired-style security (/auth-setup).
//! - An mDNS responder over IPv6 (the radio's kernel has no IPv4 multicast) announcing
//!   `_airplay._tcp`, logging every name the phone asks for or announces.
//! - What it advertises (features, flags, model, srcvers) is an `airplay::Profile`, chosen on the SD card
//!   (`wcp-airplay.txt`, see airplay.rs); the default is the `carplay` preset.
//! - A packet summary of what the phone sends on the Wi-Fi interface.
//!
//! Everything is written to one log; nothing here changes the radio.
use crate::airplay::Profile;
use crate::proto::AirPlayInfo;
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::net::{Ipv6Addr, SocketAddrV6, TcpListener, TcpStream, UdpSocket};
use std::os::fd::FromRawFd;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const PORT: u16 = 7000;
/// Kept on the radio's persistent partition; WCP_STATE_DIR moves it (tests).
fn state(name: &str) -> String {
    format!("{}/{name}", std::env::var("WCP_STATE_DIR").unwrap_or_else(|_| "/pss2/wcp".into()))
}
static ID: Mutex<String> = Mutex::new(String::new());
static PIN: Mutex<String> = Mutex::new(String::new());
/// The `GET /info` reply and the `Server:` header, fixed at start.
static INFO: Mutex<Vec<u8>> = Mutex::new(Vec::new());
static SERVER: Mutex<String> = Mutex::new(String::new());
static LOG: Mutex<Option<File>> = Mutex::new(None);

pub fn log(m: &str) {
    let up = fs::read_to_string("/proc/uptime").unwrap_or_default();
    let up = up.split_whitespace().next().unwrap_or("?").to_string();
    if let Ok(mut g) = LOG.lock() {
        if let Some(f) = g.as_mut() {
            let _ = writeln!(f, "[{up}] {m}");
        }
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// The car's pairing key: 32 random bytes made once, then reused so a paired phone recognises the car.
pub fn car_public_key() -> io::Result<[u8; 32]> {
    Ok(ed25519_dalek::SigningKey::from_bytes(&car_seed()?).verifying_key().to_bytes())
}

fn car_seed() -> io::Result<[u8; 32]> {
    let seed: [u8; 32] = match fs::read(state("car-key")) {
        Ok(s) if s.len() == 32 => s.try_into().unwrap(),
        _ => {
            let mut s = [0u8; 32];
            File::open("/dev/urandom")?.read_exact(&mut s)?;
            crate::bt::private_write(&state("car-key"), &s)?;
            s
        }
    };
    Ok(seed)
}

/// A UUID made once and kept with the car key (`pi`, `gid`), so the phone sees the same receiver.
fn kept_uuid(name: &str) -> String {
    if let Ok(s) = fs::read_to_string(state(name)) {
        let s = s.trim();
        if s.len() == 36 && s.bytes().all(|c| c.is_ascii_hexdigit() || c == b'-') {
            return s.to_string();
        }
    }
    let mut b = [0u8; 16];
    random(&mut b);
    let u = crate::airplay::uuid(b);
    if let Err(e) = crate::bt::private_write(&state(name), format!("{u}\n").as_bytes()) {
        log(&format!("cannot keep {name}: {e}"));
    }
    u
}

fn random(b: &mut [u8]) {
    if let Ok(mut f) = File::open("/dev/urandom") {
        let _ = f.read_exact(b);
    }
}

/// Phones that finished pair-setup: one line per phone, "<identifier> <public key hex>".
fn known_phone(id: &[u8]) -> Option<[u8; 32]> {
    let id = String::from_utf8_lossy(id);
    fs::read_to_string(state("paired-iphones")).ok()?.lines().find_map(|l| {
        let (i, k) = l.rsplit_once(' ')?;
        if i != id {
            return None;
        }
        let v: Vec<u8> = (0..k.len()).step_by(2).filter_map(|j| u8::from_str_radix(k.get(j..j + 2)?, 16).ok()).collect();
        v.try_into().ok()
    })
}

fn remember_phone(id: &[u8], pk: &[u8; 32]) {
    let id = String::from_utf8_lossy(id).replace(['\n', ' '], "_");
    let mut lines: Vec<String> = fs::read_to_string(state("paired-iphones")).unwrap_or_default().lines().filter(|l| !l.starts_with(&format!("{id} "))).map(String::from).collect();
    lines.push(format!("{id} {}", hex(pk)));
    let _ = crate::bt::private_write(&state("paired-iphones"), (lines.join("\n") + "\n").as_bytes());
}

/// The Apple chip signs a challenge: older 2.0 chips (certificate around 900 bytes) sign a 20-byte SHA-1 digest.
fn mfi_sign(challenge: &[u8]) -> Result<(Vec<u8>, Vec<u8>), String> {
    let cert = crate::mfi::certificate().map_err(|e| e.to_string())?;
    let input: Vec<u8> = if cert.len() > 800 {
        use sha1::Digest;
        sha1::Sha1::digest(challenge).to_vec()
    } else {
        challenge.to_vec()
    };
    let sig = crate::mfi::sign(&input).map_err(|e| e.to_string())?;
    Ok((sig, cert))
}

fn mac_of(iface: &str) -> String {
    fs::read_to_string(format!("/sys/class/net/{iface}/address")).unwrap_or_default().trim().to_uppercase()
}

fn ifindex(iface: &str) -> u32 {
    let c = CString::new(iface).unwrap();
    unsafe { libc::if_nametoindex(c.as_ptr()) }
}

pub struct Probe {
    pub info: AirPlayInfo,
    iface: String,
    name: String,
    ipv4: String,
}

/// Start the listeners. `with_key` false leaves the key out, to see whether the phone still connects.
/// `notes` are what the profile parser had to say about the card file; they go into the log.
pub fn start(iface: &str, name: &str, ipv4: &str, profile: &Profile, profile_from: &str, notes: &[String], with_key: bool, log_path: &str) -> Probe {
    let (p, _) = advertise(iface, name, ipv4, profile, profile_from, notes, with_key, log_path);
    std::thread::spawn(|| if let Err(e) = serve() { log(&format!("AirPlay port unavailable: {e}")) });
    p
}

/// What `advertise` announced, for a receiver that answers port 7000 itself (the translator).
pub struct Advert {
    pub key: Option<[u8; 32]>,
    pub pi: String,
    pub txt: Vec<String>,
}

/// Everything `start` does except serving port 7000: the log, the car key, the identity, `/info`, mDNS
/// and the packet log. The translator (src/translate) uses it with its own port-7000 server.
#[allow(clippy::too_many_arguments)]
pub fn advertise(iface: &str, name: &str, ipv4: &str, profile: &Profile, profile_from: &str, notes: &[String], with_key: bool, log_path: &str) -> (Probe, Advert) {
    if let Ok(f) = OpenOptions::new().create(true).append(true).open(log_path) {
        *LOG.lock().unwrap() = Some(f);
    }
    log(&format!("AirPlay profile {} (from {profile_from})", profile.describe()));
    for n in notes {
        log(&format!("AirPlay profile: {n}"));
    }
    let key = if with_key {
        match car_public_key() {
            Ok(k) => Some(k),
            Err(e) => {
                log(&format!("cannot make the car key: {e}"));
                None
            }
        }
    } else {
        None
    };
    let public_key = key.map(|k| hex(&k)).unwrap_or_default();
    let info = AirPlayInfo { port: PORT as u32, device_id: mac_of(iface), public_key, source_version: profile.srcvers.clone() };
    *ID.lock().unwrap() = info.device_id.clone();
    *PIN.lock().unwrap() = std::env::var("WCP_PIN").unwrap_or_else(|_| "3939".into());
    let pi = if key.is_some() && profile.with_pi { kept_uuid("pi") } else { String::new() };
    let gid = if profile.airplay2_keys { kept_uuid("gid") } else { String::new() };
    let txt = profile.txt(&info.device_id, &info.public_key, &pi, &gid);
    *INFO.lock().unwrap() = profile.info_plist(name, &info.device_id, key.as_ref(), &pi, &txt);
    *SERVER.lock().unwrap() = format!("AirTunes/{}", profile.srcvers);
    log(&format!("probe: deviceid={} pk={} srcvers={}", info.device_id, if info.public_key.is_empty() { "none" } else { &info.public_key }, info.source_version));
    log(&format!("TXT: {}", txt.join(" ")));
    let p = Probe { info, iface: iface.into(), name: name.into(), ipv4: ipv4.into() };
    {
        let (iface, name, ipv4, txt) = (p.iface.clone(), p.name.clone(), p.ipv4.clone(), txt.clone());
        std::thread::spawn(move || if let Err(e) = sniff(&iface, &name, &ipv4, &txt) { log(&format!("packet log unavailable: {e}")) });
    }
    {
        let (iface, name, ipv4) = (p.iface.clone(), p.name.clone(), p.ipv4.clone());
        let txt = txt.clone();
        std::thread::spawn(move || if let Err(e) = mdns(&iface, &name, &ipv4, &txt) { log(&format!("mDNS unavailable: {e}")) });
    }
    (p, Advert { key, pi, txt })
}

/// One connection's pairing state, exactly as the listen test makes it (car key, PIN, phone store, chip).
pub fn pairing() -> Option<crate::hap::Pairing> {
    let id = ID.lock().unwrap().clone();
    let pin = PIN.lock().unwrap().clone();
    car_seed().ok().map(|seed| crate::hap::Pairing::new(&id, seed, &pin, known_phone, remember_phone, Some(mfi_sign), random))
}

// ---------- AirPlay port ----------

fn serve() -> io::Result<()> {
    let l = TcpListener::bind(("::", PORT)).or_else(|_| TcpListener::bind(("0.0.0.0", PORT)))?;
    log(&format!("listening on port {PORT}"));
    for c in l.incoming() {
        match c {
            Ok(s) => {
                std::thread::spawn(move || connection(s));
            }
            Err(e) => log(&format!("accept failed: {e}")),
        }
    }
    Ok(())
}

/// A request line: an upper-case method, a path, and RTSP or HTTP.
fn is_request(b: &[u8]) -> bool {
    let line = b.split(|&c| c == b'\r').next().unwrap_or(&[]);
    let s = String::from_utf8_lossy(line);
    let mut w = s.split(' ');
    let m = w.next().unwrap_or("");
    !m.is_empty() && m.bytes().all(|c| c.is_ascii_uppercase() || c == b'_' || c == b'-')
        && w.next().is_some_and(|p| p.starts_with('/') || p.starts_with('*') || p.contains("://"))
        && w.next().is_some_and(|v| v.starts_with("RTSP/") || v.starts_with("HTTP/"))
}

/// The request's path without any `?query`.
fn request_path(head: &str) -> &str {
    let p = head.split(' ').nth(1).unwrap_or("");
    p.split('?').next().unwrap_or(p)
}

fn find(h: &[u8], n: &[u8]) -> Option<usize> {
    h.windows(n.len()).position(|w| w == n)
}

pub fn content_length(head: &str) -> usize {
    head.lines()
        .filter_map(|l| l.split_once(':'))
        .find(|(k, _)| k.trim().eq_ignore_ascii_case("content-length"))
        .and_then(|(_, v)| v.trim().parse().ok())
        .unwrap_or(0)
}

fn header(head: &str, name: &str) -> Option<String> {
    head.lines().filter_map(|l| l.split_once(':')).find(|(k, _)| k.trim().eq_ignore_ascii_case(name)).map(|(_, v)| v.trim().to_string())
}

fn connection(mut s: TcpStream) {
    let peer = s.peer_addr().map(|a| a.to_string()).unwrap_or_default();
    log(&format!("connection from {peer}"));
    let _ = s.set_read_timeout(Some(Duration::from_secs(120)));
    let start = Instant::now();
    let mut raw: Vec<u8> = Vec::new(); // as received
    let mut buf: Vec<u8> = Vec::new(); // plain text
    let mut tmp = [0u8; 8192];
    let mut requests = 0;
    let id = ID.lock().unwrap().clone();
    let pin = PIN.lock().unwrap().clone();
    let mut pairing = car_seed().ok().map(|seed| crate::hap::Pairing::new(&id, seed, &pin, known_phone, remember_phone, Some(mfi_sign), random));
    let mut channel: Option<crate::hap::Channel> = None;
    loop {
        match s.read(&mut tmp) {
            Ok(0) => break,
            Ok(n) => raw.extend_from_slice(&tmp[..n]),
            Err(e) => {
                log(&format!("{peer}: read ended: {e}"));
                break;
            }
        }
        match channel.as_mut() {
            Some(c) => match c.decrypt(&mut raw) {
                Ok(p) => buf.extend_from_slice(&p),
                Err(()) => {
                    log(&format!("{peer}: encrypted data does not decrypt: {}", hex(&raw[..raw.len().min(64)])));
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
                log(&format!("{peer}: {} bytes that are not a plain request (encrypted?): {}", buf.len(), hex(&buf[..buf.len().min(96)])));
                buf.clear();
                break;
            }
            let Some(end) = find(&buf, b"\r\n\r\n") else { break };
            let head = String::from_utf8_lossy(&buf[..end]).to_string();
            let total = end + 4 + content_length(&head);
            if buf.len() < total {
                break;
            }
            let body = buf[end + 4..total].to_vec();
            buf.drain(..total);
            requests += 1;
            let enc = if channel.is_some() { " (decrypted)" } else { "" };
            log(&format!("{peer}: request {requests}{enc} after {} ms:\n{}\n  body {} bytes: {}", start.elapsed().as_millis(), head, body.len(), hex(&body[..body.len().min(512)])));
            // `GET /info?txtAirPlay&txtRAOP` is answered like `GET /info` (as test/airplay-pair-test does).
            let path = request_path(&head);
            let proto = if head.contains("HTTP/1.1") { "HTTP/1.1" } else { "RTSP/1.0" };
            let mut switch: Option<crate::hap::Channel> = None;
            let (status, out_body): (&str, Vec<u8>) = match (path, pairing.as_mut()) {
                ("/pair-setup", Some(p)) | ("/pair-verify", Some(p)) => {
                    let d = if path == "/pair-setup" { p.setup(&body) } else { p.verify(&body) };
                    for l in p.log.drain(..) {
                        log(&format!("{peer}: {l}"));
                    }
                    match d {
                        crate::hap::Done::Reply(b) => ("200 OK", b),
                        crate::hap::Done::Encrypt(b, shared) => {
                            switch = Some(crate::hap::Channel::accessory(&shared));
                            ("200 OK", b)
                        }
                        crate::hap::Done::EncryptTransient(b, key) => {
                            switch = Some(crate::hap::Channel::accessory(&key));
                            ("200 OK", b)
                        }
                    }
                }
                ("/info", _) if head.starts_with("GET ") || head.starts_with("POST ") => {
                    log(&format!("{peer}: /info answered{enc}"));
                    ("200 OK", INFO.lock().unwrap().clone())
                }
                _ => ("404 Not Found", Vec::new()),
            };
            let server = SERVER.lock().unwrap().clone();
            let mut reply = format!("{proto} {status}\r\nContent-Length: {}\r\nServer: {server}\r\n", out_body.len());
            if !out_body.is_empty() {
                let ty = if path == "/info" { "application/x-apple-binary-plist" } else { "application/octet-stream" };
                reply.push_str(&format!("Content-Type: {ty}\r\n"));
            }
            if let Some(c) = header(&head, "CSeq") {
                reply.push_str(&format!("CSeq: {c}\r\n"));
            }
            reply.push_str("\r\n");
            let mut out = reply.into_bytes();
            out.extend_from_slice(&out_body);
            let out = match channel.as_mut() {
                Some(c) => c.encrypt(&out),
                None => out,
            };
            let _ = s.write_all(&out);
            if let Some(c) = switch {
                log(&format!("{peer}: switching to the encrypted channel"));
                channel = Some(c);
                // Anything already received after the pairing reply is encrypted.
                raw.append(&mut buf);
                if let Some(c) = channel.as_mut() {
                    match c.decrypt(&mut raw) {
                        Ok(p) => buf.extend_from_slice(&p),
                        Err(()) => log(&format!("{peer}: encrypted data does not decrypt")),
                    }
                }
            }
        }
    }
    log(&format!("{peer}: closed after {requests} request(s), {} ms", start.elapsed().as_millis()));
}

// ---------- mDNS over IPv6 ----------

const MDNS: Ipv6Addr = Ipv6Addr::new(0xff02, 0, 0, 0, 0, 0, 0, 0xfb);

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

/// Question names, and the names of any answers the sender included.
pub fn names(p: &[u8]) -> Option<(Vec<String>, Vec<String>)> {
    if p.len() < 12 {
        return None;
    }
    let qd = u16::from_be_bytes([p[4], p[5]]) as usize;
    let an = u16::from_be_bytes([p[6], p[7]]) as usize + u16::from_be_bytes([p[8], p[9]]) as usize + u16::from_be_bytes([p[10], p[11]]) as usize;
    let mut i = 12;
    let mut q = Vec::new();
    for _ in 0..qd {
        let (n, j) = read_name(p, i)?;
        q.push(n);
        i = j + 4;
    }
    let mut a = Vec::new();
    for _ in 0..an.min(32) {
        let (n, j) = read_name(p, i)?;
        let t = u16::from_be_bytes([*p.get(j)?, *p.get(j + 1)?]);
        let len = u16::from_be_bytes([*p.get(j + 8)?, *p.get(j + 9)?]) as usize;
        a.push(format!("{n} type {t}"));
        i = j + 10 + len;
    }
    Some((q, a))
}

fn put_name(o: &mut Vec<u8>, name: &str) {
    for l in name.split('.').filter(|l| !l.is_empty()) {
        o.push(l.len() as u8);
        o.extend_from_slice(l.as_bytes());
    }
    o.push(0);
}

fn record(o: &mut Vec<u8>, name: &str, ty: u16, flush: bool, data: &[u8]) {
    put_name(o, name);
    o.extend_from_slice(&ty.to_be_bytes());
    o.extend_from_slice(&(if flush { 0x8001u16 } else { 1 }).to_be_bytes());
    o.extend_from_slice(&120u32.to_be_bytes());
    o.extend_from_slice(&(data.len() as u16).to_be_bytes());
    o.extend_from_slice(data);
}

/// Announcement of `_airplay._tcp` with its TXT, host name and addresses.
pub fn announcement(name: &str, port: u16, txt: &[String], v6: &[Ipv6Addr], v4: Option<[u8; 4]>) -> Vec<u8> {
    let service = "_airplay._tcp.local";
    let instance = format!("{name}.{service}");
    let host = "rcd330air.local";
    let mut o = vec![0, 0, 0x84, 0, 0, 0];
    let count = 3 + v6.len() + v4.is_some() as usize;
    o.extend_from_slice(&(count as u16).to_be_bytes());
    o.extend_from_slice(&[0, 0, 0, 0]);
    let mut d = Vec::new();
    put_name(&mut d, &instance);
    record(&mut o, service, 12, false, &d);
    let mut d = vec![0, 0, 0, 0];
    d.extend_from_slice(&port.to_be_bytes());
    put_name(&mut d, host);
    record(&mut o, &instance, 33, true, &d);
    let mut d = Vec::new();
    for t in txt {
        d.push(t.len().min(255) as u8);
        d.extend_from_slice(&t.as_bytes()[..t.len().min(255)]);
    }
    record(&mut o, &instance, 16, true, &d);
    for a in v6 {
        record(&mut o, host, 28, true, &a.octets());
    }
    if let Some(a) = v4 {
        record(&mut o, host, 1, true, &a);
    }
    o
}

fn link_local(iface: &str) -> Vec<Ipv6Addr> {
    fs::read_to_string("/proc/net/if_inet6").unwrap_or_default().lines().filter_map(|l| {
        let f: Vec<&str> = l.split_whitespace().collect();
        if f.len() < 6 || f[5] != iface || f[0].len() != 32 {
            return None;
        }
        u128::from_str_radix(f[0], 16).ok().map(Ipv6Addr::from)
    }).collect()
}

fn mdns(iface: &str, name: &str, ipv4: &str, txt: &[String]) -> io::Result<()> {
    let idx = ifindex(iface);
    let fd = unsafe { libc::socket(libc::AF_INET6, libc::SOCK_DGRAM, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let sock = unsafe { UdpSocket::from_raw_fd(fd) };
    let one: libc::c_int = 1;
    unsafe { libc::setsockopt(fd, libc::SOL_SOCKET, libc::SO_REUSEADDR, &one as *const _ as *const libc::c_void, 4) };
    let mut a: libc::sockaddr_in6 = unsafe { std::mem::zeroed() };
    a.sin6_family = libc::AF_INET6 as u16;
    a.sin6_port = 5353u16.to_be();
    if unsafe { libc::bind(fd, &a as *const _ as *const libc::sockaddr, std::mem::size_of::<libc::sockaddr_in6>() as u32) } < 0 {
        return Err(io::Error::last_os_error());
    }
    sock.join_multicast_v6(&MDNS, idx)?;
    unsafe { libc::setsockopt(fd, libc::IPPROTO_IPV6, libc::IPV6_MULTICAST_IF, &idx as *const _ as *const libc::c_void, 4) };
    let v4: Option<[u8; 4]> = ipv4.parse::<std::net::Ipv4Addr>().ok().map(|a| a.octets());
    let dest = SocketAddrV6::new(MDNS, 5353, 0, idx);
    log(&format!("mDNS over IPv6 on {iface} (index {idx})"));
    let send = |why: &str| {
        let v6 = link_local(iface);
        let p = announcement(name, PORT, txt, &v6, v4);
        match sock.send_to(&p, dest) {
            Ok(_) => log(&format!("mDNS: announced ({why}), {} IPv6 address(es)", v6.len())),
            Err(e) => log(&format!("mDNS: announce failed: {e}")),
        }
    };
    send("start");
    let _ = sock.set_read_timeout(Some(Duration::from_secs(20)));
    let mut b = [0u8; 9000];
    let mut last = Instant::now();
    let mut logged = 0;
    loop {
        if last.elapsed() > Duration::from_secs(20) {
            send("periodic");
            last = Instant::now();
        }
        let (n, from) = match sock.recv_from(&mut b) {
            Ok(x) => x,
            Err(_) => continue,
        };
        let Some((q, ans)) = names(&b[..n]) else { continue };
        if logged < 300 {
            logged += 1;
            log(&format!("mDNS from {from}: asks {q:?} tells {ans:?}"));
        }
        if q.iter().any(|x| x.contains("_airplay._tcp") || x.contains("rcd330air") || x.contains("_services._dns-sd")) {
            send("answer");
            last = Instant::now();
        }
    }
}

// ---------- packet summary ----------

/// IPv4 socket on port 5353 for answering. The radio's kernel has no IPv4 multicast receive, so the
/// packet log spots the queries and the answers go straight back to the asking phone.
fn mdns4_socket() -> io::Result<UdpSocket> {
    let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let sock = unsafe { UdpSocket::from_raw_fd(fd) };
    let one: libc::c_int = 1;
    unsafe { libc::setsockopt(fd, libc::SOL_SOCKET, libc::SO_REUSEADDR, &one as *const _ as *const libc::c_void, 4) };
    let mut a: libc::sockaddr_in = unsafe { std::mem::zeroed() };
    a.sin_family = libc::AF_INET as u16;
    a.sin_port = 5353u16.to_be();
    if unsafe { libc::bind(fd, &a as *const _ as *const libc::sockaddr, std::mem::size_of::<libc::sockaddr_in>() as u32) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(sock)
}

/// For an incoming IPv4 UDP packet to port 5353: the sender and the DNS payload.
pub fn mdns4_query(p: &[u8]) -> Option<(std::net::SocketAddrV4, &[u8])> {
    if p.len() < 14 + 28 || u16::from_be_bytes([p[12], p[13]]) != 0x0800 {
        return None;
    }
    let l = &p[14..];
    let hl = ((l[0] & 15) as usize) * 4;
    if l[9] != 17 || l.len() < hl + 8 {
        return None;
    }
    let u = &l[hl..];
    if u16::from_be_bytes([u[2], u[3]]) != 5353 {
        return None;
    }
    let src = std::net::Ipv4Addr::new(l[12], l[13], l[14], l[15]);
    Some((std::net::SocketAddrV4::new(src, u16::from_be_bytes([u[0], u[1]])), &u[8..]))
}

fn sniff(iface: &str, name: &str, ipv4: &str, txt: &[String]) -> io::Result<()> {
    let m4 = match mdns4_socket() {
        Ok(s) => Some(s),
        Err(e) => {
            log(&format!("IPv4 mDNS answers unavailable: {e}"));
            None
        }
    };
    let v4: Option<[u8; 4]> = ipv4.parse::<std::net::Ipv4Addr>().ok().map(|a| a.octets());
    let mut answered = 0;
    const ETH_P_ALL: u16 = 0x0003;
    let fd = unsafe { libc::socket(libc::AF_PACKET, libc::SOCK_RAW, (ETH_P_ALL).to_be() as libc::c_int) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let _owner = unsafe { File::from_raw_fd(fd) };
    let mut sll: libc::sockaddr_ll = unsafe { std::mem::zeroed() };
    sll.sll_family = libc::AF_PACKET as u16;
    sll.sll_protocol = ETH_P_ALL.to_be();
    sll.sll_ifindex = ifindex(iface) as i32;
    if unsafe { libc::bind(fd, &sll as *const _ as *const libc::sockaddr, std::mem::size_of::<libc::sockaddr_ll>() as u32) } < 0 {
        return Err(io::Error::last_os_error());
    }
    log(&format!("packet log on {iface}"));
    let mut b = [0u8; 2048];
    let mut shown = 0;
    loop {
        let mut from: libc::sockaddr_ll = unsafe { std::mem::zeroed() };
        let mut fl = std::mem::size_of::<libc::sockaddr_ll>() as u32;
        let n = unsafe { libc::recvfrom(fd, b.as_mut_ptr() as *mut libc::c_void, b.len(), 0, &mut from as *mut _ as *mut libc::sockaddr, &mut fl) };
        if n <= 0 {
            continue;
        }
        let dir = if from.sll_pkttype == 4 { "out" } else { "in" };
        if dir == "in" {
            if let Some((src, dns)) = mdns4_query(&b[..n as usize]) {
                if let Some((q, a)) = names(dns) {
                    if answered < 300 {
                        log(&format!("mDNS (IPv4) from {src}: asks {q:?} tells {a:?}"));
                    }
                    if q.iter().any(|x| x.contains("_airplay._tcp") || x.contains("rcd330air") || x.contains("_services._dns-sd")) {
                        if let Some(s) = &m4 {
                            let reply = announcement(name, PORT, txt, &link_local(iface), v4);
                            let to = std::net::SocketAddrV4::new(*src.ip(), 5353);
                            let r1 = s.send_to(&reply, to);
                            let r2 = s.send_to(&reply, "224.0.0.251:5353");
                            answered += 1;
                            if answered < 300 {
                                log(&format!("mDNS (IPv4): answered {to}: {:?}, multicast: {:?}", r1.map(|_| "ok"), r2.map(|_| "ok")));
                            }
                        }
                    }
                }
            }
        }
        // only the first 600 packets are logged; later ones (every video packet) are not even formatted
        if shown < 600 {
            if let Some(s) = summary(&b[..n as usize]) {
                shown += 1;
                log(&format!("pkt {dir} {s}"));
            }
        }
    }
}

/// One line per packet: addresses, protocol, ports and length.
pub fn summary(p: &[u8]) -> Option<String> {
    if p.len() < 14 {
        return None;
    }
    let mac = |o: usize| p[o..o + 6].iter().map(|x| format!("{x:02x}")).collect::<Vec<_>>().join(":");
    let et = u16::from_be_bytes([p[12], p[13]]);
    let l = &p[14..];
    let ports = |q: &[u8]| if q.len() >= 4 { format!(" {}>{}", u16::from_be_bytes([q[0], q[1]]), u16::from_be_bytes([q[2], q[3]])) } else { String::new() };
    let proto = |n: u8| match n { 6 => "tcp".to_string(), 17 => "udp".into(), 58 => "icmp6".into(), 1 => "icmp".into(), x => format!("proto{x}") };
    let s = match et {
        0x0800 if l.len() >= 20 => {
            let hl = ((l[0] & 15) as usize) * 4;
            format!("ipv4 {}.{}.{}.{} > {}.{}.{}.{} {}{}", l[12], l[13], l[14], l[15], l[16], l[17], l[18], l[19], proto(l[9]), ports(l.get(hl..).unwrap_or(&[])))
        }
        0x86dd if l.len() >= 40 => {
            let a = |o: usize| Ipv6Addr::from(<[u8; 16]>::try_from(&l[o..o + 16]).unwrap()).to_string();
            format!("ipv6 {} > {} {}{}", a(8), a(24), proto(l[6]), ports(&l[40..]))
        }
        0x0806 => "arp".into(),
        0x888e => "eapol (Wi-Fi key exchange)".into(),
        x => format!("ethertype 0x{x:04x}"),
    };
    Some(format!("{} > {} {s} len {}", mac(6), mac(0), p.len()))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recognises_requests() {
        assert!(is_request(b"POST /pair-verify RTSP/1.0\r\nCSeq: 0\r\n\r\n"));
        assert!(is_request(b"GET /info HTTP/1.1\r\n"));
        assert!(!is_request(&[0x11, 0x00, 0x9a, 0x44]));
        assert_eq!(content_length("POST /x RTSP/1.0\r\nContent-Length: 37\r\nCSeq: 1"), 37);
        assert_eq!(request_path("GET /info?txtAirPlay&txtRAOP RTSP/1.0\r\nCSeq: 1"), "/info");
        assert_eq!(request_path("POST /pair-setup RTSP/1.0"), "/pair-setup");
    }
    #[test]
    fn announcement_parses_back() {
        let p = announcement("RCD330 AIR", 7000, &["deviceid=AA".into(), "pk=00".into()], &["fe80::1".parse().unwrap()], Some([192, 168, 43, 1]));
        let (q, a) = names(&p).unwrap();
        assert!(q.is_empty());
        assert_eq!(a.len(), 5);
        assert_eq!(a[0], "_airplay._tcp.local type 12");
        assert_eq!(a[1], "RCD330 AIR._airplay._tcp.local type 33");
        assert_eq!(a[4], "rcd330air.local type 1");
    }
    #[test]
    fn follows_name_compression() {
        // query for _airplay._tcp.local with a second question pointing back at "_tcp.local"
        let mut p = vec![0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0];
        put_name(&mut p, "_airplay._tcp.local");
        p.extend_from_slice(&[0, 12, 0, 1]);
        p.extend_from_slice(&[4, b'_', b'r', b'a', b'p', 0xc0, 21, 0, 12, 0, 1]);
        let (q, _) = names(&p).unwrap();
        assert_eq!(q, vec!["_airplay._tcp.local", "_rap._tcp.local"]);
    }
    #[test]
    fn summarises_ipv4_tcp() {
        let mut p = vec![0u8; 14 + 20 + 4];
        p[12] = 8;
        p[14] = 0x45;
        p[14 + 9] = 6;
        p[14 + 12..14 + 16].copy_from_slice(&[192, 168, 43, 10]);
        p[14 + 16..14 + 20].copy_from_slice(&[192, 168, 43, 1]);
        p[34..38].copy_from_slice(&[0xc0, 0x00, 0x1b, 0x58]);
        assert!(summary(&p).unwrap().contains("ipv4 192.168.43.10 > 192.168.43.1 tcp 49152>7000"));
    }
}
