//! Stream SETUP and TEARDOWN for the `opus` audio preset (audio.rs, transcode.rs; docs/design/translator-design.md §4a).
//! The `pcm` and `pcm-typed` presets never come here: mod.rs keeps its plain relay for them.
//!
//! The radio has two audio streams, 100 (main, with the microphone) and 101 (alerts). A wireless iPhone has three:
//! 100 (voice: Siri, calls; Opus 16 or 24 kHz, with the microphone; or alerts, Opus 48 kHz), 101 (alerts, Opus 48 kHz)
//! and 102 (media, AAC-LC 44.1 or 48 kHz stereo). Every stream goes to the radio as PCM at the iPhone's own rate (the
//! radio's PCM twin, audio::radio_twin: no resampling anywhere). Mapping:
//! - iPhone 101 -> radio 101 (PCM, 48 kHz stereo);
//! - iPhone 100 -> radio 100 (PCM at the Opus rate; 48 kHz duplicated to stereo);
//! - iPhone 102 -> radio 100 as `media` PCM stereo at the AAC rate, while the iPhone has no 100 of its own up. When the
//!   iPhone sets up its 100 (Siri, a call), the radio's 100 is torn down and set up again for the voice; meanwhile
//!   media is decoded and dropped at the playback rate (the iPhone pauses or ducks it anyway). When the iPhone tears
//!   its 100 down, the radio's 100 is torn down and set up again for media.
use super::audio::{self, Codec, Format};
use super::media::{udp_phone, udp_radio};
use super::plist::{self, Value};
use super::rtsp::Msg;
use super::transcode::{self, Alive, MediaSpec, MicSpec, Sink, VoiceSpec};
use super::{keys, log, Conn, PLIST};
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Owner {
    Media,
    Voice,
}

/// Media (102) while it runs: where its PCM goes, and what the radio's 100 needs to carry it again.
pub struct MediaRun {
    pub alive: Arc<AtomicBool>,
    /// set by the iPhone's FLUSH: the play thread drops what it holds
    pub flush: Arc<AtomicBool>,
    pub sink: Sink,
    pub scid: u64,
    pub latency_ms: i64,
    /// the radio's PCM format bit for this media (its rate: 44.1 or 48 kHz stereo), again at each re-SETUP
    pub bit: i64,
}

#[derive(Default)]
pub struct AudioSess {
    /// Who holds the radio's stream 100 now (None: not set up).
    pub radio100: Option<Owner>,
    pub media: Option<MediaRun>,
    /// The iPhone's own 100 and 101.
    pub voice: Option<Arc<AtomicBool>>,
    pub alt: Option<Arc<AtomicBool>>,
}

fn stop(f: &mut Option<Arc<AtomicBool>>) {
    if let Some(a) = f.take() {
        a.store(false, Ordering::Relaxed);
    }
}

/// The radio's 100 entry for media PCM (`bit`: the PCM twin of the iPhone's AAC rate).
fn media_entry(scid: u64, latency_ms: i64, bit: i64) -> Value {
    Value::dict(vec![
        ("type", Value::Int(100)),
        ("audioType", Value::String("media".into())),
        ("audioFormat", Value::Int(bit)),
        ("audioLatencyMs", Value::Int(latency_ms)),
        ("streamConnectionID", Value::Int(scid as i64)),
    ])
}

enum Plan {
    Screen(std::net::TcpListener, u64),
    Voice { ty: i64, phone: UdpSocket, radio: UdpSocket, uplink: Option<SocketAddr>, scid: u64, fmt: Format, out_ch: usize, spf: usize },
    Media { data: UdpSocket, control: UdpSocket, scid: u64, fmt: Format, spf: u32, latency_ms: i64, radio: bool, bit: i64 },
}

impl Conn {
    /// (input, output) masks of the radio's stream 100 and the output mask of its 101, from its `/info`.
    fn radio_masks(&self) -> (i64, i64) {
        let v = self.sh.radio_info.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let of = |ty: i64| {
            v.as_ref()
                .and_then(|v| v.get("audioFormats"))
                .and_then(Value::array)
                .and_then(|l| l.iter().find(|e| e.get("type").and_then(Value::int) == Some(ty)).and_then(|e| e.get("audioOutputFormats")).and_then(Value::int))
        };
        (of(100).unwrap_or(0x8854), of(101).unwrap_or(0x8800))
    }

    /// One RTSP request of our own to the radio (SETUP or TEARDOWN of a stream nobody on the iPhone side asked for).
    fn radio_call(&mut self, method: &str, body: Value) -> Result<Value, String> {
        let s = self.session()?;
        let uri = if s.uri.is_empty() { "*".to_string() } else { s.uri.clone() };
        let req = Msg::request(method, &uri, vec![("Content-Type".into(), PLIST.into())], plist::encode(&body));
        let rep = s.link.call(req).map_err(|e| format!("radio: {e}"))?;
        log(&format!("[{}] radio -> {} (to our own {method})", self.id, rep.summary()));
        if rep.status() != 200 {
            return Err(format!("radio answered {method} with {}", rep.status()));
        }
        Ok(plist::decode(&rep.body).unwrap_or(Value::dict(vec![])))
    }

    fn radio_teardown(&mut self, types: &[i64]) {
        let list = types.iter().map(|t| Value::dict(vec![("type", Value::Int(*t))])).collect();
        if let Err(e) = self.radio_call("TEARDOWN", Value::dict(vec![("streams", Value::Array(list))])) {
            log(&format!("[{}] radio stream TEARDOWN {types:?}: {e}", self.id));
        }
    }

    /// Give the radio's 100 back to media (after voice ended), if media runs.
    fn media_takes_radio100(&mut self) {
        let Some((scid, lat, bit)) = self.sess.as_ref().and_then(|s| s.audio.media.as_ref()).map(|m| (m.scid, m.latency_ms, m.bit)) else { return };
        let id = self.id;
        match self.radio_call("SETUP", Value::dict(vec![("streams", Value::Array(vec![media_entry(scid, lat, bit)]))])) {
            Ok(rv) => {
                let dp = rv.get("streams").and_then(Value::array).and_then(|l| l.iter().find(|e| e.get("type").and_then(Value::int) == Some(100)).and_then(|e| e.get("dataPort")).and_then(Value::int));
                let Some(s) = self.sess.as_mut() else { return };
                match (dp, s.audio.media.as_ref()) {
                    (Some(dp), Some(m)) => {
                        let addr = SocketAddr::new(s.link.addr.ip(), dp as u16);
                        *m.sink.lock().unwrap_or_else(|e| e.into_inner()) = Some(addr);
                        s.audio.radio100 = Some(Owner::Media);
                        log(&format!("[{id}] audio: media back on the radio's stream 100 ({addr})"));
                    }
                    _ => log(&format!("[{id}] audio: the radio's media SETUP gave no dataPort; media stays silent")),
                }
            }
            Err(e) => log(&format!("[{id}] audio: media could not get the radio's stream 100 back: {e}")),
        }
    }

    /// Voice wants the radio's 100: take it from media (or an older voice) first.
    fn free_radio100(&mut self) {
        let Some(s) = self.sess.as_mut() else { return };
        let Some(owner) = s.audio.radio100.take() else { return };
        if let Some(m) = &s.audio.media {
            *m.sink.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
        if owner == Owner::Voice {
            stop(&mut s.audio.voice);
        }
        log(&format!("[{}] audio: the radio's stream 100 goes from {owner:?} to voice", self.id));
        self.radio_teardown(&[100]);
    }

    pub(super) fn setup_streams_opus(&mut self, m: &Msg, req: Value) -> Result<Msg, String> {
        let ikm = self.ikm.clone().ok_or("no pairing keys")?;
        let peer_ip = self.peer.ip();
        let id = self.id;
        let radio_ip = self.session()?.link.addr.ip();
        let (out100, out101) = self.radio_masks();
        let order = self.sh.cfg.audio.order;
        let e = |x: std::io::Error| x.to_string();
        let mut streams = req.get("streams").and_then(Value::array).cloned().unwrap_or_default();
        // voice before media: if both come in one request, voice gets the radio's 100
        streams.sort_by_key(|s| match s.get("type").and_then(Value::int) {
            Some(102) => 1,
            _ => 0,
        });
        let mut to_radio = Vec::new();
        let mut plans: Vec<(i64, Plan)> = Vec::new();
        let mut voice_here = false;
        for st in streams {
            let ty = st.get("type").and_then(Value::int).unwrap_or(-1);
            let scid = st.get("streamConnectionID").and_then(Value::int).unwrap_or(0) as u64;
            let fbit = st.get("audioFormat").and_then(Value::int).unwrap_or(0);
            let fmt = audio::format(fbit);
            let at = st.get("audioType").and_then(Value::str).unwrap_or("-").to_string();
            match (ty, fmt) {
                (110, _) => {
                    plans.push((ty, Plan::Screen(super::media::tcp_phone().map_err(e)?, scid)));
                    to_radio.push(st.clone());
                }
                (100 | 101, Some(f)) if f.codec == Codec::Opus => {
                    let mask = if ty == 100 { out100 } else { out101 };
                    let Some((bit, out_ch)) = audio::radio_twin(&f, mask) else {
                        log(&format!("[{id}] stream {ty} ({at}): Opus {} Hz has no PCM twin on the radio (mask 0x{mask:x}); left out", f.rate));
                        continue;
                    };
                    if ty == 100 {
                        self.free_radio100();
                        voice_here = true;
                    } else if let Some(s) = self.sess.as_mut() {
                        if s.audio.alt.is_some() {
                            stop(&mut s.audio.alt);
                            self.radio_teardown(&[101]);
                        }
                    }
                    let input = ty == 100 && st.get("input") == Some(&Value::Bool(true));
                    let uplink = if input { st.get("dataPort").and_then(Value::int).map(|p| SocketAddr::new(peer_ip, p as u16)) } else { None };
                    let (phone, radio) = (udp_phone().map_err(e)?, udp_radio(radio_ip).map_err(e)?);
                    let mut r = st.clone();
                    r.set("audioFormat", Value::Int(bit));
                    for k in ["controlPort", "spf", "supportsRTPPacketRedundancy"] {
                        r.remove(k);
                    }
                    if input {
                        r.set("dataPort", Value::Int(radio.local_addr().map_err(e)?.port() as i64));
                    } else {
                        r.remove("dataPort");
                    }
                    log(&format!("[{id}] stream {ty} ({at}): Opus {} Hz mono{} -> the radio's {ty} as PCM 0x{bit:x} ({} Hz, {out_ch} ch)", f.rate, if input { " + microphone" } else { "" }, f.rate));
                    to_radio.push(r);
                    let spf = st.get("spf").and_then(Value::int).unwrap_or(0).max(0) as usize;
                    plans.push((ty, Plan::Voice { ty, phone, radio, uplink, scid, fmt: f, out_ch, spf }));
                }
                (102, Some(f)) if f.codec == Codec::AacLc => {
                    // the radio's PCM at the AAC rate (44.1 kHz stereo 0x800, 48 kHz stereo 0x8000)
                    let Some((bit, _)) = audio::radio_twin(&f, out100) else {
                        log(&format!("[{id}] stream 102 (media): AAC-LC {} Hz has no PCM twin on the radio (mask 0x{out100:x}); left out", f.rate));
                        continue;
                    };
                    if let Some(s) = self.sess.as_mut() {
                        if let Some(old) = s.audio.media.take() {
                            old.alive.store(false, Ordering::Relaxed);
                        }
                    }
                    // the radio's own latency for its PCM, as a wired iPhone asks (apclient.c); the iPhone's 1000 ms is its buffer
                    let latency_ms = 50;
                    let voice_holds = voice_here || self.sess.as_ref().is_some_and(|s| s.audio.radio100 == Some(Owner::Voice));
                    let held = self.sess.as_ref().is_some_and(|s| s.audio.radio100 == Some(Owner::Media));
                    if held {
                        // an older media run held it: set up again for this one
                        self.radio_teardown(&[100]);
                        if let Some(s) = self.sess.as_mut() {
                            s.audio.radio100 = None;
                        }
                    }
                    if !voice_holds {
                        to_radio.push(media_entry(scid, latency_ms, bit));
                    }
                    let spf = st.get("spf").and_then(Value::int).filter(|v| (64..=4096).contains(v)).unwrap_or(1024) as u32;
                    log(&format!(
                        "[{id}] stream 102 (media): AAC-LC {} Hz {} ch, {spf} samples per packet -> {}",
                        f.rate,
                        f.channels,
                        if voice_holds { "held back while voice has the radio's stream 100".to_string() } else { format!("the radio's stream 100 as PCM 0x{bit:x} ({} Hz stereo)", f.rate) }
                    ));
                    plans.push((102, Plan::Media { data: udp_phone().map_err(e)?, control: udp_phone().map_err(e)?, scid, fmt: f, spf, latency_ms, radio: !voice_holds, bit }));
                }
                (100 | 101, Some(f)) if f.codec == Codec::Pcm => {
                    // the iPhone chose a `compatibility` PCM format: plain relay, as the pcm preset does
                    log(&format!("[{id}] stream {ty} ({at}): PCM 0x{fbit:x} chosen by the iPhone; relayed as is"));
                    if ty == 100 {
                        self.free_radio100();
                        voice_here = true;
                    }
                    let relay = super::media::AudioRelay::new(radio_ip, ty).map_err(e)?;
                    let input = st.get("input") == Some(&Value::Bool(true));
                    let uplink = if input { st.get("dataPort").and_then(Value::int).map(|p| SocketAddr::new(peer_ip, p as u16)) } else { None };
                    let mut r = st.clone();
                    if input {
                        r.set("dataPort", Value::Int(relay.radio_port() as i64));
                    } else {
                        r.remove("dataPort");
                    }
                    r.remove("controlPort");
                    to_radio.push(r);
                    plans.push((ty, Plan::Voice { ty: -1 - ty, phone: relay.phone_side, radio: relay.radio_side, uplink, scid, fmt: f, out_ch: f.channels, spf: 0 }));
                }
                _ => log(&format!("[{id}] stream type {ty} ({at}) format 0x{fbit:x} {fmt:?}: not handled by the opus preset; left out")),
            }
        }
        let rv = if to_radio.is_empty() {
            Value::dict(vec![("streams", Value::Array(vec![]))])
        } else {
            let mut out = req.clone();
            out.set("streams", Value::Array(to_radio));
            let rep = match self.forward(m, plist::encode(&out)) {
                Ok(r) => r,
                Err(e) => {
                    if voice_here {
                        self.media_takes_radio100();
                    }
                    return Err(e);
                }
            };
            if rep.status() != 200 {
                // the voice SETUP was refused: media (if any) gets the radio's 100 back, or it stays silent
                if voice_here {
                    log(&format!("[{id}] audio: the radio refused the stream SETUP ({}); media gets the radio's 100 back", rep.status()));
                    self.media_takes_radio100();
                }
                return Ok(rep);
            }
            let rv = plist::decode(&rep.body).ok_or("radio SETUP reply is not a plist")?;
            log(&format!("[{id}] radio stream SETUP reply: {}", rv.brief()));
            rv
        };
        let mut radio_streams: Vec<Option<Value>> = rv.get("streams").and_then(Value::array).cloned().unwrap_or_default().into_iter().map(Some).collect();
        let mut take = |ty: i64| radio_streams.iter_mut().find(|x| x.as_ref().and_then(|v| v.get("type")).and_then(Value::int) == Some(ty)).and_then(Option::take);
        let s = self.sess.as_mut().ok_or("session gone")?;
        let mut back = Vec::new();
        for (ty, plan) in plans {
            match plan {
                Plan::Screen(l, scid) => {
                    let Some(rs) = take(110) else { continue };
                    let Some(dp) = rs.get("dataPort").and_then(Value::int) else { continue };
                    let mut b = rs.clone();
                    b.remove("controlPort");
                    let (output, _) = keys::stream_keys(&ikm, scid);
                    b.set("dataPort", Value::Int(l.local_addr().map_err(e)?.port() as i64));
                    super::media::spawn_screen(l, SocketAddr::new(radio_ip, dp as u16), scid, output, s.stats.clone(), s.alive.clone());
                    back.push(b);
                }
                Plan::Voice { ty: vty, phone, radio, uplink, scid, fmt, out_ch, spf } => {
                    let Some(rs) = take(ty) else {
                        log(&format!("[{id}] the radio did not set up stream type {ty}"));
                        continue;
                    };
                    let Some(dp) = rs.get("dataPort").and_then(Value::int) else {
                        log(&format!("[{id}] radio stream {ty} has no dataPort"));
                        continue;
                    };
                    let radio_data = SocketAddr::new(radio_ip, dp as u16);
                    let flag = Arc::new(AtomicBool::new(true));
                    let alive = Alive { session: s.alive.clone(), stream: flag.clone() };
                    let mut b = rs.clone();
                    b.remove("controlPort");
                    b.set("dataPort", Value::Int(phone.local_addr().map_err(e)?.port() as i64));
                    if b.get("streamConnectionID").is_none() {
                        b.set("streamConnectionID", Value::Int(scid as i64));
                    }
                    let (output, input) = keys::stream_keys(&ikm, scid);
                    if vty < 0 {
                        // PCM relay (compatibility): a relay that stops with this stream
                        relay_pcm(phone, radio, radio_data, uplink, (output, input), s.stats.clone(), alive)?;
                    } else {
                        let mic = uplink.map(|u| (u, phone.try_clone(), radio.try_clone()));
                        transcode::spawn_voice_down(phone, radio, radio_data, output, VoiceSpec { ty, fmt, out_channels: out_ch, order, scid }, s.stats.clone(), alive.clone());
                        if let Some((u, Ok(p), Ok(r))) = mic {
                            let frame = transcode::mic_frame(fmt.rate);
                            if spf != 0 && spf != frame {
                                log(&format!("[{id}] stream 100: the iPhone gave spf {spf}; the microphone still sends 20 ms Opus frames ({frame} samples)"));
                            }
                            let ms = MicSpec { rate: fmt.rate, channels: 1, frame, bitrate: self.sh.cfg.audio.mic_bitrate, order };
                            transcode::spawn_mic(r, p, u, input, ms, s.stats.clone(), alive);
                        }
                    }
                    if ty == 100 {
                        stop(&mut s.audio.voice);
                        s.audio.voice = Some(flag);
                        s.audio.radio100 = Some(Owner::Voice);
                    } else {
                        stop(&mut s.audio.alt);
                        s.audio.alt = Some(flag);
                    }
                    back.push(b);
                }
                Plan::Media { data, control, scid, fmt, spf, latency_ms, radio, bit } => {
                    let sink: Sink = Arc::new(Mutex::new(None));
                    if radio {
                        match take(100).and_then(|rs| rs.get("dataPort").and_then(Value::int)) {
                            Some(dp) => {
                                *sink.lock().unwrap_or_else(|e| e.into_inner()) = Some(SocketAddr::new(radio_ip, dp as u16));
                                s.audio.radio100 = Some(Owner::Media);
                            }
                            None => log(&format!("[{id}] the radio did not set up stream 100 for media; media stays silent")),
                        }
                    }
                    let flag = Arc::new(AtomicBool::new(true));
                    let alive = Alive { session: s.alive.clone(), stream: flag.clone() };
                    let (output, _) = keys::stream_keys(&ikm, scid);
                    let b = Value::dict(vec![
                        ("type", Value::Int(102)),
                        ("dataPort", Value::Int(data.local_addr().map_err(e)?.port() as i64)),
                        ("controlPort", Value::Int(control.local_addr().map_err(e)?.port() as i64)),
                        ("streamConnectionID", Value::Int(scid as i64)),
                    ]);
                    let out = udp_radio(radio_ip).map_err(e)?;
                    let flush = Arc::new(AtomicBool::new(false));
                    let spec = MediaSpec { fmt, spf, order, prebuffer_ms: self.sh.cfg.audio.prebuffer_ms, scid, flush: flush.clone() };
                    transcode::spawn_media(data, control, out, sink.clone(), output, spec, s.stats.clone(), alive);
                    s.audio.media = Some(MediaRun { alive: flag, flush, sink, scid, latency_ms, bit });
                    back.push(b);
                }
            }
        }
        if voice_here && s.audio.radio100 != Some(Owner::Voice) {
            log(&format!("[{id}] audio: the radio did not set up stream 100 for voice; media gets it back"));
            self.media_takes_radio100();
        }
        let reply = Value::dict(vec![("streams", Value::Array(back))]);
        log(&format!("[{id}] stream SETUP reply to the iPhone: {}", reply.brief()));
        Ok(m.reply(200, "OK", Some(PLIST), plist::encode(&reply)))
    }

    /// The iPhone's FLUSH (pause, skip): media drops what it has queued, so old audio does not keep playing.
    pub(super) fn flush_media(&mut self) {
        if let Some(m) = self.sess.as_ref().and_then(|s| s.audio.media.as_ref()) {
            m.flush.store(true, Ordering::Relaxed);
            log(&format!("[{}] audio: FLUSH: queued media dropped", self.id));
        }
    }

    /// A TEARDOWN with a `streams` list (opus preset): 102 is ours, 100 gives the radio's 100 back to media.
    pub(super) fn teardown_streams_opus(&mut self, m: &Msg, types: Vec<i64>) -> Msg {
        let id = self.id;
        let mut to_radio = Vec::new();
        let mut media_back = false;
        if let Some(s) = self.sess.as_mut() {
            for ty in &types {
                match ty {
                    102 => {
                        if let Some(old) = s.audio.media.take() {
                            old.alive.store(false, Ordering::Relaxed);
                        }
                        if s.audio.radio100 == Some(Owner::Media) {
                            s.audio.radio100 = None;
                            to_radio.push(100);
                        }
                    }
                    100 => {
                        stop(&mut s.audio.voice);
                        if s.audio.radio100 == Some(Owner::Voice) {
                            s.audio.radio100 = None;
                            to_radio.push(100);
                            media_back = s.audio.media.is_some();
                        }
                    }
                    101 => {
                        stop(&mut s.audio.alt);
                        to_radio.push(101);
                    }
                    t => to_radio.push(*t),
                }
            }
        }
        to_radio.dedup();
        log(&format!("[{id}] TEARDOWN of streams {types:?}: to the radio as {to_radio:?}{}", if media_back { "; media then gets the radio's 100 back" } else { "" }));
        let rep = if to_radio.is_empty() {
            m.reply(200, "OK", None, Vec::new())
        } else {
            let list = to_radio.iter().map(|t| Value::dict(vec![("type", Value::Int(*t))])).collect();
            let (r, _) = self.relay(m, plist::encode(&Value::dict(vec![("streams", Value::Array(list))])));
            r
        };
        if media_back {
            self.media_takes_radio100();
        }
        rep
    }
}

/// The plain PCM relay for a `compatibility` stream, stopping with the stream (media.rs's AudioRelay stops only
/// with the session).
fn relay_pcm(phone: UdpSocket, radio: UdpSocket, radio_data: SocketAddr, uplink: Option<SocketAddr>, keys: ([u8; 32], [u8; 32]), stats: Arc<super::media::Stats>, alive: Alive) -> Result<(), String> {
    let flag = Arc::new(AtomicBool::new(true));
    {
        let (alive, flag) = (alive.clone(), flag.clone());
        std::thread::spawn(move || {
            while alive.on() {
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            flag.store(false, Ordering::Relaxed);
        });
    }
    super::media::AudioRelay { phone_side: phone, radio_side: radio, ty: 0 }.start(radio_data, uplink, keys, stats, flag).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_entry_is_pcm_stereo_media_at_the_aac_rate() {
        let e = media_entry(42, 50, 0x8000);
        assert_eq!(e.get("type").and_then(Value::int), Some(100));
        assert_eq!(e.get("audioFormat").and_then(Value::int), Some(0x8000));
        assert_eq!(media_entry(42, 50, 0x800).get("audioFormat").and_then(Value::int), Some(0x800), "44.1 kHz stereo for AAC-LC 44.1 kHz");
        assert_eq!(e.get("audioType").and_then(Value::str), Some("media"));
        assert_eq!(e.get("streamConnectionID").and_then(Value::int), Some(42));
        assert!(e.get("dataPort").is_none() && e.get("input").is_none());
    }
}
