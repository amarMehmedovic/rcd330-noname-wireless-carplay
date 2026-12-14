//! Data-plane relays of one session: timing (UDP), screen (TCP, re-keyed), audio (UDP, decrypted /
//! encrypted). Every thread stops when the session's `alive` flag drops (checked at least every 500 ms).
use super::keys::{open_audio, seal_audio, PhoneScreen, RadioScreen};
use super::log;
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const POLL: Duration = Duration::from_millis(500);

pub fn is_timeout(e: &std::io::Error) -> bool {
    matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut)
}

/// A socket on the iPhone's side: dual-stack `[::]`, or IPv4 if the kernel has no IPv6 (the emulator).
pub fn udp_phone() -> std::io::Result<UdpSocket> {
    UdpSocket::bind("[::]:0").or_else(|_| UdpSocket::bind("0.0.0.0:0"))
}
pub fn tcp_phone() -> std::io::Result<TcpListener> {
    TcpListener::bind("[::]:0").or_else(|_| TcpListener::bind("0.0.0.0:0"))
}
/// A socket on the radio's side, in the family of our connection to carplayd (it answers to that peer).
pub fn udp_radio(radio: IpAddr) -> std::io::Result<UdpSocket> {
    if radio.is_ipv4() { UdpSocket::bind("0.0.0.0:0") } else { UdpSocket::bind("[::]:0") }
}

/// An address to send to from an iPhone-side socket: IPv4 peers become v4-mapped when the socket is IPv6.
pub fn phone_dest(sock: &UdpSocket, peer: SocketAddr) -> SocketAddr {
    match (sock.local_addr(), peer) {
        (Ok(SocketAddr::V6(_)), SocketAddr::V4(v4)) => SocketAddr::new(IpAddr::V6(v4.ip().to_ipv6_mapped()), v4.port()),
        _ => peer,
    }
}

pub fn ntp_now() -> u64 {
    let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    ((d.as_secs() + 2_208_988_800) << 32) | (((d.subsec_nanos() as u64) << 32) / 1_000_000_000)
}

/// The classic AirPlay timing reply (pt 0xd3) to a request (pt 0xd2): originate = their transmit time.
/// Layout as the emulator's radio accepted it (apclient) and as the reference receiver answers iPhones.
pub fn ntp_reply(q: &[u8], recv: u64, send: u64) -> Option<[u8; 32]> {
    if q.len() < 32 || q[1] & 0x7f != 0x52 {
        return None;
    }
    let mut r = [0u8; 32];
    r[0] = 0x80;
    r[1] = 0xd3;
    r[2] = 0;
    r[3] = 7;
    r[4..8].copy_from_slice(&q[4..8]);
    r[8..16].copy_from_slice(&q[24..32]);
    r[16..24].copy_from_slice(&recv.to_be_bytes());
    r[24..32].copy_from_slice(&send.to_be_bytes());
    Some(r)
}

/// Timing for one session, through two sockets:
/// - `phone_side` is the `timingPort` we give the iPhone. Requests (0xd2) the iPhone sends there are
///   answered from the local clock (the wired reference receiver answers requests; the radio and the
///   translator share one clock). Replies (0xd3) arriving there go back to the radio.
/// - `radio_side` is the `timingPort` we give the radio. The radio is the NTP client (seen in the
///   emulator); its requests are relayed from `phone_side` to the iPhone's `timingPort` (`phone`), as the
///   captured wireless head unit sends its own requests to the iPhone (docs 29 §10, 35 §9c), so the radio
///   syncs to the iPhone's clock as it does over a cable.
/// If the iPhone gave no timingPort, or has not answered 3 relayed requests, the radio is answered from the
/// local clock instead (inferred fallback; logged).
pub fn spawn_timing(phone_side: UdpSocket, radio_side: UdpSocket, phone: Option<SocketAddr>, alive: Arc<AtomicBool>) -> std::io::Result<()> {
    // (radio's address, relayed, answered by the iPhone, answering locally)
    let state = Arc::new(Mutex::new((None::<SocketAddr>, 0u64, 0u64, phone.is_none())));
    if phone.is_none() {
        log("timing: the iPhone gave no timingPort; the radio's requests are answered from the local clock");
    }
    {
        let (ps, rs, state, alive) = (phone_side.try_clone()?, radio_side.try_clone()?, state.clone(), alive.clone());
        std::thread::spawn(move || {
            let _ = ps.set_read_timeout(Some(POLL));
            let mut b = [0u8; 128];
            let mut answered = 0u64;
            while alive.load(Ordering::Relaxed) {
                match ps.recv_from(&mut b) {
                    Ok((n, from)) if n >= 2 && b[1] & 0x7f == 0x52 => {
                        let t = ntp_now();
                        if let Some(r) = ntp_reply(&b[..n], t, ntp_now()) {
                            let _ = ps.send_to(&r, from);
                            answered += 1;
                            if answered <= 2 || answered % 60 == 0 {
                                log(&format!("timing: answered the iPhone's request #{answered} from {from}"));
                            }
                        }
                    }
                    Ok((n, _)) if n >= 2 && b[1] & 0x7f == 0x53 => {
                        let mut g = state.lock().unwrap_or_else(|e| e.into_inner());
                        if g.3 {
                            continue;
                        }
                        g.2 += 1;
                        if g.2 == 1 {
                            log("timing: the iPhone answers timing requests; relaying its replies to the radio");
                        }
                        if let Some(r) = g.0 {
                            let _ = rs.send_to(&b[..n], r);
                        }
                    }
                    Ok(_) => {}
                    Err(e) if is_timeout(&e) => {}
                    Err(_) => break,
                }
            }
        });
    }
    std::thread::spawn(move || {
        let _ = radio_side.set_read_timeout(Some(POLL));
        let mut b = [0u8; 128];
        let mut seen = 0u64;
        while alive.load(Ordering::Relaxed) {
            match radio_side.recv_from(&mut b) {
                Ok((n, from)) => {
                    seen += 1;
                    if seen <= 2 {
                        log(&format!("timing: radio request #{seen} from {from}, {n} bytes"));
                    }
                    let local = {
                        let mut g = state.lock().unwrap_or_else(|e| e.into_inner());
                        g.0 = Some(from);
                        if !g.3 && g.1 >= 3 && g.2 == 0 {
                            g.3 = true;
                            log("timing: no answer from the iPhone's timingPort; answering the radio from the local clock");
                        }
                        if !g.3 {
                            g.1 += 1;
                        }
                        g.3
                    };
                    if local {
                        let t = ntp_now();
                        if let Some(r) = ntp_reply(&b[..n], t, ntp_now()) {
                            let _ = radio_side.send_to(&r, from);
                        }
                    } else if let Some(p) = phone {
                        let _ = phone_side.send_to(&b[..n], phone_dest(&phone_side, p));
                    }
                }
                Err(e) if is_timeout(&e) => {}
                Err(_) => break,
            }
        }
    });
    Ok(())
}

/// Drain a UDP socket (the keep-alive port the iPhone may send beacons to).
pub fn spawn_drain(sock: UdpSocket, alive: Arc<AtomicBool>) {
    std::thread::spawn(move || {
        let _ = sock.set_read_timeout(Some(POLL));
        let mut b = [0u8; 512];
        while alive.load(Ordering::Relaxed) {
            if let Err(e) = sock.recv_from(&mut b) {
                if !is_timeout(&e) {
                    break;
                }
            }
        }
    });
}

/// Counters of one session. The data threads only add to them (atomics, no lock, no allocation); the
/// session's reporter thread (stats.rs) reads them every few seconds and writes the `stat` lines.
/// Totals only ever grow (the reporter subtracts its previous reading); the `*_max_ns` fields hold the
/// worst value since the reporter's last reading (it swaps them to 0), `worst_*_ns` the worst of the session.
pub struct Stats {
    pub start: Instant,
    /// Video (opcode 0) frames re-wrapped, i.e. received and opened.
    pub screen_frames: AtomicU64,
    pub screen_other: AtomicU64,
    /// Video frames that did not open (dropped).
    pub screen_bad: AtomicU64,
    /// Video frames written to the radio.
    pub screen_out: AtomicU64,
    /// Bytes received on the screen connection (headers included, every opcode).
    pub screen_bytes: AtomicU64,
    /// Time waiting for the iPhone's next frame (header and body), every opcode.
    pub wait_ns: AtomicU64,
    /// Time in `rewrap_frame` / blocked writing to the radio, video frames.
    pub rewrap_ns: AtomicU64,
    pub write_ns: AtomicU64,
    pub rewrap_max_ns: AtomicU64,
    pub write_max_ns: AtomicU64,
    /// Largest time between two video frames arriving.
    pub gap_max_ns: AtomicU64,
    pub worst_rewrap_ns: AtomicU64,
    pub worst_write_ns: AtomicU64,
    pub worst_gap_ns: AtomicU64,
    /// When the first video frame arrived (ns after `start` + 1; 0 = none yet).
    pub first_video_ns: AtomicU64,
    /// When the latest video frame arrived (ns after `start`).
    pub last_video_ns: AtomicU64,
    /// What the screen thread is doing now (`PHASE_*`) and since when (ns after `start`): during a freeze no
    /// frame completes, so only this says whether it waits for the iPhone or is stuck writing to the radio.
    pub phase: AtomicU64,
    pub phase_since_ns: AtomicU64,
    /// Lowest video frame rate of one reporting interval that had frames, in 1/10 fps, + 1 (0 = none yet).
    pub worst_fps10: AtomicU64,
    pub audio_down: AtomicU64,
    pub audio_bad: AtomicU64,
    pub audio_up: AtomicU64,
    pub audio_seal_bad: AtomicU64,
    /// Touch/button reports the radio sent to the iPhone (event channel `hidSendReport`).
    pub hid: AtomicU64,
    /// The iPhone's `POST /feedback` keep-alives.
    pub feedback: AtomicU64,
    /// The `opus` audio preset (transcode.rs): set once a decoder or encoder runs; only then do the `stat` lines
    /// carry the codec fields. Packets decoded / failed, time per packet (sum, max this interval, worst of the
    /// session), the same for the microphone encoder; frames filled by concealment or silence (lost packets),
    /// media underruns (the queue ran dry while playing), media units dropped because the queue was full, RTCP
    /// packets on the 102 control port, PCM packets sent to the radio.
    pub codec_active: AtomicBool,
    pub dec_pkts: AtomicU64,
    pub dec_bad: AtomicU64,
    pub dec_ns: AtomicU64,
    pub dec_max_ns: AtomicU64,
    pub worst_dec_ns: AtomicU64,
    pub enc_pkts: AtomicU64,
    pub enc_bad: AtomicU64,
    pub enc_ns: AtomicU64,
    pub enc_max_ns: AtomicU64,
    pub worst_enc_ns: AtomicU64,
    pub plc: AtomicU64,
    pub underruns: AtomicU64,
    pub media_overflow: AtomicU64,
    pub rtcp: AtomicU64,
    pub pcm_out: AtomicU64,
}

impl Default for Stats {
    fn default() -> Stats {
        let z = || AtomicU64::new(0);
        Stats {
            start: Instant::now(),
            screen_frames: z(),
            screen_other: z(),
            screen_bad: z(),
            screen_out: z(),
            screen_bytes: z(),
            wait_ns: z(),
            rewrap_ns: z(),
            write_ns: z(),
            rewrap_max_ns: z(),
            write_max_ns: z(),
            gap_max_ns: z(),
            worst_rewrap_ns: z(),
            worst_write_ns: z(),
            worst_gap_ns: z(),
            first_video_ns: z(),
            last_video_ns: z(),
            phase: z(),
            phase_since_ns: z(),
            worst_fps10: z(),
            audio_down: z(),
            audio_bad: z(),
            audio_up: z(),
            audio_seal_bad: z(),
            hid: z(),
            feedback: z(),
            codec_active: AtomicBool::new(false),
            dec_pkts: z(),
            dec_bad: z(),
            dec_ns: z(),
            dec_max_ns: z(),
            worst_dec_ns: z(),
            enc_pkts: z(),
            enc_bad: z(),
            enc_ns: z(),
            enc_max_ns: z(),
            worst_enc_ns: z(),
            plc: z(),
            underruns: z(),
            media_overflow: z(),
            rtcp: z(),
            pcm_out: z(),
        }
    }
}

pub fn ns(d: Duration) -> u64 {
    d.as_nanos().min(u64::MAX as u128) as u64
}

/// `Stats::phase`: no screen stream / waiting for the iPhone's next frame / writing a frame to the radio.
pub const PHASE_NONE: u64 = 0;
pub const PHASE_PHONE: u64 = 1;
pub const PHASE_RADIO: u64 = 2;

impl Stats {
    pub fn set_phase(&self, phase: u64, at: Instant) {
        self.phase_since_ns.store(ns(at.saturating_duration_since(self.start)), Ordering::Relaxed);
        self.phase.store(phase, Ordering::Relaxed);
    }
}

fn read_full(s: &mut TcpStream, b: &mut [u8], alive: &AtomicBool) -> bool {
    let mut off = 0;
    while off < b.len() {
        match s.read(&mut b[off..]) {
            Ok(0) => return false,
            Ok(n) => off += n,
            Err(e) if is_timeout(&e) => {
                if !alive.load(Ordering::Relaxed) {
                    return false;
                }
            }
            Err(_) => return false,
        }
    }
    true
}

/// One screen frame from the iPhone re-wrapped for the radio. `hdr` is the 128-byte header as received
/// (bodySize LE at 0, opcode at 4). Opcode 0 bodies are opened with ChaCha20-Poly1305 (if 16 bytes or
/// more: the tag) and re-encrypted with the radio's continuous AES-CTR; every other opcode passes as is.
/// Returns None when an opcode-0 frame does not authenticate (it is then dropped, and the radio's
/// keystream does not move).
pub fn rewrap_frame(phone: &mut PhoneScreen, radio: &mut RadioScreen, hdr: &[u8; 128], body: &[u8]) -> Option<Vec<u8>> {
    let mut out = hdr.to_vec();
    if hdr[4] != 0 {
        out.extend_from_slice(body);
        return Some(out);
    }
    let mut plain = if body.len() >= 16 { phone.open(hdr, body)? } else { body.to_vec() };
    out[..4].copy_from_slice(&(plain.len() as u32).to_le_bytes());
    radio.apply(&mut plain);
    out.extend_from_slice(&plain);
    Some(out)
}

/// Screen (type 110): accept the iPhone on `listener`, connect to the radio's screen port, re-wrap.
pub fn spawn_screen(listener: TcpListener, radio: SocketAddr, scid: u64, output_key: [u8; 32], stats: Arc<Stats>, alive: Arc<AtomicBool>) {
    std::thread::spawn(move || {
        let _ = listener.set_nonblocking(true);
        let start = Instant::now();
        let (mut phone, peer) = loop {
            match listener.accept() {
                Ok(x) => break x,
                Err(e) if is_timeout(&e) => {
                    if !alive.load(Ordering::Relaxed) || start.elapsed() > Duration::from_secs(120) {
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(50));
                }
                Err(e) => return log(&format!("screen: accept failed: {e}")),
            }
        };
        let _ = phone.set_nonblocking(false);
        let _ = phone.set_read_timeout(Some(POLL));
        let mut car = match TcpStream::connect_timeout(&radio, Duration::from_secs(3)) {
            Ok(c) => c,
            Err(e) => return log(&format!("screen: iPhone {peer} connected, but the radio's screen port {radio} refused: {e}")),
        };
        let _ = car.set_nodelay(true);
        log(&format!("screen: iPhone {peer} <-> radio {radio}, streamConnectionID {scid}"));
        // Anything the radio sends back on the screen connection is only counted (not seen so far).
        if let Ok(mut back) = car.try_clone() {
            let alive = alive.clone();
            std::thread::spawn(move || {
                let _ = back.set_read_timeout(Some(POLL));
                let mut b = [0u8; 4096];
                let mut total = 0usize;
                while alive.load(Ordering::Relaxed) {
                    match back.read(&mut b) {
                        Ok(0) => break,
                        Ok(n) => {
                            if total == 0 {
                                log(&format!("screen: radio sent {n} bytes back on the screen connection (dropped)"));
                            }
                            total += n;
                        }
                        Err(e) if is_timeout(&e) => {}
                        Err(_) => break,
                    }
                }
            });
        }
        let mut ps = PhoneScreen::new(&output_key);
        let mut rs = RadioScreen::new(scid);
        let mut hdr = [0u8; 128];
        let mut bad_run = 0;
        // Timing (stats.rs reports it): three clock readings per frame, atomics only, nothing logged here.
        let mut t_ready = Instant::now();
        let mut last_video: Option<Instant> = None;
        stats.set_phase(PHASE_PHONE, t_ready);
        while read_full(&mut phone, &mut hdr, &alive) {
            let size = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
            if size > 8 << 20 {
                log(&format!("screen: frame of {size} bytes: stream out of step, closing"));
                break;
            }
            let mut body = vec![0u8; size];
            if !read_full(&mut phone, &mut body, &alive) {
                break;
            }
            let t_in = Instant::now();
            let video = hdr[4] == 0;
            stats.screen_bytes.fetch_add(128 + size as u64, Ordering::Relaxed);
            stats.wait_ns.fetch_add(ns(t_in.saturating_duration_since(t_ready)), Ordering::Relaxed);
            if video {
                match last_video {
                    Some(p) => {
                        stats.gap_max_ns.fetch_max(ns(t_in.saturating_duration_since(p)), Ordering::Relaxed);
                    }
                    None => {
                        let _ = stats.first_video_ns.compare_exchange(0, ns(t_in.saturating_duration_since(stats.start)) + 1, Ordering::Relaxed, Ordering::Relaxed);
                    }
                }
                last_video = Some(t_in);
                stats.last_video_ns.store(ns(t_in.saturating_duration_since(stats.start)), Ordering::Relaxed);
            }
            let wrapped = rewrap_frame(&mut ps, &mut rs, &hdr, &body);
            let t_wrapped = Instant::now();
            match wrapped {
                Some(out) => {
                    bad_run = 0;
                    let n = if video { stats.screen_frames.fetch_add(1, Ordering::Relaxed) + 1 } else { stats.screen_other.fetch_add(1, Ordering::Relaxed) + 1 };
                    if video && n == 1 {
                        // later frames: the reporter's `stat` lines (rate, sizes, times)
                        log(&format!("screen: video frame #{n} re-wrapped ({} -> {} body bytes)", size, out.len() - 128));
                    } else if !video && n <= 3 {
                        log(&format!("screen: opcode {} ({size} bytes) passed through", hdr[4]));
                    }
                    stats.set_phase(PHASE_RADIO, t_wrapped);
                    let ok = car.write_all(&out).is_ok();
                    let t_done = Instant::now();
                    stats.set_phase(PHASE_PHONE, t_done);
                    if video {
                        let (rw, wr) = (ns(t_wrapped.saturating_duration_since(t_in)), ns(t_done.saturating_duration_since(t_wrapped)));
                        stats.rewrap_ns.fetch_add(rw, Ordering::Relaxed);
                        stats.rewrap_max_ns.fetch_max(rw, Ordering::Relaxed);
                        stats.write_ns.fetch_add(wr, Ordering::Relaxed);
                        stats.write_max_ns.fetch_max(wr, Ordering::Relaxed);
                        if ok {
                            stats.screen_out.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                    if !ok {
                        log("screen: the radio closed its screen connection");
                        break;
                    }
                    t_ready = t_done;
                }
                None => {
                    t_ready = t_wrapped;
                    bad_run += 1;
                    let n = stats.screen_bad.fetch_add(1, Ordering::Relaxed) + 1;
                    if n <= 3 {
                        log(&format!("screen: video frame does NOT decrypt (wrong key?), dropped ({size} bytes)"));
                    }
                    if bad_run >= 5 {
                        log("screen: 5 frames in a row do not decrypt, closing");
                        break;
                    }
                }
            }
        }
        stats.set_phase(PHASE_NONE, Instant::now());
        log(&format!("screen: ended after {} video frames, {} other, {} bad", stats.screen_frames.load(Ordering::Relaxed), stats.screen_other.load(Ordering::Relaxed), stats.screen_bad.load(Ordering::Relaxed)));
        let _ = car.shutdown(std::net::Shutdown::Both);
    });
}

/// One audio stream (100/101): iPhone RTP (encrypted, output key) -> plain RTP to the radio's dataPort;
/// radio RTP on `radio_side` (the microphone, type 100) -> encrypted (input key) to the iPhone's dataPort.
pub struct AudioRelay {
    pub phone_side: UdpSocket,
    pub radio_side: UdpSocket,
    pub ty: i64,
}

impl AudioRelay {
    pub fn new(radio_ip: IpAddr, ty: i64) -> std::io::Result<AudioRelay> {
        Ok(AudioRelay { phone_side: udp_phone()?, radio_side: udp_radio(radio_ip)?, ty })
    }
    pub fn phone_port(&self) -> u16 {
        self.phone_side.local_addr().map(|a| a.port()).unwrap_or(0)
    }
    pub fn radio_port(&self) -> u16 {
        self.radio_side.local_addr().map(|a| a.port()).unwrap_or(0)
    }

    pub fn start(self, radio_data: SocketAddr, phone_uplink: Option<SocketAddr>, keys: ([u8; 32], [u8; 32]), stats: Arc<Stats>, alive: Arc<AtomicBool>) -> std::io::Result<()> {
        let (output, input) = keys;
        let ty = self.ty;
        {
            let (ps, rs, stats, alive) = (self.phone_side.try_clone()?, self.radio_side.try_clone()?, stats.clone(), alive.clone());
            std::thread::spawn(move || {
                let _ = ps.set_read_timeout(Some(POLL));
                let mut b = [0u8; 4096];
                while alive.load(Ordering::Relaxed) {
                    match ps.recv_from(&mut b) {
                        Ok((n, from)) => match open_audio(&output, &b[..n]) {
                            Some(plain) => {
                                let k = stats.audio_down.fetch_add(1, Ordering::Relaxed) + 1;
                                if k == 1 {
                                    log(&format!("audio {ty}: first packet from {from} decrypted, {} bytes plain -> radio {radio_data}", plain.len()));
                                }
                                let _ = rs.send_to(&plain, radio_data);
                            }
                            None => {
                                if stats.audio_bad.fetch_add(1, Ordering::Relaxed) == 0 {
                                    log(&format!("audio {ty}: packet from {from} does NOT decrypt ({n} bytes), dropped"));
                                }
                            }
                        },
                        Err(e) if is_timeout(&e) => {}
                        Err(_) => break,
                    }
                }
            });
        }
        std::thread::spawn(move || {
            let (ps, rs) = (self.phone_side, self.radio_side);
            let _ = rs.set_read_timeout(Some(POLL));
            let mut b = [0u8; 4096];
            let mut counter = 0u64;
            while alive.load(Ordering::Relaxed) {
                match rs.recv_from(&mut b) {
                    Ok((n, _)) => {
                        let Some(dst) = phone_uplink else { continue };
                        match seal_audio(&input, &b[..n], counter) {
                            Some(p) => {
                                counter += 1;
                                if stats.audio_up.fetch_add(1, Ordering::Relaxed) == 0 {
                                    log(&format!("audio {ty}: first microphone packet from the radio -> iPhone {dst}"));
                                }
                                let _ = ps.send_to(&p, phone_dest(&ps, dst));
                            }
                            None => {
                                if stats.audio_seal_bad.fetch_add(1, Ordering::Relaxed) == 0 {
                                    log(&format!("audio {ty}: microphone packet from the radio cannot be encrypted ({n} bytes), dropped"));
                                }
                            }
                        }
                    }
                    Err(e) if is_timeout(&e) => {}
                    Err(_) => break,
                }
            }
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::translate::keys::radio_screen_key;
    use aes::cipher::{KeyIvInit, StreamCipher};

    #[test]
    fn ntp_reply_layout() {
        let mut q = [0u8; 32];
        q[0] = 0x80;
        q[1] = 0xd2;
        q[3] = 7;
        q[24..32].copy_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
        let r = ntp_reply(&q, 10, 11).unwrap();
        assert_eq!(&r[..4], &[0x80, 0xd3, 0, 7]);
        assert_eq!(&r[8..16], &[1, 2, 3, 4, 5, 6, 7, 8]);
        assert_eq!(u64::from_be_bytes(r[16..24].try_into().unwrap()), 10);
        assert!(ntp_reply(&q[..20], 0, 0).is_none());
        q[1] = 0xd3;
        assert!(ntp_reply(&q, 0, 0).is_none(), "replies are not answered");
    }

    /// iPhone frames -> radio frames: headers resized, opcode 1 untouched, and the radio's view (one
    /// AES-CTR keystream over all opcode-0 bodies, decrypted independently here) gives the plaintext.
    #[test]
    fn screen_rewrap_end_to_end() {
        let key = [5u8; 32];
        let scid = 20015998341291u64;
        let mut iphone = PhoneScreen::new(&key);
        let (mut ps, mut rs) = (PhoneScreen::new(&key), RadioScreen::new(scid));
        let (k, iv) = radio_screen_key(scid, &[0; 16]);
        let mut radio_view = crate::translate::keys::Aes128Ctr::new(&k.into(), &iv.into());
        let frames: Vec<(u8, Vec<u8>)> = vec![(1, b"avcC-config".to_vec()), (0, vec![0x65; 2122]), (2, vec![]), (0, vec![0x41; 211]), (0, vec![0x41; 182])];
        for (op, plain) in frames {
            let mut hdr = [0u8; 128];
            hdr[4] = op;
            let body = if op == 0 {
                hdr[..4].copy_from_slice(&((plain.len() + 16) as u32).to_le_bytes());
                iphone.seal(&hdr, &plain)
            } else {
                hdr[..4].copy_from_slice(&(plain.len() as u32).to_le_bytes());
                plain.clone()
            };
            let out = rewrap_frame(&mut ps, &mut rs, &hdr, &body).unwrap();
            let size = u32::from_le_bytes(out[..4].try_into().unwrap()) as usize;
            assert_eq!(size, plain.len());
            assert_eq!(out[4], op);
            let mut got = out[128..].to_vec();
            if op == 0 {
                radio_view.apply_keystream(&mut got);
            }
            assert_eq!(got, plain);
        }
    }

    #[test]
    fn screen_rewrap_drops_bad_frame_without_moving_the_keystream() {
        let key = [5u8; 32];
        let mut iphone = PhoneScreen::new(&key);
        let (mut ps, mut rs) = (PhoneScreen::new(&key), RadioScreen::new(1));
        let mut hdr = [0u8; 128];
        hdr[..4].copy_from_slice(&(10u32 + 16).to_le_bytes());
        let good = iphone.seal(&hdr, b"0123456789");
        let mut bad = good.clone();
        bad[0] ^= 1;
        assert!(rewrap_frame(&mut ps, &mut rs, &hdr, &bad).is_none());
        let out = rewrap_frame(&mut ps, &mut rs, &hdr, &good).unwrap();
        let mut fresh = RadioScreen::new(1);
        let mut x = out[128..].to_vec();
        fresh.apply(&mut x);
        assert_eq!(x, b"0123456789");
    }
}
