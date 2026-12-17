//! TEST ONLY. A pretend iPhone starting WIRELESS CarPlay against the translator (`wcpd --translate`): a Rust
//! port of test/sim/fake_wireless_iphone.py, so the same session can be driven from inside the emulated radio
//! (no Python there). With no options it does exactly what the Python version does, in the same order, with
//! the same test patterns and the same result file; the extra options are for the emulator run
//! (docs/design/translator-design.md §10).
//!
//! Where its behaviour comes from (docs/design/translator-design.md §9; W = the two captured wireless CarPlay
//! sessions in lvalen91/carplayd branch legacy docs 24-37, RC = that project's wired receiver code):
//!   - plaintext GET /info first only to learn the car key (seen from a real iPhone in our P13 test);
//!   - pair-verify in clear with X-Apple-HKP: 2 (W 29/30); pair-setup with PIN 3939 first when not paired;
//!   - encrypted POST /auth-setup = 01 + X25519 key (W 28/34/37, RC mfi/src/sap.rs);
//!   - session SETUP with the keys of the captured iOS 27 SETUP (W 27, RC fixture; values made up);
//!   - event connection to eventPort right after the SETUP reply (W 24 §5); answers the car's commands;
//!   - GET /info, RECORD, modesChanged, then stream SETUPs after RECORD (W 24/27), including a 102 media
//!     stream the translator must leave out;
//!   - screen: 128-byte headers, opcode 1 avcC plain, opcode 0 ChaCha20-Poly1305 (AAD header, counter
//!     nonce, bodySize incl. tag), opcode 5 keep-alive (W 25/31, RC session.rs);
//!   - audio RTP [hdr12][ct][tag16][nonce8 LE], AAD hdr[4:12], PT 100/101, +480 per packet (W 25, RC stream.rs);
//!   - answers the car's NTP requests on its timingPort (W 29 §10, 35 §9c);
//!   - decrypts microphone RTP sent to its dataPort with the Input key (W 29 direction, RC uplink.rs).
//! GUESSED: /feedback cadence, the modesChanged plist shape, audio format choice (first bit the car offers),
//! frame contents (hash-derived test patterns), TEARDOWN at the end.
//! Emulator-only options, all GUESSED or borrowed from apclient (the wired stand-in the radio accepted):
//! --h264 (real pictures, avcC before every IDR, as apclient), --modes / --answer-modes (apclient -m / -E),
//! --streams-before-record (the wired order the radio was seen to accept), --no-teardown, --silence.
//!
//! This program is NOT an independent check of the translator: it uses the same crates and the same reading
//! of the sources as wcpd. The independent check on the build machine stays the Python fake.
mod bplist;
mod crypto;

use bplist::Value;
use crypto::*;
use ed25519_dalek::{Signer, Verifier};
use num_bigint::BigUint;
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const USAGE: &str = "usage: fake-iphone <host> <port> <result.json> [options]
  as the Python fake:  --expect-drop  --expect-refusal  --check-mock-signature  --frames N (default 30)
  --seconds S          stream for about S seconds instead (frames = S x fps)
  --fps F              video frames (and audio packets) per second, default 20 (the Python fake's 50 ms)
  --streams LIST       which streams to set up: screen,main,alt,media (default all; media = a 102 stream
                       the translator must leave out)
  --state DIR          where the phone's key (.wireless-phone-key) is kept (default $FAKE_IPHONE_STATE, else .)
  --pair auto|setup|verify   auto (default): pair-setup only if no key file yet; setup: always pair-setup
                       first; verify: pair-verify only, fail if there is no key file
  --pin PIN            pair-setup PIN (default 3939)
  --h264 FILE          send the H.264 pictures of FILE (Annex B, e.g. /opt/phase3/frame.h264) instead of test
                       patterns: avcC (opcode 1) before every IDR, pictures cycled, as apclient
  --modes S,A          modesChanged after RECORD with screen entity S and main audio entity A (1 = iPhone,
                       2 = car), as apclient -m; default: the Python fake's (screen only, entity 2)
  --answer-modes       answer the car's changeModes with modesChanged, as apclient -E
  --streams-before-record   stream SETUPs before RECORD (the wired order); default after (as captured)
  --no-teardown        end by closing the connections without TEARDOWN (the translator must send it)
  --silence            audio payloads all zero instead of test patterns
  --timeout S          control-connection connect/read timeout, default 15 (the Python fake's); raise it in the
                       emulator, where pair-setup (SRP-3072) is slow
  --audio-plan DIR     the compressed-audio sequence of the translator's `opus` preset (use with --streams screen):
                       102 media in AAC-LC 48 kHz stereo (DIR/tone-aaclc-48k-stereo.au) for 3 s; then 100 voice in
                       Opus 16 kHz with the microphone (DIR/voice-opus-16k-mono.au) and 101 alerts in Opus 48 kHz
                       (DIR/alert-opus-48k-mono.au) for 2.5 s; TEARDOWN 100+101; media 2 s more; FLUSH; TEARDOWN 102.
                       The microphone's Opus packets are written to <result.json>.mic.au ([u16 BE length][packet])
  --garbage            with --audio-plan: every 7th audio packet carries random bytes instead of the codec's,
                       every 50th has a broken tag (the translator must count them and carry on)
  --audio-rates2       with --audio-plan: the other rates the `opus` preset offers (W008): media AAC-LC 44.1 kHz stereo
                       (DIR/tone-aaclc-44k-stereo.au) and voice Opus 24 kHz (DIR/voice-opus-24k-mono.au, 480 samples)";

struct Opts {
    host: String,
    port: u16,
    out: String,
    expect_drop: bool,
    expect_refusal: bool,
    check_mock_signature: bool,
    frames: usize,
    fps: f64,
    streams: Vec<String>,
    state: String,
    pair: String,
    pin: String,
    h264: Option<String>,
    modes: Option<(i64, i64)>,
    answer_modes: bool,
    streams_before_record: bool,
    teardown: bool,
    silence: bool,
    timeout: f64,
    audio_plan: Option<String>,
    garbage: bool,
    rates2: bool,
}

fn parse_opts() -> Result<Opts, String> {
    let a: Vec<String> = std::env::args().skip(1).collect();
    let flag = |f: &str| a.iter().any(|x| x == f);
    let val = |f: &str| a.iter().position(|x| x == f).map(|i| a.get(i + 1).cloned().ok_or(format!("{f} needs a value"))).transpose();
    // positional = the first three words that are neither an option nor an option's value
    let mut positional = Vec::new();
    let mut skip = false;
    for x in &a {
        if skip {
            skip = false;
            continue;
        }
        if x.starts_with("--") {
            skip = matches!(x.as_str(), "--frames" | "--seconds" | "--fps" | "--streams" | "--state" | "--pair" | "--pin" | "--h264" | "--modes" | "--timeout" | "--audio-plan");
            continue;
        }
        positional.push(x.clone());
    }
    if positional.len() < 3 {
        return Err(USAGE.into());
    }
    let fps: f64 = val("--fps")?.map(|v| v.parse().map_err(|_| "--fps: not a number")).transpose()?.unwrap_or(20.0);
    if !(fps > 0.0 && fps <= 200.0) {
        return Err("--fps must be between 0 and 200".into());
    }
    let mut frames: usize = val("--frames")?.map(|v| v.parse().map_err(|_| "--frames: not a number")).transpose()?.unwrap_or(30);
    if let Some(s) = val("--seconds")? {
        let s: f64 = s.parse().map_err(|_| "--seconds: not a number")?;
        frames = (s * fps).round().max(1.0) as usize;
    }
    let streams: Vec<String> = val("--streams")?.unwrap_or_else(|| "screen,main,alt,media".into()).split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
    if let Some(bad) = streams.iter().find(|s| !["screen", "main", "alt", "media"].contains(&s.as_str())) {
        return Err(format!("--streams: unknown stream {bad}"));
    }
    let pair = val("--pair")?.unwrap_or_else(|| "auto".into());
    if !["auto", "setup", "verify"].contains(&pair.as_str()) {
        return Err("--pair must be auto, setup or verify".into());
    }
    let modes = match val("--modes")? {
        Some(m) => {
            let p: Vec<i64> = m.split(',').filter_map(|x| x.trim().parse().ok()).collect();
            if p.len() != 2 {
                return Err("--modes needs S,A".into());
            }
            Some((p[0], p[1]))
        }
        None => None,
    };
    Ok(Opts {
        host: positional[0].clone(),
        port: positional[1].parse().map_err(|_| "port: not a number")?,
        out: positional[2].clone(),
        expect_drop: flag("--expect-drop"),
        expect_refusal: flag("--expect-refusal"),
        check_mock_signature: flag("--check-mock-signature"),
        frames,
        fps,
        streams,
        state: val("--state")?.or_else(|| std::env::var("FAKE_IPHONE_STATE").ok()).unwrap_or_else(|| ".".into()),
        pair,
        pin: val("--pin")?.unwrap_or_else(|| "3939".into()),
        h264: val("--h264")?,
        modes,
        answer_modes: flag("--answer-modes"),
        streams_before_record: flag("--streams-before-record"),
        teardown: !flag("--no-teardown"),
        silence: flag("--silence"),
        timeout: match val("--timeout")? {
            Some(t) => t.parse::<f64>().ok().filter(|t| *t > 0.0 && *t < 3600.0).ok_or("--timeout: seconds between 0 and 3600")?,
            None => 15.0,
        },
        audio_plan: val("--audio-plan")?,
        garbage: flag("--garbage"),
        rates2: flag("--audio-rates2"),
    })
}

// ---------- the result file (same keys as the Python fake's) ----------

#[derive(Default)]
struct Report {
    steps: Vec<String>,
    errors: Vec<String>,
    screen_sent_sha256: Vec<String>,
    audio_sent_sha256: Vec<(String, Vec<String>)>,
    mic_got_sha256: Vec<String>,
    mic_bad: u64,
    events_got: Vec<Option<String>>,
    timing_answered: u64,
    info: Option<String>,
    setup_reply: Option<Vec<String>>,
    streams_reply: Option<Value>,
    dropped: bool,
    refused: Option<u16>,
    /// the encrypted /info's audioFormats and audioLatencies, as JSON
    info_audio: Option<String>,
    /// microphone payloads that opened (the RTP payload, without the header), for --audio-plan
    mic_plain: Vec<Vec<u8>>,
    audio_plan: Option<String>,
}

fn jlist(v: &[String]) -> String {
    format!("[{}]", v.iter().map(|s| bplist::json_str(s)).collect::<Vec<_>>().join(", "))
}

impl Report {
    fn json(&self) -> String {
        let mut f = vec![
            ("program", bplist::json_str("fake-iphone-rs")),
            ("steps", jlist(&self.steps)),
            ("errors", jlist(&self.errors)),
            ("screen_sent_sha256", jlist(&self.screen_sent_sha256)),
            ("audio_sent_sha256", format!("{{{}}}", self.audio_sent_sha256.iter().map(|(k, v)| format!("{}: {}", bplist::json_str(k), jlist(v))).collect::<Vec<_>>().join(", "))),
            ("mic_got_sha256", jlist(&self.mic_got_sha256)),
            ("mic_bad", self.mic_bad.to_string()),
            ("events_got", format!("[{}]", self.events_got.iter().map(|e| e.as_deref().map(bplist::json_str).unwrap_or_else(|| "null".into())).collect::<Vec<_>>().join(", "))),
            ("timing_answered", self.timing_answered.to_string()),
            ("info", self.info.clone().unwrap_or_else(|| "null".into())),
            ("setup_reply", self.setup_reply.as_ref().map(|v| jlist(v)).unwrap_or_else(|| "null".into())),
            ("streams_reply", self.streams_reply.as_ref().map(Value::json).unwrap_or_else(|| "null".into())),
            ("dropped", self.dropped.to_string()),
        ];
        if let Some(r) = self.refused {
            f.push(("refused", r.to_string()));
        }
        if let Some(a) = &self.info_audio {
            f.push(("info_audio", a.clone()));
        }
        if let Some(a) = &self.audio_plan {
            f.push(("audio_plan", a.clone()));
        }
        format!("{{\n{}\n}}\n", f.iter().map(|(k, v)| format!(" \"{k}\": {v}")).collect::<Vec<_>>().join(",\n"))
    }
}

struct Ctx {
    r: Mutex<Report>,
    stop: AtomicBool,
    t0: Instant,
    /// --answer-modes: the event thread asks the main loop to send modesChanged (screen << 8 | audio, 0 = none)
    pending_modes: AtomicU32,
}

impl Ctx {
    fn say(&self, m: &str) {
        let t = self.t0.elapsed().as_secs_f64();
        let mut o = std::io::stdout().lock();
        let _ = writeln!(o, "fake iPhone: [{t:6.1}] {m}");
        let _ = o.flush();
    }
    fn step(&self, m: &str) {
        self.r.lock().unwrap().steps.push(m.into());
        self.say(m);
    }
    fn err(&self, m: &str) {
        self.r.lock().unwrap().errors.push(m.into());
        self.say(&format!("ERROR {m}"));
    }
}

/// Io = the connection went away (the Python fake's ConnectionError/OSError); Check = a check failed.
enum Fail {
    Io(String),
    Check(String),
}

impl From<std::io::Error> for Fail {
    fn from(e: std::io::Error) -> Fail {
        Fail::Io(e.to_string())
    }
}

macro_rules! check {
    ($c:expr, $($m:tt)*) => {
        if !$c {
            return Err(Fail::Check(format!($($m)*)));
        }
    };
}

fn need<T>(v: Option<T>, what: &str) -> Result<T, Fail> {
    v.ok_or_else(|| Fail::Check(what.into()))
}

// ---------- RTSP over the (maybe encrypted) control connection ----------

struct Msg {
    line: String,
    hdr: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Msg {
    fn h(&self, k: &str) -> Option<&str> {
        self.hdr.iter().find(|(x, _)| x == k).map(|(_, v)| v.as_str())
    }
}

/// Takes one complete message off the front of `buf`, if there is one.
fn split_msg(buf: &mut Vec<u8>) -> Option<Msg> {
    let end = buf.windows(4).position(|w| w == b"\r\n\r\n")?;
    let head: String = buf[..end].iter().map(|c| *c as char).collect();
    let mut lines = head.split("\r\n");
    let line = lines.next().unwrap_or("").to_string();
    let hdr: Vec<(String, String)> = lines.filter_map(|l| l.split_once(':')).map(|(k, v)| (k.trim().to_lowercase(), v.trim().to_string())).collect();
    let n: usize = hdr.iter().find(|(k, _)| k == "content-length").and_then(|(_, v)| v.parse().ok()).unwrap_or(0);
    if buf.len() < end + 4 + n {
        return None;
    }
    let body = buf[end + 4..end + 4 + n].to_vec();
    buf.drain(..end + 4 + n);
    Some(Msg { line, hdr, body })
}

struct Control {
    s: TcpStream,
    cseq: u32,
    ch: Option<Framed>,
    plain: Vec<u8>,
}

const PLIST: &str = "application/x-apple-binary-plist";
const OCTETS: &str = "application/octet-stream";

impl Control {
    fn connect(addr: SocketAddr, timeout: f64) -> std::io::Result<Control> {
        let t = Duration::from_secs_f64(timeout);
        let s = TcpStream::connect_timeout(&addr, t)?;
        s.set_read_timeout(Some(t))?;
        s.set_write_timeout(Some(t))?;
        let _ = s.set_nodelay(true);
        Ok(Control { s, cseq: 0, ch: None, plain: Vec::new() })
    }

    /// The controller's side of the accessory's channel: it reads with Control-Read and writes with Control-Write.
    fn encrypt_with(&mut self, shared: &[u8]) {
        self.ch = Some(Framed::new(hkdf(shared, "Control-Salt", "Control-Read-Encryption-Key"), hkdf(shared, "Control-Salt", "Control-Write-Encryption-Key")));
    }

    fn req(&mut self, cx: &Ctx, method: &str, uri: &str, body: &[u8], ctype: &str, extra: &str) -> Result<(u16, Msg), Fail> {
        self.cseq += 1;
        let mut m = format!("{method} {uri} RTSP/1.0\r\nCSeq: {}\r\nContent-Length: {}\r\n", self.cseq, body.len());
        if !body.is_empty() {
            m += &format!("Content-Type: {ctype}\r\n");
        }
        m += "User-Agent: AirPlay/980.63.2\r\nX-Apple-ProtocolVersion: 1\r\n";
        m += extra;
        m += "\r\n";
        let mut data = m.into_bytes();
        data.extend_from_slice(body);
        let wire = match self.ch.as_mut() {
            Some(c) => c.seal(&data),
            None => data,
        };
        self.s.write_all(&wire)?;
        let mut tmp = vec![0u8; 65536];
        loop {
            if let Some(r) = split_msg(&mut self.plain) {
                if r.h("cseq") != Some(&self.cseq.to_string()) {
                    cx.err(&format!("reply CSeq {:?} for {}", r.h("cseq"), self.cseq));
                }
                let st = r.line.split(' ').nth(1).and_then(|x| x.parse().ok()).unwrap_or(0);
                return Ok((st, r));
            }
            let n = self.s.read(&mut tmp)?;
            if n == 0 {
                return Err(Fail::Io("control connection closed".into()));
            }
            match self.ch.as_mut() {
                Some(c) => {
                    let p = need(c.open(&tmp[..n]), "control data does not decrypt")?;
                    self.plain.extend(p);
                }
                None => self.plain.extend_from_slice(&tmp[..n]),
            }
        }
    }

    fn plist(&mut self, cx: &Ctx, method: &str, uri: &str, v: &Value) -> Result<(u16, Msg), Fail> {
        self.req(cx, method, uri, &bplist::encode(v), PLIST, "")
    }
}

// ---------- pairing (controller side) ----------

fn big(b: &[u8]) -> BigUint {
    BigUint::from_bytes_be(b)
}

fn pad384(x: &BigUint) -> Vec<u8> {
    let b = x.to_bytes_be();
    let mut o = vec![0u8; 384usize.saturating_sub(b.len())];
    o.extend(b);
    o
}

fn pair(cx: &Ctx, c: &mut Control, o: &Opts, carpk: &[u8], pid: &[u8], ltsk: &ed25519_dalek::SigningKey, need_setup: bool) -> Result<Vec<u8>, Fail> {
    let ltpk = ltsk.verifying_key().to_bytes();
    if need_setup {
        let hkp = "X-Apple-HKP: 4\r\n";
        let n = need(BigUint::parse_bytes(include_str!("../../srp_n.hex").trim().as_bytes(), 16), "srp_n.hex")?;
        let g = BigUint::from(5u32);
        let (_, r) = c.req(cx, "POST", "/pair-setup", &tlv(&[(6, &[1]), (0, &[0])]), OCTETS, hkp)?;
        let m = untlv(&r.body);
        let salt = need(tget(&m, 2), "pair-setup M2: no salt")?.to_vec();
        let b_pub = big(need(tget(&m, 3), "pair-setup M2: no server key")?);
        let a = big(&random::<32>());
        let a_pub = g.modpow(&a, &n);
        let k = big(&sha512(&[&pad384(&n), &pad384(&g)]));
        let u = big(&sha512(&[&pad384(&a_pub), &pad384(&b_pub)]));
        let x = big(&sha512(&[&salt, &sha512(&[format!("Pair-Setup:{}", o.pin).as_bytes()])]));
        let kv = (&k * g.modpow(&x, &n)) % &n;
        let base = ((&b_pub % &n) + &n - kv) % &n;
        let s = base.modpow(&(&a + &u * &x), &n);
        let key = sha512(&[&s.to_bytes_be()]);
        let hn = sha512(&[&n.to_bytes_be()]);
        let hg = sha512(&[&[5u8]]);
        let hx: Vec<u8> = hn.iter().zip(hg.iter()).map(|(p, q)| p ^ q).collect();
        let (ab, bb) = (a_pub.to_bytes_be(), b_pub.to_bytes_be());
        let m1 = sha512(&[&hx, &sha512(&[b"Pair-Setup"]), &salt, &ab, &bb, &key]);
        let (_, r) = c.req(cx, "POST", "/pair-setup", &tlv(&[(6, &[3]), (3, &ab), (4, &m1)]), OCTETS, hkp)?;
        let m = untlv(&r.body);
        check!(tget(&m, 7).is_none() && tget(&m, 4) == Some(&sha512(&[&ab, &m1, &key])[..]), "pair-setup M4");
        let ek = hkdf(&key, "Pair-Setup-Encrypt-Salt", "Pair-Setup-Encrypt-Info");
        let sx = hkdf(&key, "Pair-Setup-Controller-Sign-Salt", "Pair-Setup-Controller-Sign-Info");
        let sig = ltsk.sign(&[&sx[..], pid, &ltpk].concat()).to_bytes();
        let sub = tlv(&[(1, pid), (3, &ltpk), (10, &sig)]);
        let (_, r) = c.req(cx, "POST", "/pair-setup", &tlv(&[(6, &[5]), (5, &seal(&ek, &lnonce("PS-Msg05"), &sub, b""))]), OCTETS, hkp)?;
        let m = untlv(&r.body);
        check!(tget(&m, 7).is_none(), "pair-setup M6");
        let sub = untlv(&need(open(&ek, &lnonce("PS-Msg06"), need(tget(&m, 5), "pair-setup M6: no data")?, b""), "pair-setup M6 does not decrypt")?);
        check!(tget(&sub, 3) == Some(carpk), "car key in pair-setup differs from /info pk");
        cx.step(&format!("pair-setup M1-M6 with PIN {} done", o.pin));
    }
    let eph = x25519_dalek::StaticSecret::from(random::<32>());
    let epub = x25519_dalek::PublicKey::from(&eph).to_bytes();
    let (_, r) = c.req(cx, "POST", "/pair-verify", &tlv(&[(6, &[1]), (3, &epub)]), OCTETS, "X-Apple-HKP: 2\r\nX-Apple-PD: 1\r\n")?;
    let m = untlv(&r.body);
    let apub: [u8; 32] = need(tget(&m, 3).and_then(|x| x.try_into().ok()), "pair-verify M2: no key")?;
    let shared = eph.diffie_hellman(&x25519_dalek::PublicKey::from(apub)).to_bytes();
    let sk = hkdf(&shared, "Pair-Verify-Encrypt-Salt", "Pair-Verify-Encrypt-Info");
    let sub = untlv(&need(open(&sk, &lnonce("PV-Msg02"), need(tget(&m, 5), "pair-verify M2: no data")?, b""), "pair-verify M2 does not decrypt")?);
    let vk = need(carpk.try_into().ok().and_then(|k: [u8; 32]| ed25519_dalek::VerifyingKey::from_bytes(&k).ok()), "car key is not an Ed25519 key")?;
    let sig = need(tget(&sub, 10).and_then(|s| ed25519_dalek::Signature::from_slice(s).ok()), "pair-verify M2: no signature")?;
    check!(vk.verify(&[&apub[..], need(tget(&sub, 1), "pair-verify M2: no car id")?, &epub].concat(), &sig).is_ok(), "pair-verify M2: the car's signature does not verify");
    let sig = ltsk.sign(&[&epub[..], pid, &apub].concat()).to_bytes();
    let sub = tlv(&[(1, pid), (10, &sig)]);
    let (_, r) = c.req(cx, "POST", "/pair-verify", &tlv(&[(6, &[3]), (5, &seal(&sk, &lnonce("PV-Msg03"), &sub, b""))]), OCTETS, "X-Apple-HKP: 2\r\n")?;
    let m = untlv(&r.body);
    check!(tget(&m, 6) == Some(&[4u8][..]) && tget(&m, 7).is_none(), "pair-verify M4 {:?}", m);
    cx.step("pair-verify done; control channel encrypted");
    c.encrypt_with(&shared);
    Ok(shared.to_vec())
}

// ---------- helper threads ----------

/// Answers the car's NTP-style timing requests (80 d2) with 80 d3 replies.
fn ntp_responder(cx: Arc<Ctx>, u: UdpSocket) {
    let _ = u.set_read_timeout(Some(Duration::from_millis(500)));
    let mut q = [0u8; 128];
    while !cx.stop.load(Ordering::Relaxed) {
        let Ok((n, a)) = u.recv_from(&mut q) else { continue };
        if n >= 32 && q[1] & 0x7f == 0x52 {
            let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            let now = (((d.as_secs() + 2208988800) << 32) | ((d.subsec_nanos() as u64) << 32) / 1_000_000_000).to_be_bytes();
            let mut rep = vec![0x80, 0xd3, 0, 7];
            rep.extend_from_slice(&q[4..8]);
            rep.extend_from_slice(&q[24..32]);
            rep.extend_from_slice(&now);
            rep.extend_from_slice(&now);
            let _ = u.send_to(&rep, a);
            cx.r.lock().unwrap().timing_answered += 1;
        }
    }
}

/// The car's event connection (we connect, the car sends POST /command; we answer 200). The car writes with
/// Events-Write and reads with Events-Read (RC rtsp/src/control.rs); we mirror it.
fn event_channel(cx: Arc<Ctx>, addr: SocketAddr, shared: Vec<u8>, answer_modes: bool, modes: (i64, i64)) {
    let mut ch = Framed::new(hkdf(&shared, "Events-Salt", "Events-Write-Encryption-Key"), hkdf(&shared, "Events-Salt", "Events-Read-Encryption-Key"));
    let Ok(mut s) = TcpStream::connect_timeout(&addr, Duration::from_secs(1)) else {
        cx.say(&format!("event channel: cannot connect to {addr}"));
        return;
    };
    let _ = s.set_read_timeout(Some(Duration::from_secs(1)));
    cx.step("event channel connected");
    let (mut plain, mut tmp) = (Vec::new(), vec![0u8; 65536]);
    let (mut screen, mut audio) = modes;
    while !cx.stop.load(Ordering::Relaxed) {
        let n = match s.read(&mut tmp) {
            Ok(0) => return,
            Ok(n) => n,
            Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => continue,
            Err(_) => return,
        };
        match ch.open(&tmp[..n]) {
            Some(p) => plain.extend(p),
            None => {
                cx.err("event data does not decrypt");
                return;
            }
        }
        while let Some(m) = split_msg(&mut plain) {
            let v = bplist::decode(&m.body);
            let t = v.as_ref().and_then(|v| v.get("type")).and_then(Value::str).map(String::from);
            cx.r.lock().unwrap().events_got.push(t.clone());
            cx.step(&format!("event from the car: {} type {}", m.line, t.as_deref().unwrap_or("None")));
            let rep = format!("RTSP/1.0 200 OK\r\nCSeq: {}\r\nContent-Length: 0\r\n\r\n", m.h("cseq").unwrap_or(""));
            if s.write_all(&ch.seal(rep.as_bytes())).is_err() {
                return;
            }
            // --answer-modes (apclient -E): Take/Borrow -> the car (2), Untake/Unborrow -> the iPhone (1)
            if answer_modes && t.as_deref() == Some("changeModes") {
                let rs = v.as_ref().and_then(|v| v.get("params")).and_then(|p| p.get("resources")).and_then(Value::array).unwrap_or(&[]).to_vec();
                for r in rs {
                    let id = r.get("resourceID").and_then(Value::int).unwrap_or(0);
                    let tt = r.get("transferType").and_then(Value::int).unwrap_or(0);
                    let ent = match tt {
                        1 | 3 => 2,
                        2 | 4 => 1,
                        _ => 0,
                    };
                    cx.say(&format!("  changeModes: resource {id} transferType {tt}"));
                    if ent != 0 && id == 1 {
                        screen = ent;
                    }
                    if ent != 0 && id == 2 {
                        audio = ent;
                    }
                }
                cx.pending_modes.store(((screen as u32) << 8) | audio as u32, Ordering::Relaxed);
            }
        }
    }
}

/// Microphone RTP from the car, sealed with the Input key: count what opens.
fn mic_listener(cx: Arc<Ctx>, u: UdpSocket, key: [u8; 32]) {
    let _ = u.set_read_timeout(Some(Duration::from_millis(500)));
    let mut p = [0u8; 4096];
    while !cx.stop.load(Ordering::Relaxed) {
        let Ok((n, _)) = u.recv_from(&mut p) else { continue };
        let p = &p[..n];
        let got = if n >= 12 + 16 + 8 {
            let mut nonce = [0u8; 12];
            nonce[4..].copy_from_slice(&p[n - 8..]);
            open(&key, &nonce, &p[12..n - 8], &p[4..12])
        } else {
            None
        };
        let mut r = cx.r.lock().unwrap();
        match got {
            Some(plain) => {
                r.mic_got_sha256.push(sha256_hex(&plain));
                r.mic_plain.push(plain);
            }
            None => r.mic_bad += 1,
        }
    }
}

// ---------- H.264 file (Annex B) -> avcC + AVCC pictures, as apclient does ----------

struct H264 {
    avcc: Vec<u8>,
    pics: Vec<(Vec<u8>, bool)>,
}

fn load_h264(path: &str) -> Result<H264, String> {
    let b = std::fs::read(path).map_err(|e| format!("{path}: {e}"))?;
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= b.len() {
        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
            starts.push((if i > 0 && b[i - 1] == 0 { i - 1 } else { i }, i + 3));
            i += 3;
        } else {
            i += 1;
        }
    }
    let (mut sps, mut pps, mut pics) = (None, None, Vec::new());
    for (k, &(_, s)) in starts.iter().enumerate() {
        let e = starts.get(k + 1).map(|x| x.0).unwrap_or(b.len());
        let nal = &b[s..e];
        if nal.is_empty() {
            continue;
        }
        match nal[0] & 0x1f {
            7 if sps.is_none() => sps = Some(nal.to_vec()),
            8 if pps.is_none() => pps = Some(nal.to_vec()),
            t @ (1 | 5) => {
                let mut p = (nal.len() as u32).to_be_bytes().to_vec();
                p.extend_from_slice(nal);
                pics.push((p, t == 5));
            }
            _ => {}
        }
    }
    let (Some(sps), Some(pps)) = (sps, pps) else { return Err(format!("{path}: no SPS/PPS")) };
    if pics.is_empty() || sps.len() < 4 {
        return Err(format!("{path}: no pictures"));
    }
    let mut avcc = vec![1, sps[1], sps[2], sps[3], 0xff, 0xe1];
    avcc.extend_from_slice(&(sps.len() as u16).to_be_bytes());
    avcc.extend_from_slice(&sps);
    avcc.push(1);
    avcc.extend_from_slice(&(pps.len() as u16).to_be_bytes());
    avcc.extend_from_slice(&pps);
    Ok(H264 { avcc, pics })
}

/// 128-byte screen header: bodySize LE at 0, opcode at 4, time (ns) at 8; opcode 1 carries 800 x 480 as floats.
fn screen_header(op: u8, body_size: usize) -> [u8; 128] {
    let mut h = [0u8; 128];
    h[0..4].copy_from_slice(&(body_size as u32).to_le_bytes());
    h[4] = op;
    let ns = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as u64;
    h[8..16].copy_from_slice(&ns.to_le_bytes());
    if op == 1 {
        h[16..20].copy_from_slice(&800f32.to_le_bytes());
        h[20..24].copy_from_slice(&480f32.to_le_bytes());
    }
    h
}

fn first_bit(v: i64) -> i64 {
    v & v.wrapping_neg()
}

fn modes_changed(resources: &[(i64, i64)]) -> Value {
    let rs = resources.iter().map(|(id, e)| Value::dict(vec![("resourceID", Value::Int(*id)), ("entity", Value::Int(*e))])).collect();
    Value::dict(vec![("type", Value::s("modesChanged")), ("params", Value::dict(vec![("appStates", Value::Array(vec![])), ("resources", Value::Array(rs))]))])
}

// ---------- the session ----------

fn run(cx: &Arc<Ctx>, o: &Opts) -> Result<(), Fail> {
    let want = |s: &str| o.streams.iter().any(|x| x == s);
    let h264 = match &o.h264 {
        Some(p) => Some(load_h264(p).map_err(Fail::Check)?),
        None => None,
    };
    if let Some(h) = &h264 {
        cx.say(&format!("H.264: avcC {} bytes, {} pictures ({} IDR)", h.avcc.len(), h.pics.len(), h.pics.iter().filter(|p| p.1).count()));
    }
    let keyfile = format!("{}/.wireless-phone-key", o.state);
    let first = !std::path::Path::new(&keyfile).exists();
    if first && o.pair == "verify" {
        return Err(Fail::Check(format!("--pair verify but no stored key in {keyfile}")));
    }
    if first {
        std::fs::write(&keyfile, random::<32>()).map_err(|e| Fail::Check(format!("{keyfile}: {e}")))?;
    }
    let seed: [u8; 32] = need(std::fs::read(&keyfile).ok().and_then(|b| b.try_into().ok()), "key file is not 32 bytes")?;
    let ltsk = ed25519_dalek::SigningKey::from_bytes(&seed);
    let pid = b"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE";
    let addr = need((o.host.as_str(), o.port).to_socket_addrs().ok().and_then(|mut a| a.next()), "host does not resolve")?;
    let mut c = Control::connect(addr, o.timeout)?;
    let local_ip: IpAddr = c.s.local_addr()?.ip();
    let (st, r) = c.req(cx, "GET", "/info", b"", "", "")?;
    let carpk = need(bplist::decode(&r.body).and_then(|v| match v.get("pk") {
        Some(Value::Data(d)) => Some(d.clone()),
        _ => None,
    }), "plaintext /info has no pk")?;
    cx.step(&format!("plaintext /info: {st}, car key {}...", &bplist::hex(&carpk)[..16.min(carpk.len() * 2)]));
    let need_setup = match o.pair.as_str() {
        "setup" => true,
        "verify" => false,
        _ => first,
    };
    let shared = pair(cx, &mut c, o, &carpk, pid, &ltsk, need_setup)?;

    // /auth-setup: what CarPlay uses where AirPlay video would use FairPlay
    let ck = x25519_dalek::StaticSecret::from(random::<32>());
    let cpub = x25519_dalek::PublicKey::from(&ck).to_bytes();
    let (st, r) = c.req(cx, "POST", "/auth-setup", &[&[1u8][..], &cpub].concat(), OCTETS, "")?;
    if o.expect_refusal {
        check!(st != 200, "auth-setup answered {st} although wired CarPlay is present");
        cx.step(&format!("auth-setup refused with {st} (wired CarPlay present), as expected"));
        cx.r.lock().unwrap().refused = Some(st);
        return Ok(());
    }
    check!(st == 200, "auth-setup {st}");
    let b = &r.body;
    check!(b.len() >= 40, "auth-setup reply length");
    let spub: [u8; 32] = b[..32].try_into().unwrap();
    let cl = u32::from_be_bytes(b[32..36].try_into().unwrap()) as usize;
    check!(b.len() >= 40 + cl, "auth-setup reply length");
    let sl = u32::from_be_bytes(b[36 + cl..40 + cl].try_into().unwrap()) as usize;
    check!(b.len() == 40 + cl + sl, "auth-setup reply length");
    let sh = ck.diffie_hellman(&x25519_dalek::PublicKey::from(spub)).to_bytes();
    let sha1 = |p: &[&[u8]]| -> [u8; 20] {
        use sha1::Digest;
        let mut d = sha1::Sha1::new();
        for x in p {
            d.update(x);
        }
        d.finalize().into()
    };
    let mut sig = b[40 + cl..].to_vec();
    {
        use aes::cipher::{KeyIvInit, StreamCipher};
        let (k, iv) = (sha1(&[b"AES-KEY", &sh]), sha1(&[b"AES-IV", &sh]));
        ctr::Ctr128BE::<aes::Aes128>::new_from_slices(&k[..16], &iv[..16]).unwrap().apply_keystream(&mut sig);
    }
    if o.check_mock_signature {
        check!(sig.len() >= 20 && sig[..20] == sha1(&[&spub, &cpub]), "signature does not cover SHA1(server pub | client pub)");
    }
    cx.step(&format!("auth-setup: certificate {cl} bytes, signature {sl} bytes, decrypts"));

    // session SETUP (keys of the captured iOS 27 SETUP; values made up)
    let tu = UdpSocket::bind((local_ip, 0))?;
    let timing_port = tu.local_addr()?.port();
    {
        let cx = cx.clone();
        std::thread::spawn(move || ntp_responder(cx, tu));
    }
    let features = ["uiContext", "viewAreas", "cornerMasks", "focusTransfer", "h.264Level5.1", "mainBuffered", "altScreen", "enhancedSiri", "hevc", "vehicleStateProtocol", "sessionManagement", "videoPlayback", "logTransfer", "iAPChannel"];
    let sess = Value::dict(vec![
        ("name", Value::s("Fake iPhone")),
        ("model", Value::s("iPhone18,4")),
        ("osName", Value::s("iPhone OS")),
        ("osVersion", Value::s("27.0")),
        ("osBuildVersion", Value::s("24A5370h")),
        ("sourceVersion", Value::s("980.63.2")),
        ("deviceID", Value::s("AA:BB:CC:00:11:22")),
        ("macAddress", Value::s("AA:BB:CC:00:11:22")),
        ("sessionUUID", Value::s("0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")),
        ("sessionCorrelationUUID", Value::s("11111111-2222-3333-4444-555555555555")),
        ("timingPort", Value::Int(timing_port as i64)),
        ("keepAliveLowPower", Value::Bool(true)),
        ("statsCollectionEnabled", Value::Bool(false)),
        ("updateSessionRequest", Value::Bool(false)),
        ("internalBuild", Value::Bool(false)),
        ("diagnosticsAndUsage", Value::Bool(false)),
        ("features", Value::Array(features.iter().map(|f| Value::s(f)).collect())),
    ]);
    let uri = "rtsp://192.168.43.1/7438011939293845123";
    let (st, r) = c.plist(cx, "SETUP", uri, &sess)?;
    check!(st == 200, "session SETUP {st}");
    let rep = need(bplist::decode(&r.body), "session SETUP reply is not a plist")?;
    let mut keys = rep.keys();
    keys.sort();
    cx.r.lock().unwrap().setup_reply = Some(keys);
    cx.step(&format!("session SETUP reply {}", rep.brief()));
    let ep = need(rep.get("eventPort").and_then(Value::int), "no eventPort")? as u16;
    let base_modes = o.modes.unwrap_or((2, 2));
    {
        let (cx, sh, am) = (cx.clone(), shared.clone(), o.answer_modes);
        std::thread::spawn(move || event_channel(cx, SocketAddr::new(addr.ip(), ep), sh, am, base_modes));
    }

    let (_, r) = c.req(cx, "GET", "/info", b"", "", "")?;
    let info = need(bplist::decode(&r.body), "/info is not a plist")?;
    let mut ik = info.keys();
    ik.sort();
    let n_of = |k: &str| info.get(k).and_then(Value::array).map(|a| a.len()).unwrap_or(0);
    cx.r.lock().unwrap().info = Some(format!(
        "{{\"keys\": {}, \"displays\": {}, \"hid\": {}, \"features\": {}}}",
        jlist(&ik),
        n_of("displays"),
        n_of("hidDevices"),
        info.get("features").map(Value::json).unwrap_or_else(|| "null".into())
    ));
    check!(n_of("displays") > 0, "/info without displays (a real iPhone tears down: W 12 l.73)");
    cx.r.lock().unwrap().info_audio = Some(format!(
        "{{\"audioFormats\": {}, \"audioLatencies\": {}}}",
        info.get("audioFormats").map(Value::json).unwrap_or_else(|| "null".into()),
        info.get("audioLatencies").map(Value::json).unwrap_or_else(|| "null".into())
    ));
    let fmts: Vec<(i64, i64)> = info.get("audioFormats").and_then(Value::array).unwrap_or(&[]).iter().filter_map(|f| Some((f.get("type")?.int()?, f.get("audioOutputFormats").and_then(Value::int).unwrap_or(0)))).collect();
    let fmt_of = |t: i64| fmts.iter().find(|f| f.0 == t).map(|f| f.1).unwrap_or(0);
    cx.step(&format!("encrypted /info: {} bytes, audio types {:?}", r.body.len(), { let mut t: Vec<i64> = fmts.iter().map(|f| f.0).collect(); t.sort(); t }));

    let record = |c: &mut Control| -> Result<(), Fail> {
        let (st, _) = c.req(cx, "RECORD", uri, b"", "", "")?;
        check!(st == 200, "RECORD {st}");
        cx.step("RECORD 200");
        let res: Vec<(i64, i64)> = match o.modes {
            Some((s, a)) => vec![(1, s), (2, a)],
            None => vec![(1, 2)],
        };
        c.plist(cx, "POST", "/command", &modes_changed(&res))?;
        Ok(())
    };
    if !o.streams_before_record {
        record(&mut c)?;
    }

    // streams after RECORD, as captured: screen first, then audio (102 must be left out by the translator)
    let (scid_v, scid_a, scid_b, scid_m) = (1234567890123u64, 2234567890123u64, 3234567890123u64, 4234567890123u64);
    let mut screen = None;
    if want("screen") {
        let st110 = Value::dict(vec![("type", Value::Int(110)), ("streamConnectionID", Value::Int(scid_v as i64)), ("latencyMs", Value::Int(75)), ("uuid", Value::s("E5F7A68D-0000-4000-8000-00000000C330"))]);
        let (st, r) = c.plist(cx, "SETUP", uri, &Value::dict(vec![("streams", Value::Array(vec![st110]))]))?;
        check!(st == 200, "screen SETUP {st}");
        let rv = need(bplist::decode(&r.body), "screen SETUP reply is not a plist")?;
        let sv = need(rv.get("streams").and_then(Value::array).and_then(|a| a.first()).cloned(), "screen SETUP reply has no stream")?;
        cx.step(&format!("screen SETUP reply {}", sv.brief()));
        screen = Some(need(sv.get("dataPort").and_then(Value::int), "screen SETUP reply has no dataPort")? as u16);
    }
    if let Some(dir) = &o.audio_plan {
        audio_plan(cx, &mut c, uri, &shared, addr.ip(), local_ip, dir, o.garbage, o.rates2)?;
    }
    let mut aports: Vec<(i64, u16)> = Vec::new();
    let mut audio_types: Vec<i64> = Vec::new();
    if want("main") {
        audio_types.push(100);
    }
    if want("alt") {
        audio_types.push(101);
    }
    if !audio_types.is_empty() || want("media") {
        let mut list = Vec::new();
        if want("main") {
            let mic = UdpSocket::bind((local_ip, 0))?;
            let mp = mic.local_addr()?.port();
            let in_key = hkdf(&shared, &format!("DataStream-Salt{scid_a}"), "DataStream-Input-Encryption-Key");
            let cx2 = cx.clone();
            std::thread::spawn(move || mic_listener(cx2, mic, in_key));
            list.push(Value::dict(vec![
                ("type", Value::Int(100)),
                ("input", Value::Bool(true)),
                ("audioType", Value::s("speechRecognition")),
                ("dataPort", Value::Int(mp as i64)),
                ("audioLatencyMs", Value::Int(80)),
                ("supportsRTPPacketRedundancy", Value::Bool(true)),
                ("streamConnectionID", Value::Int(scid_a as i64)),
                ("audioFormat", Value::Int(first_bit(fmt_of(100)))),
            ]));
        }
        if want("alt") {
            list.push(Value::dict(vec![("type", Value::Int(101)), ("audioType", Value::s("default")), ("audioLatencyMs", Value::Int(80)), ("streamConnectionID", Value::Int(scid_b as i64)), ("audioFormat", Value::Int(first_bit(fmt_of(101))))]));
        }
        if want("media") {
            list.push(Value::dict(vec![
                ("type", Value::Int(102)),
                ("audioType", Value::s("media")),
                ("controlPort", Value::Int(53281)),
                ("spf", Value::Int(1024)),
                ("audioLatencyMs", Value::Int(1000)),
                ("streamConnectionID", Value::Int(scid_m as i64)),
                ("audioFormat", Value::Int(8388608)),
            ]));
        }
        let (st, r) = c.plist(cx, "SETUP", uri, &Value::dict(vec![("streams", Value::Array(list))]))?;
        check!(st == 200, "audio SETUP {st}");
        let rv = need(bplist::decode(&r.body), "audio SETUP reply is not a plist")?;
        let streams = rv.get("streams").cloned().unwrap_or(Value::Array(vec![]));
        let mut types: Vec<i64> = streams.array().unwrap_or(&[]).iter().filter_map(|s| s.get("type").and_then(Value::int)).collect();
        types.sort();
        for s in streams.array().unwrap_or(&[]) {
            if let (Some(t), Some(p)) = (s.get("type").and_then(Value::int), s.get("dataPort").and_then(Value::int)) {
                aports.push((t, p as u16));
            }
        }
        cx.r.lock().unwrap().streams_reply = Some(streams.clone());
        check!(types == audio_types, "audio SETUP reply types {types:?}");
        cx.step(&format!("audio SETUP reply {}", streams.brief()));
    }
    if o.streams_before_record {
        record(&mut c)?;
    }

    // screen
    let mut v = match screen {
        Some(p) => Some(TcpStream::connect_timeout(&SocketAddr::new(addr.ip(), p), Duration::from_secs(5))?),
        None => None,
    };
    if let Some(v) = v.as_mut() {
        let _ = v.set_write_timeout(Some(Duration::from_secs(15)));
    }
    let sa = hkdf(&shared, &format!("DataStream-Salt{scid_v}"), "DataStream-Output-Encryption-Key");
    let mut sn = 0u64;
    if let (Some(v), None) = (v.as_mut(), &h264) {
        let avcc = pattern("avcC", 40);
        v.write_all(&[&screen_header(1, avcc.len())[..], &avcc].concat())?;
    }
    let akeys: Vec<(i64, [u8; 32], u64)> = [(100i64, scid_a), (101, scid_b)].iter().filter(|(t, _)| audio_types.contains(t)).map(|(t, id)| (*t, hkdf(&shared, &format!("DataStream-Salt{id}"), "DataStream-Output-Encryption-Key"), 0u64)).collect();
    let mut akeys = akeys;
    let au = UdpSocket::bind((local_ip, 0))?;
    let mut last_feedback = Instant::now();
    let tick = Duration::from_secs_f64(1.0 / o.fps);
    let mut sent_avcc = 0;
    for i in 0..o.frames {
        if let Some(vs) = v.as_mut() {
            let plain = match &h264 {
                Some(h) => {
                    let (pic, idr) = &h.pics[i % h.pics.len()];
                    if *idr {
                        vs.write_all(&[&screen_header(1, h.avcc.len())[..], &h.avcc].concat())?;
                        sent_avcc += 1;
                    }
                    pic.clone()
                }
                None => pattern(&format!("frame{i}"), if i % 10 == 0 { 3000 } else { 200 + i }),
            };
            let h = screen_header(0, plain.len() + 16);
            vs.write_all(&[&h[..], &seal(&sa, &cnonce(sn), &plain, &h)].concat())?;
            sn += 1;
            if i < 30 {
                cx.say(&format!("screen frame #{} plaintext {} bytes, starts {}", i + 1, plain.len(), bplist::hex(&plain[..plain.len().min(24)])));
            }
            cx.r.lock().unwrap().screen_sent_sha256.push(sha256_hex(&plain));
            if i % 10 == 5 {
                let ka = pattern(&format!("ka{i}"), 16);
                vs.write_all(&[&screen_header(5, ka.len())[..], &ka].concat())?;
            }
        }
        for (t, key, seq) in akeys.iter_mut() {
            let payload = if o.silence { vec![0u8; 480] } else { pattern(&format!("pcm{t}-{seq}"), 480) };
            let mut hdr = vec![0x80, *t as u8];
            hdr.extend_from_slice(&(*seq as u16).to_be_bytes());
            hdr.extend_from_slice(&((*seq * 480) as u32).to_be_bytes());
            hdr.extend_from_slice(&0u32.to_be_bytes());
            let n8 = seq.to_le_bytes();
            let mut nonce = [0u8; 12];
            nonce[4..].copy_from_slice(&n8);
            let pkt = [&hdr[..], &seal(key, &nonce, &payload, &hdr[4..12]), &n8].concat();
            if let Some((_, p)) = aports.iter().find(|(x, _)| *x == *t) {
                let _ = au.send_to(&pkt, SocketAddr::new(addr.ip(), *p));
            }
            let mut r = cx.r.lock().unwrap();
            let k = t.to_string();
            match r.audio_sent_sha256.iter_mut().find(|(x, _)| *x == k) {
                Some(slot) => slot.1.push(sha256_hex(&payload)),
                None => r.audio_sent_sha256.push((k, vec![sha256_hex(&payload)])),
            }
            *seq += 1;
        }
        if last_feedback.elapsed() > Duration::from_secs(1) {
            c.req(cx, "POST", "/feedback", b"", "", "")?;
            last_feedback = Instant::now();
        }
        let pm = cx.pending_modes.swap(0, Ordering::Relaxed);
        if pm != 0 {
            let (s, a) = ((pm >> 8) as i64, (pm & 0xff) as i64);
            cx.say(&format!("modesChanged: screen -> {s}, main audio -> {a} (answer to the car's changeModes)"));
            c.plist(cx, "POST", "/command", &modes_changed(&[(1, s), (2, a)]))?;
        }
        std::thread::sleep(tick);
    }
    let counts: Vec<String> = akeys.iter().map(|(t, _, s)| format!("{s} ({t})")).collect();
    cx.step(&format!(
        "sent {} video frames ({}), opcode 1 and 5 frames, {} audio packets",
        if v.is_some() { o.frames } else { 0 },
        if h264.is_some() { format!("H.264, {sent_avcc} avcC") } else { "test patterns".into() },
        if counts.is_empty() { "no".into() } else { counts.join(" + ") }
    ));
    let t0 = Instant::now();
    loop {
        let done = {
            let r = cx.r.lock().unwrap();
            r.events_got.len() >= 2 && !r.mic_got_sha256.is_empty() && r.timing_answered >= 1
        };
        if done || t0.elapsed() > Duration::from_secs(6) {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if o.expect_drop {
        cx.step("waiting for the translator to drop the session (dongle unplugged / cable plugged in)");
        let t0 = Instant::now();
        while t0.elapsed() < Duration::from_secs(10) {
            c.req(cx, "POST", "/feedback", b"", "", "")?;
            std::thread::sleep(Duration::from_millis(300));
        }
        return Err(Fail::Check("the session was not dropped within 10 s".into()));
    }
    if o.teardown {
        let (st, _) = c.plist(cx, "TEARDOWN", uri, &Value::Dict(vec![]))?;
        cx.step(&format!("TEARDOWN {st}"));
    } else {
        cx.step("closing the connections without TEARDOWN (--no-teardown)");
        let _ = c.s.shutdown(std::net::Shutdown::Both);
    }
    if let Some(v) = v {
        let _ = v.shutdown(std::net::Shutdown::Both);
    }
    Ok(())
}

// ---------- --audio-plan: compressed audio as a wireless iPhone sends it ----------

/// `[u16 BE length][packet]...` (test/sim/audio/au.py)
fn read_au(path: &str) -> Result<Vec<Vec<u8>>, Fail> {
    let b = std::fs::read(path).map_err(|e| Fail::Check(format!("{path}: {e}")))?;
    let (mut v, mut i) = (Vec::new(), 0);
    while i + 2 <= b.len() {
        let n = u16::from_be_bytes([b[i], b[i + 1]]) as usize;
        check!(i + 2 + n <= b.len() && n > 0, "{path}: bad packet framing");
        v.push(b[i + 2..i + 2 + n].to_vec());
        i += 2 + n;
    }
    check!(!v.is_empty(), "{path}: no packets");
    Ok(v)
}

/// One audio stream towards the translator: RTP [hdr][ct][tag][nonce8 LE] (AAD hdr[4..12]) of `packets` in a loop,
/// `burst` at once and then one every `period`, until `stop`. Returns the packets sent.
#[allow(clippy::too_many_arguments)]
fn audio_sender(dest: SocketAddr, local_ip: IpAddr, key: [u8; 32], pt: u8, step: u32, packets: Vec<Vec<u8>>, period: Duration, burst: usize, garbage: bool, stop: Arc<AtomicBool>) -> std::thread::JoinHandle<u64> {
    std::thread::spawn(move || {
        let Ok(u) = UdpSocket::bind((local_ip, 0)) else { return 0 };
        let t0 = Instant::now();
        let mut n = 0u64;
        while !stop.load(Ordering::Relaxed) {
            let i = n as usize;
            let mut payload = packets[i % packets.len()].clone();
            if garbage && n % 7 == 6 {
                payload = pattern(&format!("garbage{n}"), payload.len());
            }
            let mut hdr = vec![0x80, pt];
            hdr.extend_from_slice(&(n as u16).to_be_bytes());
            hdr.extend_from_slice(&((n as u32).wrapping_mul(step)).to_be_bytes());
            hdr.extend_from_slice(&0u32.to_be_bytes());
            let n8 = n.to_le_bytes();
            let mut nonce = [0u8; 12];
            nonce[4..].copy_from_slice(&n8);
            let mut ct = seal(&key, &nonce, &payload, &hdr[4..12]);
            if garbage && n % 50 == 49 {
                ct[0] ^= 0xff;
            }
            let _ = u.send_to(&[&hdr[..], &ct, &n8].concat(), dest);
            n += 1;
            if n as usize > burst {
                let due = t0 + period * (n as u32 - burst as u32);
                let now = Instant::now();
                if due > now {
                    std::thread::sleep(due - now);
                }
            }
        }
        n
    })
}

fn port_of(v: &Value, ty: i64, key: &str) -> Option<u16> {
    v.get("streams")?.array()?.iter().find(|s| s.get("type").and_then(Value::int) == Some(ty))?.get(key)?.int().map(|p| p as u16)
}

#[allow(clippy::too_many_arguments)]
fn audio_plan(cx: &Arc<Ctx>, c: &mut Control, uri: &str, shared: &[u8], host: IpAddr, local_ip: IpAddr, dir: &str, garbage: bool, rates2: bool) -> Result<(), Fail> {
    // (media file, AAC-LC format bit, its rate; voice file, Opus format bit, samples per 20 ms)
    let (mfile, mbit, mrate, vfile, vbit, vspf) = if rates2 {
        ("tone-aaclc-44k-stereo.au", 0x400000i64, 44100u64, "voice-opus-24k-mono.au", 0x20000000i64, 480u32)
    } else {
        ("tone-aaclc-48k-stereo.au", 0x800000, 48000, "voice-opus-16k-mono.au", 0x10000000, 320)
    };
    let media = read_au(&format!("{dir}/{mfile}"))?;
    let voice = read_au(&format!("{dir}/{vfile}"))?;
    let alert = read_au(&format!("{dir}/alert-opus-48k-mono.au"))?;
    let (scid_a, scid_b, scid_m) = (2234567890123u64, 3234567890123u64, 4234567890123u64);
    let okey = |id: u64| hkdf(shared, &format!("DataStream-Salt{id}"), "DataStream-Output-Encryption-Key");
    let mut setups = Vec::new();
    let mut statuses = Vec::new();
    // 1. media
    let ctl = UdpSocket::bind((local_ip, 0))?;
    let m102 = Value::dict(vec![
        ("type", Value::Int(102)),
        ("audioType", Value::s("media")),
        ("controlPort", Value::Int(ctl.local_addr()?.port() as i64)),
        ("spf", Value::Int(1024)),
        ("audioLatencyMs", Value::Int(1000)),
        ("streamConnectionID", Value::Int(scid_m as i64)),
        ("audioFormat", Value::Int(mbit)),
    ]);
    let (st, r) = c.plist(cx, "SETUP", uri, &Value::dict(vec![("streams", Value::Array(vec![m102]))]))?;
    check!(st == 200, "media SETUP {st}");
    let rv = need(bplist::decode(&r.body), "media SETUP reply is not a plist")?;
    cx.step(&format!("media (102) SETUP reply {}", rv.brief()));
    setups.push(rv.json());
    let mdp = need(port_of(&rv, 102, "dataPort"), "media SETUP reply has no 102 dataPort")?;
    if let Some(cp) = port_of(&rv, 102, "controlPort") {
        // two RTCP-like packets (sender report shape), as the captured iPhone sent a few small control packets
        for i in 0..2u8 {
            let _ = ctl.send_to(&[0x80, 0xd4, 0x00, 0x04, i, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], SocketAddr::new(host, cp));
        }
    }
    let stop_m = Arc::new(AtomicBool::new(false));
    let hm = audio_sender(SocketAddr::new(host, mdp), local_ip, okey(scid_m), 96, 1024, media, Duration::from_nanos(1024 * 1_000_000_000 / mrate), 20, garbage, stop_m.clone());
    std::thread::sleep(Duration::from_secs(3));
    // 2. voice + microphone, alerts
    let mic = UdpSocket::bind((local_ip, 0))?;
    let mp = mic.local_addr()?.port();
    {
        let cx2 = cx.clone();
        let in_key = hkdf(shared, &format!("DataStream-Salt{scid_a}"), "DataStream-Input-Encryption-Key");
        std::thread::spawn(move || mic_listener(cx2, mic, in_key));
    }
    let v100 = Value::dict(vec![
        ("type", Value::Int(100)),
        ("input", Value::Bool(true)),
        ("audioType", Value::s("speechRecognition")),
        ("dataPort", Value::Int(mp as i64)),
        ("audioLatencyMs", Value::Int(80)),
        ("spf", Value::Int(vspf as i64)),
        ("supportsRTPPacketRedundancy", Value::Bool(true)),
        ("streamConnectionID", Value::Int(scid_a as i64)),
        ("audioFormat", Value::Int(vbit)),
    ]);
    let a101 = Value::dict(vec![("type", Value::Int(101)), ("audioType", Value::s("default")), ("audioLatencyMs", Value::Int(80)), ("spf", Value::Int(960)), ("streamConnectionID", Value::Int(scid_b as i64)), ("audioFormat", Value::Int(0x40000000))]);
    let (st, r) = c.plist(cx, "SETUP", uri, &Value::dict(vec![("streams", Value::Array(vec![v100, a101]))]))?;
    check!(st == 200, "voice SETUP {st}");
    let rv = need(bplist::decode(&r.body), "voice SETUP reply is not a plist")?;
    cx.step(&format!("voice (100 + 101) SETUP reply {}", rv.brief()));
    setups.push(rv.json());
    let vdp = need(port_of(&rv, 100, "dataPort"), "voice SETUP reply has no 100 dataPort")?;
    let adp = need(port_of(&rv, 101, "dataPort"), "voice SETUP reply has no 101 dataPort")?;
    let stop_v = Arc::new(AtomicBool::new(false));
    let hv = audio_sender(SocketAddr::new(host, vdp), local_ip, okey(scid_a), 100, vspf, voice, Duration::from_millis(20), 3, garbage, stop_v.clone());
    let ha = audio_sender(SocketAddr::new(host, adp), local_ip, okey(scid_b), 101, 960, alert, Duration::from_millis(20), 3, garbage, stop_v.clone());
    std::thread::sleep(Duration::from_millis(2500));
    stop_v.store(true, Ordering::Relaxed);
    let (nv, na) = (hv.join().unwrap_or(0), ha.join().unwrap_or(0));
    let td = |types: &[i64]| Value::dict(vec![("streams", Value::Array(types.iter().map(|t| Value::dict(vec![("type", Value::Int(*t))])).collect()))]);
    let (st, _) = c.plist(cx, "TEARDOWN", uri, &td(&[100, 101]))?;
    statuses.push(st);
    cx.step(&format!("TEARDOWN 100 + 101: {st} (sent {nv} voice, {na} alert packets)"));
    // 3. media alone again
    c.req(cx, "POST", "/feedback", b"", "", "")?;
    std::thread::sleep(Duration::from_secs(2));
    let (st, _) = c.req(cx, "FLUSH", uri, b"", "", "")?;
    cx.step(&format!("FLUSH: {st}"));
    std::thread::sleep(Duration::from_millis(300));
    stop_m.store(true, Ordering::Relaxed);
    let nm = hm.join().unwrap_or(0);
    let (st, _) = c.plist(cx, "TEARDOWN", uri, &td(&[102]))?;
    statuses.push(st);
    cx.step(&format!("TEARDOWN 102: {st} (sent {nm} media packets)"));
    std::thread::sleep(Duration::from_millis(700));
    let mut r = cx.r.lock().unwrap();
    r.audio_plan = Some(format!(
        "{{\"setups\": [{}], \"teardown_status\": [{}], \"sent\": {{\"102\": {nm}, \"100\": {nv}, \"101\": {na}}}, \"mic_packets\": {}, \"garbage\": {garbage}}}",
        setups.join(", "),
        statuses.iter().map(|s| s.to_string()).collect::<Vec<_>>().join(", "),
        r.mic_plain.len()
    ));
    Ok(())
}

fn main() {
    let o = match parse_opts() {
        Ok(o) => o,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(2);
        }
    };
    let cx = Arc::new(Ctx { r: Mutex::new(Report::default()), stop: AtomicBool::new(false), t0: Instant::now(), pending_modes: AtomicU32::new(0) });
    cx.say(&format!(
        "to {}:{}, {} frames at {} fps, streams {}, pairing {}{}{}{}",
        o.host,
        o.port,
        o.frames,
        o.fps,
        o.streams.join(","),
        o.pair,
        o.h264.as_deref().map(|p| format!(", H.264 {p}")).unwrap_or_default(),
        if o.streams_before_record { ", streams before RECORD" } else { "" },
        if o.teardown { "" } else { ", no TEARDOWN" }
    ));
    match run(&cx, &o) {
        Ok(()) => {}
        Err(Fail::Io(e)) => {
            cx.r.lock().unwrap().dropped = true;
            if o.expect_drop || o.expect_refusal {
                cx.step(&format!("connection dropped: {e}"));
            } else {
                cx.err(&format!("connection dropped: {e}"));
            }
        }
        Err(Fail::Check(e)) => cx.err(&format!("check failed: {e}")),
    }
    cx.stop.store(true, Ordering::Relaxed);
    std::thread::sleep(Duration::from_millis(600));
    let r = cx.r.lock().unwrap();
    if o.audio_plan.is_some() {
        let mut au = Vec::new();
        for p in &r.mic_plain {
            au.extend_from_slice(&(p.len() as u16).to_be_bytes());
            au.extend_from_slice(p);
        }
        let _ = std::fs::write(format!("{}.mic.au", o.out), au);
    }
    if let Err(e) = std::fs::write(&o.out, r.json()) {
        eprintln!("fake iPhone: cannot write {}: {e}", o.out);
        std::process::exit(1);
    }
    cx.say(&format!("result written to {}", o.out));
    std::process::exit(if r.errors.is_empty() { 0 } else { 1 });
}
