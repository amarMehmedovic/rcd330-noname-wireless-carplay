//! The `opus` preset's audio paths (audio.rs; docs/design/translator-design.md §4a). Only used when that preset is on;
//! the `pcm` and `pcm-typed` presets keep media.rs's plain relay.
//!
//! - **102 media** (iPhone: AAC-LC 48 kHz stereo, RTP PT 96, 1024 samples per packet, buffered ~1 s ahead, plus an
//!   RTCP `controlPort`): received, put in timestamp order, decoded by FFmpeg's `aac_fixed` and **paced in real time**
//!   into the radio's stream **100** set up as PCM 48 kHz stereo `media` (the way a wired iPhone sends media). The
//!   radio's 100 is lent to voice while the iPhone has its own 100 up (audio_session.rs re-SETUPs it); meanwhile
//!   media is dropped at the playback rate without being decoded.
//! - **100 / 101 voice and alerts** (iPhone: Opus mono): decoded by libopus as they arrive and sent on at once as PCM
//!   (mono kept at 16 kHz; 48 kHz duplicated to stereo, the radio has no 48 kHz mono); a short gap in the sequence is
//!   filled by Opus's own concealment.
//! - **100 microphone**: the radio's PCM (big-endian) collected into frames of the iPhone's `spf` (20 ms if it gives
//!   none or an illegal one), encoded to Opus, sealed with the stream's input key, sent to the iPhone.
//! - Packets to the radio carry at most 1460 bytes of samples: the radio reads 1472-byte datagrams (research §9.4).
//! - Nothing here can end the session: a packet that does not decrypt or decode is counted and dropped (or replaced
//!   by silence of the same length, so the timing holds). Counts and times go to `Stats` (the `stat` lines).
use super::audio::{Format, Order};
use super::codec::{AacDecoder, OpusDecoder, OpusEncoder};
use super::keys::{open_audio, seal_audio, RTP_HEADER};
use super::log;
use super::media::{is_timeout, ns, phone_dest, Stats};
use std::collections::VecDeque;
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Largest RTP payload the radio reads whole (its receive buffer is 1472 bytes, minus the 12-byte header).
pub const MAX_PAYLOAD: usize = 1460;
const POLL: Duration = Duration::from_millis(500);
/// Media held at most this long (the iPhone sends about 1 s ahead).
const MEDIA_MAX_MS: u64 = 3000;

/// Both the session and this stream still run.
#[derive(Clone)]
pub struct Alive {
    pub session: Arc<AtomicBool>,
    pub stream: Arc<AtomicBool>,
}
impl Alive {
    pub fn on(&self) -> bool {
        self.session.load(Ordering::Relaxed) && self.stream.load(Ordering::Relaxed)
    }
}

/// i16 samples -> the bytes of the wire.
pub fn put_samples(out: &mut Vec<u8>, pcm: &[i16], order: Order) {
    out.reserve(pcm.len() * 2);
    for s in pcm {
        out.extend_from_slice(&if order == Order::Big { s.to_be_bytes() } else { s.to_le_bytes() });
    }
}

pub fn get_samples(b: &[u8], order: Order) -> Vec<i16> {
    b.chunks_exact(2).map(|c| if order == Order::Big { i16::from_be_bytes([c[0], c[1]]) } else { i16::from_le_bytes([c[0], c[1]]) }).collect()
}

/// Mono -> stereo by duplicating each sample.
pub fn to_stereo(mono: &[i16]) -> Vec<i16> {
    mono.iter().flat_map(|s| [*s, *s]).collect()
}

/// Our own RTP stream of PCM towards the radio: continuous sequence and timestamp (in sample frames).
pub struct PcmSender {
    pub pt: u8,
    pub seq: u16,
    pub ts: u32,
    pub ssrc: u32,
    pub order: Order,
    pub channels: usize,
    /// sample frames per packet: 352 at 44.1/48 kHz (the classic AirPlay packet), 20 ms below; always within MAX_PAYLOAD
    pub frames: usize,
}

impl PcmSender {
    pub fn new(pt: u8, channels: usize, rate: u32, order: Order, ssrc: u32) -> PcmSender {
        let want = if rate >= 44100 { 352 } else { (rate / 50) as usize };
        let frames = want.min(MAX_PAYLOAD / (2 * channels.max(1))).max(1);
        PcmSender { pt, seq: (ssrc >> 8) as u16, ts: ssrc.rotate_left(7), ssrc, order, channels: channels.max(1), frames }
    }

    /// One packet of at most `frames` sample frames (interleaved `pcm`).
    pub fn packet(&mut self, pcm: &[i16]) -> Vec<u8> {
        let n = pcm.len() / self.channels;
        let mut p = Vec::with_capacity(RTP_HEADER + pcm.len() * 2);
        p.extend_from_slice(&[0x80, self.pt & 0x7f]);
        p.extend_from_slice(&self.seq.to_be_bytes());
        p.extend_from_slice(&self.ts.to_be_bytes());
        p.extend_from_slice(&self.ssrc.to_be_bytes());
        put_samples(&mut p, pcm, self.order);
        self.seq = self.seq.wrapping_add(1);
        self.ts = self.ts.wrapping_add(n as u32);
        p
    }

    /// All of `pcm`, split into packets that fit.
    pub fn packets(&mut self, pcm: &[i16]) -> Vec<Vec<u8>> {
        let step = self.frames * self.channels;
        pcm.chunks(step).map(|c| self.packet(c)).collect()
    }
}

fn ssrc_for(scid: u64) -> u32 {
    (scid ^ (scid >> 32)) as u32 | 1
}

/// Time one codec call into the decoder or encoder counters.
fn timed<T>(st: &Stats, enc: bool, f: impl FnOnce() -> Result<T, i32>) -> Result<T, i32> {
    let t = Instant::now();
    let r = f();
    let d = ns(t.elapsed());
    let (n, bad, sum, max) = if enc { (&st.enc_pkts, &st.enc_bad, &st.enc_ns, &st.enc_max_ns) } else { (&st.dec_pkts, &st.dec_bad, &st.dec_ns, &st.dec_max_ns) };
    match &r {
        Ok(_) => {
            n.fetch_add(1, Ordering::Relaxed);
            sum.fetch_add(d, Ordering::Relaxed);
            max.fetch_max(d, Ordering::Relaxed);
        }
        Err(_) => {
            bad.fetch_add(1, Ordering::Relaxed);
        }
    }
    r
}

// ---------- 102 media: AAC-LC -> paced PCM ----------

/// Access units in timestamp order. Timestamps are extended past their 32-bit wrap.
pub struct Jitter {
    q: VecDeque<(i64, Vec<u8>)>,
    last: Option<(u32, i64)>,
}

impl Default for Jitter {
    fn default() -> Jitter {
        Jitter { q: VecDeque::new(), last: None }
    }
}

impl Jitter {
    pub fn extend(&mut self, ts: u32) -> i64 {
        let e = match self.last {
            None => ts as i64,
            Some((lt, le)) => le + ts.wrapping_sub(lt) as i32 as i64,
        };
        if self.last.map_or(true, |(_, le)| e > le) {
            self.last = Some((ts, e));
        }
        e
    }
    /// Insert in order (packets almost always come in order: searched from the back); a duplicate is dropped.
    /// Returns how many of the oldest were dropped to stay under `max_units`.
    pub fn push(&mut self, ts: u32, au: Vec<u8>, max_units: usize) -> usize {
        let e = self.extend(ts);
        let mut i = self.q.len();
        while i > 0 && self.q[i - 1].0 > e {
            i -= 1;
        }
        if i > 0 && self.q[i - 1].0 == e {
            return 0;
        }
        self.q.insert(i, (e, au));
        let mut dropped = 0;
        while self.q.len() > max_units {
            self.q.pop_front();
            dropped += 1;
        }
        dropped
    }
    pub fn len(&self) -> usize {
        self.q.len()
    }
    pub fn clear(&mut self) {
        self.q.clear();
    }
    /// The next unit to play at `want` (extended ts): Some(Some(au)) it is there; Some(None) it is missing but later
    /// ones are queued (play silence for it); None nothing queued. Units older than `want` are dropped (late).
    pub fn take(&mut self, want: i64) -> Option<Option<Vec<u8>>> {
        while let Some((e, _)) = self.q.front() {
            if *e < want {
                self.q.pop_front();
            } else {
                break;
            }
        }
        let (e, _) = self.q.front()?;
        if *e == want {
            return Some(self.q.pop_front().map(|x| x.1));
        }
        Some(None)
    }
    pub fn front_ts(&self) -> Option<i64> {
        self.q.front().map(|x| x.0)
    }
}

/// Where the media PCM goes now: the radio's stream-100 data port, or None while voice has the radio's 100.
pub type Sink = Arc<Mutex<Option<SocketAddr>>>;

pub struct MediaSpec {
    pub fmt: Format,
    /// RTP timestamp step per access unit (the SETUP's `spf`, 1024 for AAC-LC)
    pub spf: u32,
    pub order: Order,
    pub prebuffer_ms: u32,
    pub scid: u64,
    /// the iPhone's FLUSH: drop everything queued and buffer again
    pub flush: Arc<AtomicBool>,
}

/// 102: `data` (iPhone RTP) and `control` (RTCP) on the iPhone side; `radio_out` sends the PCM to `sink`.
pub fn spawn_media(data: UdpSocket, control: UdpSocket, radio_out: UdpSocket, sink: Sink, key: [u8; 32], spec: MediaSpec, stats: Arc<Stats>, alive: Alive) {
    let jitter = Arc::new(Mutex::new(Jitter::default()));
    let rate = spec.fmt.rate;
    let ch = spec.fmt.channels;
    let max_units = ((MEDIA_MAX_MS * rate as u64 / 1000) / spec.spf.max(1) as u64).max(8) as usize;
    stats.codec_active.store(true, Ordering::Relaxed);
    // receive: decrypt, queue
    {
        let (jitter, stats, alive) = (jitter.clone(), stats.clone(), alive.clone());
        std::thread::spawn(move || {
            let _ = data.set_read_timeout(Some(POLL));
            let mut b = [0u8; 4096];
            while alive.on() {
                match data.recv_from(&mut b) {
                    Ok((n, from)) => match open_audio(&key, &b[..n]) {
                        Some(plain) if plain.len() > RTP_HEADER => {
                            let k = stats.audio_down.fetch_add(1, Ordering::Relaxed) + 1;
                            if k == 1 {
                                log(&format!("audio 102: first media packet from {from}: {} bytes AAC, RTP PT {}", plain.len() - RTP_HEADER, plain[1] & 0x7f));
                            }
                            let ts = u32::from_be_bytes([plain[4], plain[5], plain[6], plain[7]]);
                            let dropped = jitter.lock().unwrap_or_else(|e| e.into_inner()).push(ts, plain[RTP_HEADER..].to_vec(), max_units);
                            if dropped > 0 {
                                stats.media_overflow.fetch_add(dropped as u64, Ordering::Relaxed);
                            }
                        }
                        _ => {
                            if stats.audio_bad.fetch_add(1, Ordering::Relaxed) == 0 {
                                log(&format!("audio 102: packet from {from} does NOT decrypt ({n} bytes), dropped"));
                            }
                        }
                    },
                    Err(e) if is_timeout(&e) => {}
                    Err(_) => break,
                }
            }
        });
    }
    // RTCP: the reference receiver binds the controlPort and drains it; so do we, counting and naming the first few
    {
        let (stats, alive) = (stats.clone(), alive.clone());
        std::thread::spawn(move || {
            let _ = control.set_read_timeout(Some(POLL));
            let mut b = [0u8; 2048];
            while alive.on() {
                match control.recv_from(&mut b) {
                    Ok((n, from)) => {
                        let k = stats.rtcp.fetch_add(1, Ordering::Relaxed) + 1;
                        if k <= 3 {
                            log(&format!("audio 102: RTCP packet #{k} from {from}: {n} bytes, type 0x{:02x} (counted, not answered)", if n > 1 { b[1] } else { 0 }));
                        }
                    }
                    Err(e) if is_timeout(&e) => {}
                    Err(_) => break,
                }
            }
        });
    }
    // play: decode just in time, real-time pacing from our own clock
    std::thread::spawn(move || {
        let Some(mut dec) = AacDecoder::new(rate, ch) else {
            return log(&format!("audio 102: the AAC decoder does not open for {rate} Hz, {ch} channel(s); media dropped"));
        };
        let mut out = PcmSender::new(100, ch, rate, spec.order, ssrc_for(spec.scid));
        let fpp = out.frames;
        let prebuffer = (spec.prebuffer_ms as u64 * rate as u64 / 1000 / spec.spf.max(1) as u64).max(1) as usize;
        let mut fifo: Vec<i16> = Vec::new();
        let mut next: Option<i64> = None;
        let mut playing: Option<(Instant, u64)> = None; // (start, frames sent since)
        let mut wait_since = Instant::now();
        let mut first_sent = false;
        let silence = vec![0i16; spec.spf as usize * ch];
        while alive.on() {
            if spec.flush.swap(false, Ordering::Relaxed) {
                let n = {
                    let mut j = jitter.lock().unwrap_or_else(|e| e.into_inner());
                    let n = j.len();
                    j.clear();
                    n
                };
                if n > 0 || !fifo.is_empty() {
                    log(&format!("audio 102: FLUSH: {n} queued units and {} decoded frames dropped", fifo.len() / ch));
                }
                fifo.clear();
                next = None;
                playing = None;
                wait_since = Instant::now();
            }
            let Some((start, sent)) = playing else {
                let queued = jitter.lock().unwrap_or_else(|e| e.into_inner()).len();
                if queued >= prebuffer || (queued > 0 && wait_since.elapsed() > Duration::from_millis(spec.prebuffer_ms as u64 * 3)) {
                    playing = Some((Instant::now(), 0));
                } else {
                    if queued == 0 {
                        wait_since = Instant::now();
                    }
                    std::thread::sleep(Duration::from_millis(5));
                }
                continue;
            };
            let due = (start.elapsed().as_nanos() as u64 * rate as u64 / 1_000_000_000).saturating_sub(sent);
            let mut sent_now = 0u64;
            let mut underrun = false;
            while due.saturating_sub(sent_now) >= fpp as u64 {
                while fifo.len() < fpp * ch {
                    let item = {
                        let mut j = jitter.lock().unwrap_or_else(|e| e.into_inner());
                        let want = match next {
                            Some(n) => n,
                            None => match j.front_ts() {
                                Some(f) => f,
                                None => break,
                            },
                        };
                        // a long hole (the iPhone skipped ahead): continue from what is queued
                        let want = match j.front_ts() {
                            Some(f) if f - want > rate as i64 => {
                                next = Some(f);
                                f
                            }
                            _ => want,
                        };
                        j.take(want).map(|x| (want, x))
                    };
                    match item {
                        None => break,
                        Some((want, Some(au))) => {
                            let at = fifo.len();
                            // while voice has the radio's 100 the media goes nowhere: skip the decoder (it is a
                            // fifth of a call's codec work) and keep only the timing
                            let muted = sink.lock().unwrap_or_else(|e| e.into_inner()).is_none();
                            if muted {
                                fifo.extend_from_slice(&silence);
                            } else {
                                match timed(&stats, false, || dec.decode(&au, &mut fifo)) {
                                    Ok(n) if n > 0 => {}
                                    _ => {
                                        fifo.truncate(at);
                                        fifo.extend_from_slice(&silence);
                                    }
                                }
                            }
                            next = Some(want + spec.spf as i64);
                        }
                        Some((want, None)) => {
                            stats.plc.fetch_add(1, Ordering::Relaxed);
                            fifo.extend_from_slice(&silence);
                            next = Some(want + spec.spf as i64);
                        }
                    }
                }
                if fifo.len() < fpp * ch {
                    underrun = true;
                    break;
                }
                let pcm: Vec<i16> = fifo.drain(..fpp * ch).collect();
                let pkt = out.packet(&pcm);
                let dest = *sink.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(d) = dest {
                    if radio_out.send_to(&pkt, d).is_ok() {
                        stats.pcm_out.fetch_add(1, Ordering::Relaxed);
                        if !first_sent {
                            first_sent = true;
                            log(&format!("audio 102: first PCM packet to the radio's stream 100 at {d}: {fpp} frames, {} bytes, {}-endian", pkt.len() - RTP_HEADER, if spec.order == Order::Big { "big" } else { "little" }));
                        }
                    }
                }
                sent_now += fpp as u64;
            }
            if underrun {
                // the iPhone paused or the Wi-Fi stalled: what is left goes out, then buffer again
                stats.underruns.fetch_add(1, Ordering::Relaxed);
                fifo.clear();
                next = None;
                playing = None;
                wait_since = Instant::now();
                continue;
            }
            playing = Some((start, sent + sent_now));
            std::thread::sleep(Duration::from_millis(4));
        }
    });
}

// ---------- 100 / 101: Opus -> PCM, as it comes ----------

pub struct VoiceSpec {
    pub ty: i64,
    pub fmt: Format,
    /// channels towards the radio (2 = the mono is duplicated)
    pub out_channels: usize,
    pub order: Order,
    pub scid: u64,
}

/// Opus from the iPhone on `phone_side` -> PCM to the radio's `radio_data` from `radio_side`.
pub fn spawn_voice_down(phone_side: UdpSocket, radio_side: UdpSocket, radio_data: SocketAddr, key: [u8; 32], spec: VoiceSpec, stats: Arc<Stats>, alive: Alive) {
    stats.codec_active.store(true, Ordering::Relaxed);
    std::thread::spawn(move || {
        let ty = spec.ty;
        let Some(mut dec) = OpusDecoder::new(spec.fmt.rate, spec.fmt.channels) else {
            return log(&format!("audio {ty}: the Opus decoder does not open for {} Hz; audio dropped", spec.fmt.rate));
        };
        let mut out = PcmSender::new(ty as u8, spec.out_channels, spec.fmt.rate, spec.order, ssrc_for(spec.scid));
        let _ = phone_side.set_read_timeout(Some(POLL));
        let mut b = [0u8; 4096];
        let mut last_seq: Option<u16> = None;
        let mut last_frames = (spec.fmt.rate / 50) as usize;
        let mut first = true;
        let mut pcm = Vec::new();
        // samples not yet sent: every packet to the radio has the same size (a 48 kHz Opus frame of 960 is not a
        // multiple of 352); the rest waits for the next Opus packet (at most 351 frames, 7 ms)
        let mut carry: Vec<i16> = Vec::new();
        let step = out.frames * spec.out_channels;
        while alive.on() {
            let (n, from) = match phone_side.recv_from(&mut b) {
                Ok(x) => x,
                Err(e) if is_timeout(&e) => continue,
                Err(_) => break,
            };
            let Some(plain) = open_audio(&key, &b[..n]) else {
                if stats.audio_bad.fetch_add(1, Ordering::Relaxed) == 0 {
                    log(&format!("audio {ty}: packet from {from} does NOT decrypt ({n} bytes), dropped"));
                }
                continue;
            };
            stats.audio_down.fetch_add(1, Ordering::Relaxed);
            let seq = u16::from_be_bytes([plain[2], plain[3]]);
            pcm.clear();
            if let Some(l) = last_seq {
                let gap = seq.wrapping_sub(l);
                if gap == 0 || gap > 0x8000 {
                    continue; // duplicate or late
                }
                // up to 5 lost packets: Opus conceals them
                for _ in 1..gap.min(6) {
                    stats.plc.fetch_add(1, Ordering::Relaxed);
                    let at = pcm.len();
                    if dec.decode(&[], &mut pcm).is_err() {
                        pcm.truncate(at);
                        pcm.resize(at + last_frames * spec.fmt.channels, 0);
                    }
                }
            }
            last_seq = Some(seq);
            let at = pcm.len();
            match timed(&stats, false, || dec.decode(&plain[RTP_HEADER..], &mut pcm)) {
                Ok(f) => last_frames = f.max(1),
                Err(_) => {
                    pcm.truncate(at);
                    pcm.resize(at + last_frames * spec.fmt.channels, 0);
                }
            }
            let samples = if spec.out_channels == 2 && spec.fmt.channels == 1 { to_stereo(&pcm) } else { std::mem::take(&mut pcm) };
            carry.extend_from_slice(&samples);
            let whole = carry.len() / step * step;
            for p in out.packets(&carry[..whole]) {
                if radio_side.send_to(&p, radio_data).is_ok() {
                    stats.pcm_out.fetch_add(1, Ordering::Relaxed);
                }
            }
            carry.drain(..whole);
            if first {
                first = false;
                log(&format!(
                    "audio {ty}: first Opus packet from {from} ({} bytes) -> {} frames of PCM {}/16/{} to the radio {radio_data}, {}-endian",
                    plain.len() - RTP_HEADER,
                    samples.len() / spec.out_channels,
                    spec.fmt.rate,
                    spec.out_channels,
                    if spec.order == Order::Big { "big" } else { "little" }
                ));
            }
            pcm = samples;
        }
    });
}

// ---------- 100 microphone: PCM -> Opus ----------

/// Samples per channel in one microphone Opus packet: always 20 ms. The iPhone rejects shorter packets: mofman's
/// Desay mod (public docs) saw every 5 ms microphone chunk refused ("decode error 'bada'") until it sent full 20 ms
/// Opus frames. The iPhone's own `spf` is only logged.
pub fn mic_frame(rate: u32) -> usize {
    (rate / 50) as usize
}

/// The radio's microphone PCM arrives in packets of any size; Opus gets only whole frames of `step` samples.
pub struct MicFramer {
    fifo: Vec<i16>,
    step: usize,
}

impl MicFramer {
    pub fn new(step: usize) -> MicFramer {
        MicFramer { fifo: Vec::new(), step: step.max(1) }
    }
    /// Add samples; returns every complete frame (the rest waits for the next packet). After a stall upstream
    /// only the newest second (50 frames) is kept.
    pub fn push(&mut self, samples: &[i16]) -> Vec<Vec<i16>> {
        self.fifo.extend_from_slice(samples);
        if self.fifo.len() > self.step * 50 {
            let cut = self.fifo.len() - self.step * 50;
            self.fifo.drain(..cut);
        }
        let mut out = Vec::new();
        while self.fifo.len() >= self.step {
            out.push(self.fifo.drain(..self.step).collect());
        }
        out
    }
}

pub struct MicSpec {
    pub rate: u32,
    pub channels: usize,
    /// samples per channel per Opus packet (mic_frame: 20 ms)
    pub frame: usize,
    pub bitrate: u32,
    pub order: Order,
}

/// The radio's microphone RTP on `radio_side` -> Opus, sealed with `input_key`, to the iPhone's `uplink` from `phone_side`.
pub fn spawn_mic(radio_side: UdpSocket, phone_side: UdpSocket, uplink: SocketAddr, input_key: [u8; 32], spec: MicSpec, stats: Arc<Stats>, alive: Alive) {
    stats.codec_active.store(true, Ordering::Relaxed);
    std::thread::spawn(move || {
        let Some(mut enc) = OpusEncoder::new(spec.rate, spec.channels, spec.bitrate) else {
            return log(&format!("audio 100: the Opus encoder does not open for {} Hz; no microphone", spec.rate));
        };
        let _ = radio_side.set_read_timeout(Some(POLL));
        let mut b = [0u8; 4096];
        let mut framer = MicFramer::new(spec.frame * spec.channels);
        let (mut seq, mut ts, mut counter) = (0u16, 0u32, 0u64);
        while alive.on() {
            let n = match radio_side.recv_from(&mut b) {
                Ok((n, _)) => n,
                Err(e) if is_timeout(&e) => continue,
                Err(_) => break,
            };
            if n <= RTP_HEADER {
                continue;
            }
            for frame in framer.push(&get_samples(&b[RTP_HEADER..n], spec.order)) {
                let Ok(pkt) = timed(&stats, true, || enc.encode(&frame)) else { continue };
                let mut rtp = vec![0x80, 100];
                rtp.extend_from_slice(&seq.to_be_bytes());
                rtp.extend_from_slice(&ts.to_be_bytes());
                rtp.extend_from_slice(&0u32.to_be_bytes());
                rtp.extend_from_slice(&pkt);
                match seal_audio(&input_key, &rtp, counter) {
                    Some(p) => {
                        if stats.audio_up.fetch_add(1, Ordering::Relaxed) == 0 {
                            log(&format!("audio 100: first microphone packet -> Opus {} bytes ({} samples at {} Hz) -> iPhone {uplink}", pkt.len(), spec.frame, spec.rate));
                        }
                        let _ = phone_side.send_to(&p, phone_dest(&phone_side, uplink));
                    }
                    None => {
                        stats.audio_seal_bad.fetch_add(1, Ordering::Relaxed);
                    }
                }
                counter += 1;
                seq = seq.wrapping_add(1);
                ts = ts.wrapping_add(spec.frame as u32);
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn samples_in_both_orders() {
        let mut v = Vec::new();
        put_samples(&mut v, &[0x0102, -2], Order::Big);
        assert_eq!(v, [0x01, 0x02, 0xff, 0xfe]);
        assert_eq!(get_samples(&v, Order::Big), [0x0102, -2]);
        v.clear();
        put_samples(&mut v, &[0x0102], Order::Little);
        assert_eq!(v, [0x02, 0x01]);
        assert_eq!(to_stereo(&[1, 2]), [1, 1, 2, 2]);
    }

    #[test]
    fn packets_fit_the_radio_and_count_frames() {
        let mut s = PcmSender::new(100, 2, 48000, Order::Big, 0x1234_5678);
        assert_eq!(s.frames, 352);
        let ts0 = s.ts;
        let seq0 = s.seq;
        let pk = s.packets(&vec![7i16; 1024 * 2]);
        assert_eq!(pk.len(), 3);
        assert!(pk.iter().all(|p| p.len() <= RTP_HEADER + MAX_PAYLOAD));
        assert_eq!(pk[0].len(), RTP_HEADER + 352 * 4);
        assert_eq!(&pk[0][..2], &[0x80, 100]);
        assert_eq!(u16::from_be_bytes([pk[2][2], pk[2][3]]), seq0.wrapping_add(2));
        assert_eq!(u32::from_be_bytes([pk[1][4], pk[1][5], pk[1][6], pk[1][7]]), ts0.wrapping_add(352));
        assert_eq!(s.ts, ts0.wrapping_add(1024));
        let v = PcmSender::new(100, 1, 16000, Order::Big, 1);
        assert_eq!(v.frames, 320, "20 ms at 16 kHz");
        let m = PcmSender::new(101, 2, 48000, Order::Big, 1);
        assert!(m.frames * 4 <= MAX_PAYLOAD);
    }

    /// Only whole 20 ms frames reach Opus, whatever size the radio's packets have (the Desay finding above).
    #[test]
    fn mic_frames_are_always_whole_20_ms() {
        assert_eq!(mic_frame(16000), 320);
        assert_eq!(mic_frame(24000), 480);
        assert_eq!(mic_frame(48000), 960);
        let mut f = MicFramer::new(mic_frame(16000));
        let mut frames = Vec::new();
        let mut next = 0i16;
        for chunk in [80usize, 80, 100, 7, 320, 640, 1, 33] {
            let s: Vec<i16> = (0..chunk).map(|_| {
                next = next.wrapping_add(1);
                next
            }).collect();
            frames.extend(f.push(&s));
        }
        assert_eq!(frames.len(), (80 + 80 + 100 + 7 + 320 + 640 + 1 + 33) / 320);
        assert!(frames.iter().all(|x| x.len() == 320));
        let all: Vec<i16> = frames.concat();
        assert!(all.iter().enumerate().all(|(i, v)| *v == i as i16 + 1), "in order, nothing lost or repeated");
        assert!(f.push(&[0; 5]).is_empty(), "a short rest waits");
    }

    #[test]
    fn jitter_orders_drops_late_and_marks_holes() {
        let mut j = Jitter::default();
        j.push(1024, vec![2], 100);
        j.push(0, vec![1], 100);
        j.push(3072, vec![4], 100);
        assert_eq!(j.push(1024, vec![9], 100), 0, "duplicate dropped");
        assert_eq!(j.len(), 3);
        assert_eq!(j.take(0), Some(Some(vec![1])));
        assert_eq!(j.take(1024), Some(Some(vec![2])));
        assert_eq!(j.take(2048), Some(None), "missing unit: play silence");
        assert_eq!(j.take(3072), Some(Some(vec![4])));
        assert_eq!(j.take(4096), None);
        // timestamps wrap past 2^32
        let mut w = Jitter::default();
        w.push(u32::MAX - 1023, vec![1], 100);
        w.push(0, vec![2], 100);
        let a = w.front_ts().unwrap();
        assert_eq!(w.take(a), Some(Some(vec![1])));
        assert_eq!(w.take(a + 1024), Some(Some(vec![2])));
        // overflow keeps the newest
        let mut o = Jitter::default();
        for i in 0..10u32 {
            o.push(i * 1024, vec![i as u8], 8);
        }
        assert_eq!((o.len(), o.front_ts()), (8, Some(2048)));
        // late units are dropped
        assert_eq!(o.take(5 * 1024), Some(Some(vec![5])));
    }
}
