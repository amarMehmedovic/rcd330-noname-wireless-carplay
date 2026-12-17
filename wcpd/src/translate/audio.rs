//! Audio presets (docs/research/audio-format-research.md §6 step 2, §9; docs/design/translator-design.md §5a).
//!
//! The SD card's `wcp-audio.txt` (or `WCP_AUDIO_FILE`, or the text of `WCP_AUDIO`) picks what the iPhone is offered:
//! - `pcm` (default): the radio's own `/info` audio lists, untouched; audio relayed as before. No decoder runs.
//! - `pcm-typed`: still PCM only, but the lists split per `audioType` as a wireless head unit's are; relay as before.
//! - `opus`: 100 voice in Opus 16 or 24 kHz, 100 and 101 alerts in Opus 48 kHz (all mono), 102 media in AAC-LC 44.1 or
//!   48 kHz stereo (W008: 24 kHz and 44.1 kHz added; mofman's iPhone chose Opus 24 kHz), plus PCM `compatibility`
//!   entries. A rate is offered only where the radio takes the same rate as PCM (its own /info masks), so nothing is
//!   ever resampled. The translator decodes to PCM for the radio and encodes the radio's microphone to Opus
//!   (transcode.rs). Needs the `codecs` build; without it the preset falls back to `pcm` with a note.
//! - `aac` (the captured head unit's AAC-ELD lists) is NOT offered: the microphone would need an AAC-ELD encoder,
//!   and the only open one is fdk-aac, whose licence does not fit this project (research §4).
//!
//! The file: first meaningful line = the preset (or `preset=NAME`), then optional `key=value` lines
//! (`pcm_order=big|little`, `prebuffer_ms=40..1000`, `mic_bitrate=8000..64000`); `#` comments, blank lines and
//! Windows line ends are fine; at most 4 KiB is read; anything not understood is reported and ignored, an unknown
//! preset falls back to `pcm`.
use super::plist::Value;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Preset {
    Pcm,
    PcmTyped,
    Opus,
}

pub const PRESETS: [&str; 3] = ["pcm", "pcm-typed", "opus"];

impl Preset {
    pub fn name(self) -> &'static str {
        match self {
            Preset::Pcm => "pcm",
            Preset::PcmTyped => "pcm-typed",
            Preset::Opus => "opus",
        }
    }
}

/// Byte order of the 16-bit PCM between the translator and the radio. The radio's receive path swaps every
/// sample from big-endian (`Swap16Mem` before the jitter buffer) and its microphone path swaps to big-endian before
/// `sendto`, so `Big` is what a wired iPhone sends (docs/research/audio-format-research.md §9.4). `Little` is a card switch
/// in case the car proves that wrong.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Order {
    Big,
    Little,
}

#[derive(Clone, Debug)]
pub struct AudioConfig {
    pub preset: Preset,
    pub order: Order,
    /// Media (102): decoded audio held back before the first packet goes to the radio.
    pub prebuffer_ms: u32,
    /// Microphone Opus bit rate.
    pub mic_bitrate: u32,
    /// Where the choice came from (for the log).
    pub from: String,
    pub notes: Vec<String>,
}

impl Default for AudioConfig {
    fn default() -> AudioConfig {
        AudioConfig { preset: Preset::Pcm, order: Order::Big, prebuffer_ms: 200, mic_bitrate: 24000, from: "default".into(), notes: Vec::new() }
    }
}

impl AudioConfig {
    /// A decoder or encoder runs for this preset.
    pub fn transcodes(&self) -> bool {
        self.preset == Preset::Opus
    }
    pub fn describe(&self) -> String {
        let mut s = format!("{} (from {})", self.preset.name(), self.from);
        if self.transcodes() {
            s.push_str(&format!(
                ": 102 AAC-LC 44.1/48k stereo and 100/101 Opus 16/24/48k decoded to PCM at the same rate ({}-endian) for the radio, microphone PCM encoded to Opus at {} bit/s, media prebuffer {} ms; {}",
                if self.order == Order::Big { "big" } else { "little" },
                self.mic_bitrate,
                self.prebuffer_ms,
                super::codec::versions()
            ));
        }
        s
    }
}

fn clip(s: &str) -> String {
    s.chars().take(40).collect()
}

pub fn parse(text: &str, notes: &mut Vec<String>) -> AudioConfig {
    let mut c = AudioConfig::default();
    let mut name: Option<String> = None;
    for raw in text.lines().take(50) {
        let l = raw.trim_matches(|ch: char| ch.is_whitespace() || ch == '\u{feff}');
        if l.is_empty() || l.starts_with('#') {
            continue;
        }
        let (k, v) = match l.split_once('=') {
            Some((k, v)) => (k.trim().to_ascii_lowercase(), v.trim().to_ascii_lowercase()),
            None => ("preset".to_string(), l.to_ascii_lowercase()),
        };
        let num = |lo: u32, hi: u32| v.parse::<u32>().ok().filter(|n| (lo..=hi).contains(n));
        match k.as_str() {
            "preset" if name.is_some() => notes.push(format!("second preset line ignored: {}", clip(l))),
            "preset" => name = Some(v),
            "pcm_order" => match v.as_str() {
                "big" => c.order = Order::Big,
                "little" => c.order = Order::Little,
                _ => notes.push(format!("bad value for pcm_order ignored: {:?} (big or little)", clip(&v))),
            },
            "prebuffer_ms" => match num(40, 1000) {
                Some(n) => c.prebuffer_ms = n,
                None => notes.push(format!("bad value for prebuffer_ms ignored: {:?} (40..1000)", clip(&v))),
            },
            "mic_bitrate" => match num(8000, 64000) {
                Some(n) => c.mic_bitrate = n,
                None => notes.push(format!("bad value for mic_bitrate ignored: {:?} (8000..64000)", clip(&v))),
            },
            _ => notes.push(format!("unknown setting {:?} ignored", clip(&k))),
        }
    }
    c.preset = match name.as_deref() {
        None | Some("pcm") => Preset::Pcm,
        Some("pcm-typed") => Preset::PcmTyped,
        Some("opus") => Preset::Opus,
        Some("aac") => {
            notes.push("the aac preset is not built (an AAC-ELD microphone encoder needs fdk-aac, which this project does not use); using pcm".into());
            Preset::Pcm
        }
        Some(n) => {
            notes.push(format!("unknown audio preset {:?}, using pcm (known: {})", clip(n), PRESETS.join(", ")));
            Preset::Pcm
        }
    };
    c
}

/// The preset from `WCP_AUDIO_FILE` (a file, at most 4 KiB read), else the text of `WCP_AUDIO`, else
/// `<WCP_CARD_DIR>/wcp-audio.txt` if that file exists (the SD card, which WCPTEST8's run.sh already names), else `pcm`.
/// `opus` without the decoders in this build falls back to `pcm`.
pub fn load(get: &dyn Fn(&str) -> Option<String>) -> AudioConfig {
    let mut notes = Vec::new();
    let read = |f: &str, notes: &mut Vec<String>| -> Option<String> {
        use std::io::Read;
        let mut b = Vec::new();
        match std::fs::File::open(f).and_then(|h| h.take(4096).read_to_end(&mut b)) {
            Ok(_) => Some(String::from_utf8_lossy(&b).into_owned()),
            Err(e) => {
                notes.push(format!("cannot read {f}: {e}"));
                None
            }
        }
    };
    let card = get("WCP_CARD_DIR").map(|d| format!("{}/wcp-audio.txt", d.trim_end_matches('/'))).filter(|f| std::path::Path::new(f).is_file());
    let (text, from) = if let Some(f) = get("WCP_AUDIO_FILE") {
        (read(&f, &mut notes), format!("file {f}"))
    } else if let Some(t) = get("WCP_AUDIO") {
        (Some(t), "WCP_AUDIO".into())
    } else if let Some(f) = card {
        (read(&f, &mut notes), format!("file {f}"))
    } else {
        (None, "default".into())
    };
    let mut c = match text {
        Some(t) => parse(&t, &mut notes),
        None => AudioConfig::default(),
    };
    c.from = from;
    if c.transcodes() && !super::codec::available() {
        notes.push(format!("the {} preset needs the decoders, which this wcpd was built without; using pcm", c.preset.name()));
        c.preset = Preset::Pcm;
    }
    c.notes = notes;
    c
}

// ---------- AirPlay audio format bits (openairplay airplay2-receiver `audio.py`; research §1.1) ----------

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Codec {
    Pcm,
    Alac,
    AacLc,
    AacEld,
    Opus,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Format {
    pub codec: Codec,
    pub rate: u32,
    pub channels: usize,
    pub bits: u8,
}

/// One format bit (a value with exactly one bit set) -> what it means.
pub fn format(value: i64) -> Option<Format> {
    if value <= 0 || value.count_ones() != 1 {
        return None;
    }
    let b = value.trailing_zeros();
    let f = |codec, rate, channels, bits| Some(Format { codec, rate, channels, bits });
    match b {
        2..=17 => {
            let i = (b - 2) / 2;
            let (rate, bits) = [(8000, 16), (16000, 16), (24000, 16), (32000, 16), (44100, 16), (44100, 24), (48000, 16), (48000, 24)][i as usize];
            f(Codec::Pcm, rate, if b % 2 == 0 { 1 } else { 2 }, bits)
        }
        18 => f(Codec::Alac, 44100, 2, 16),
        19 => f(Codec::Alac, 44100, 2, 24),
        20 => f(Codec::Alac, 48000, 2, 16),
        21 => f(Codec::Alac, 48000, 2, 24),
        22 => f(Codec::AacLc, 44100, 2, 0),
        23 => f(Codec::AacLc, 48000, 2, 0),
        24 => f(Codec::AacEld, 44100, 2, 0),
        25 => f(Codec::AacEld, 48000, 2, 0),
        26 => f(Codec::AacEld, 16000, 1, 0),
        27 => f(Codec::AacEld, 24000, 1, 0),
        28 => f(Codec::Opus, 16000, 1, 0),
        29 => f(Codec::Opus, 24000, 1, 0),
        30 => f(Codec::Opus, 48000, 1, 0),
        31 => f(Codec::AacEld, 44100, 1, 0),
        32 => f(Codec::AacEld, 48000, 1, 0),
        _ => None,
    }
}

/// The 16-bit PCM bit for a rate and channel count.
pub fn pcm_bit(rate: u32, channels: usize) -> Option<i64> {
    let i = [8000, 16000, 24000, 32000, 44100].iter().position(|r| *r == rate).map(|i| i as u32).or((rate == 48000).then_some(6))?;
    let b = 2 + 2 * i + if channels == 2 { 1 } else if channels == 1 { 0 } else { return None };
    Some(1 << b)
}

pub const OPUS_16K_MONO: i64 = 1 << 28;
pub const OPUS_24K_MONO: i64 = 1 << 29;
pub const OPUS_48K_MONO: i64 = 1 << 30;
pub const AAC_LC_44K_STEREO: i64 = 1 << 22;
pub const AAC_LC_48K_STEREO: i64 = 1 << 23;
/// The radio's PCM twins of the W008 additions: 24 kHz mono (Opus 24k) and 44.1 kHz stereo (AAC-LC 44.1k).
const PCM_24K_MONO: i64 = 1 << 6;
const PCM_44K_STEREO: i64 = 1 << 11;

/// What the translator sends the radio for a format the iPhone chose (opus preset): the PCM twin at the same rate,
/// mono duplicated to stereo where the radio has no mono at that rate (48 kHz). `out_mask` = the radio's output
/// mask for that stream type. Returns (radio format bit, output channels).
pub fn radio_twin(f: &Format, out_mask: i64) -> Option<(i64, usize)> {
    if f.codec == Codec::Pcm {
        return None;
    }
    for ch in [f.channels, 2] {
        if let Some(bit) = pcm_bit(f.rate, ch) {
            if out_mask & bit != 0 {
                return Some((bit, ch));
            }
        }
    }
    None
}

// ---------- /info ----------

/// (input mask, output mask) of the radio's own entry for a stream type (the first one without `audioType`, else the
/// first one), from what `/info` holds now.
fn radio_masks(v: &Value, ty: i64) -> (i64, i64) {
    let list = v.get("audioFormats").and_then(Value::array).cloned().unwrap_or_default();
    let of = |e: &Value| (e.get("audioInputFormats").and_then(Value::int).unwrap_or(0), e.get("audioOutputFormats").and_then(Value::int).unwrap_or(0));
    let mine: Vec<&Value> = list.iter().filter(|e| e.get("type").and_then(Value::int) == Some(ty)).collect();
    mine.iter().find(|e| e.get("audioType").is_none()).or(mine.first()).map(|e| of(e)).unwrap_or(match ty {
        100 => (0x54, 0x8854),
        101 => (0, 0x8800),
        _ => (0, 0),
    })
}

fn entry(ty: i64, at: &str, input: i64, output: i64) -> Value {
    let mut v = vec![("type", Value::Int(ty)), ("audioType", Value::String(at.into()))];
    if input != 0 {
        v.push(("audioInputFormats", Value::Int(input)));
    }
    v.push(("audioOutputFormats", Value::Int(output)));
    Value::dict(v)
}

fn latency(ty: i64, at: &str, sr: i64, ch: i64, input: Option<i64>, output: i64) -> Value {
    let mut v = vec![("type", Value::Int(ty)), ("audioType", Value::String(at.into())), ("sr", Value::Int(sr)), ("ss", Value::Int(16)), ("ch", Value::Int(ch))];
    if let Some(i) = input {
        v.push(("inputLatencyMicros", Value::Int(i)));
    }
    v.push(("outputLatencyMicros", Value::Int(output)));
    Value::dict(v)
}

/// The radio's own latency for (type, audioType, sr, ch), if it lists one: (input, output) µs.
fn radio_latency(v: &Value, ty: i64, at: &str, sr: i64, ch: i64) -> Option<(Option<i64>, i64)> {
    let list = v.get("audioLatencies").and_then(Value::array)?;
    let e = list.iter().find(|e| {
        e.get("type").and_then(Value::int) == Some(ty) && e.get("audioType").and_then(Value::str) == Some(at) && e.get("sr").and_then(Value::int) == Some(sr) && e.get("ch").and_then(Value::int) == Some(ch)
    })?;
    Some((e.get("inputLatencyMicros").and_then(Value::int), e.get("outputLatencyMicros").and_then(Value::int)?))
}

/// Changes the `/info` (already built from the radio's) for the preset. `pcm`: nothing at all.
pub fn apply_info(v: &mut Value, c: &AudioConfig) {
    let (in100, out100) = radio_masks(v, 100);
    let (_, out101) = radio_masks(v, 101);
    match c.preset {
        Preset::Pcm => {}
        Preset::PcmTyped => {
            // research §6 step 2, plus `media` on 100 (where a wired iPhone puts media, as PCM)
            let mut l = vec![entry(100, "compatibility", in100, out100)];
            for at in ["default", "telephony", "speechRecognition"] {
                l.push(entry(100, at, in100, out100));
            }
            l.push(entry(100, "alert", 0, out100));
            l.push(entry(100, "media", 0, out100 & 0xFC00));
            l.push(entry(101, "compatibility", 0, out101));
            l.push(entry(101, "default", 0, out101));
            v.set("audioFormats", Value::Array(l));
        }
        Preset::Opus => {
            // the captured wireless head unit's layout (research §2.3) with Opus in place of AAC-ELD: 100 and 101
            // share one base codec (Opus), 102 = AAC-LC media; PCM only under `compatibility` (not read by iOS)
            let or = |x: i64, fallback: i64| if x != 0 { x } else { fallback };
            // W008: Opus 24 kHz for voice where the radio takes 24 kHz mono PCM both ways (out and microphone in), and
            // AAC-LC 44.1 kHz for media where it takes 44.1 kHz stereo PCM out (the 5614 radio takes both)
            let v24 = if in100 & PCM_24K_MONO != 0 && out100 & PCM_24K_MONO != 0 { OPUS_24K_MONO } else { 0 };
            let m44 = if out100 & PCM_44K_STEREO != 0 { AAC_LC_44K_STEREO } else { 0 };
            let voice = OPUS_16K_MONO | v24;
            let l = vec![
                entry(100, "compatibility", or(in100 & 0x10, 0x10), or(out100 & 0x8010, 0x8010)),
                entry(101, "compatibility", 0, or(out101 & 0x8000, 0x8000)),
                entry(100, "alert", 0, OPUS_48K_MONO),
                entry(100, "default", voice, voice),
                entry(100, "telephony", voice, voice),
                entry(100, "speechRecognition", voice, voice),
                entry(101, "default", 0, OPUS_48K_MONO),
                entry(102, "media", 0, AAC_LC_48K_STEREO | m44),
            ];
            // latencies: the radio's own list stays; the compressed formats get the radio's PCM twin's latency plus
            // one Opus frame each way (20 ms) or the media prebuffer
            let mut lat = v.get("audioLatencies").and_then(Value::array).cloned().unwrap_or_default();
            let add = 20_000;
            for at in ["default", "telephony", "speechRecognition"] {
                let (i, o) = radio_latency(v, 100, at, 16000, 1).or(radio_latency(v, 100, "telephony", 16000, 1)).unwrap_or((Some(135_000), 88_000));
                lat.push(latency(100, at, 16000, 1, Some(i.unwrap_or(135_000) + add), o + add));
                if v24 != 0 {
                    // the radio's own 24 kHz value if it lists one, else its 16 kHz one
                    let (i, o) = radio_latency(v, 100, at, 24000, 1).unwrap_or((Some(i.unwrap_or(135_000)), o));
                    lat.push(latency(100, at, 24000, 1, Some(i.unwrap_or(135_000) + add), o + add));
                }
            }
            let o48 = radio_latency(v, 100, "alert", 48000, 2).map(|x| x.1).unwrap_or(29_000);
            lat.push(latency(100, "alert", 48000, 1, None, o48 + add));
            lat.push(latency(101, "default", 48000, 1, None, o48 + add));
            let om = radio_latency(v, 100, "media", 48000, 2).map(|x| x.1).unwrap_or(29_000);
            lat.push(latency(102, "media", 48000, 2, None, om + c.prebuffer_ms as i64 * 1000));
            if m44 != 0 {
                let om = radio_latency(v, 100, "media", 44100, 2).map(|x| x.1).unwrap_or(om);
                lat.push(latency(102, "media", 44100, 2, None, om + c.prebuffer_ms as i64 * 1000));
            }
            v.set("audioFormats", Value::Array(l));
            v.set("audioLatencies", Value::Array(lat));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::translate::info;
    use crate::translate::plist::encode;

    #[test]
    fn parses_presets_and_settings() {
        let mut n = Vec::new();
        assert_eq!(parse("", &mut n).preset, Preset::Pcm);
        assert_eq!(parse("\u{feff}# test\r\n\r\nOPUS\r\n", &mut n).preset, Preset::Opus);
        assert_eq!(parse("preset=pcm-typed", &mut n).preset, Preset::PcmTyped);
        assert!(n.is_empty(), "{n:?}");
        let c = parse("opus\npcm_order=little\nprebuffer_ms=300\nmic_bitrate=16000\n", &mut n);
        assert_eq!((c.preset, c.order, c.prebuffer_ms, c.mic_bitrate), (Preset::Opus, Order::Little, 300, 16000));
        assert!(n.is_empty(), "{n:?}");
        let c = parse("opus\npcm_order=sideways\nprebuffer_ms=5\nmic_bitrate=x\nvolume=11\npcm\n", &mut n);
        assert_eq!((c.preset, c.order, c.prebuffer_ms, c.mic_bitrate), (Preset::Opus, Order::Big, 200, 24000));
        assert_eq!(n.len(), 5, "{n:?}");
        n.clear();
        assert_eq!(parse("aac", &mut n).preset, Preset::Pcm);
        assert!(n[0].contains("fdk-aac"), "{n:?}");
        n.clear();
        assert_eq!(parse("flac-lossless-ultra", &mut n).preset, Preset::Pcm);
        assert!(n[0].contains("unknown audio preset"), "{n:?}");
    }

    #[test]
    fn loads_file_text_or_card_and_falls_back() {
        let dir = std::env::temp_dir().join(format!("wcp-audio-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let card = dir.to_str().unwrap().to_string();
        let get = |m: Vec<(&'static str, String)>| move |k: &str| m.iter().find(|(x, _)| *x == k).map(|(_, v)| v.clone());
        assert_eq!(load(&get(vec![])).from, "default");
        assert_eq!(load(&get(vec![("WCP_CARD_DIR", card.clone())])).from, "default", "no file on the card: default");
        std::fs::write(dir.join("wcp-audio.txt"), "pcm-typed\n").unwrap();
        let c = load(&get(vec![("WCP_CARD_DIR", card.clone())]));
        assert_eq!((c.preset, c.from.contains("wcp-audio.txt")), (Preset::PcmTyped, true));
        let c = load(&get(vec![("WCP_CARD_DIR", card.clone()), ("WCP_AUDIO", "pcm".into())]));
        assert_eq!(c.preset, Preset::Pcm, "WCP_AUDIO wins over the card");
        std::fs::write(dir.join("big.txt"), format!("{}\nopus\n", "#".repeat(5000))).unwrap();
        let c = load(&get(vec![("WCP_AUDIO_FILE", dir.join("big.txt").to_str().unwrap().into())]));
        assert_eq!(c.preset, Preset::Pcm, "only 4 KiB are read: the preset line after them is never seen");
        let c = load(&get(vec![("WCP_AUDIO_FILE", "/nonexistent/x".into())]));
        assert!(c.preset == Preset::Pcm && c.notes[0].contains("cannot read"));
        let c = load(&get(vec![("WCP_AUDIO", "opus".into())]));
        assert_eq!(c.preset == Preset::Opus, crate::translate::codec::available(), "{:?}", c.notes);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn format_bits() {
        assert_eq!(format(0x10), Some(Format { codec: Codec::Pcm, rate: 16000, channels: 1, bits: 16 }));
        assert_eq!(format(0x8000), Some(Format { codec: Codec::Pcm, rate: 48000, channels: 2, bits: 16 }));
        assert_eq!(format(0x800).map(|f| (f.rate, f.channels)), Some((44100, 2)));
        assert_eq!(format(AAC_LC_48K_STEREO).map(|f| (f.codec, f.rate, f.channels)), Some((Codec::AacLc, 48000, 2)));
        assert_eq!(format(0x4000000).map(|f| (f.codec, f.rate, f.channels)), Some((Codec::AacEld, 16000, 1)));
        assert_eq!(format(OPUS_16K_MONO).map(|f| (f.codec, f.rate)), Some((Codec::Opus, 16000)));
        assert_eq!(format(OPUS_48K_MONO).map(|f| (f.codec, f.rate)), Some((Codec::Opus, 48000)));
        assert_eq!(format(0x18), None, "two bits");
        assert_eq!(format(0), None);
        for b in 2..=17 {
            let f = format(1 << b).unwrap();
            if f.bits == 16 {
                assert_eq!(pcm_bit(f.rate, f.channels), Some(1 << b));
            }
        }
        // the radio's masks: 100 out 0x8854, 101 out 0x8800
        let o16 = format(OPUS_16K_MONO).unwrap();
        assert_eq!(radio_twin(&o16, 0x8854), Some((0x10, 1)));
        let o48 = format(OPUS_48K_MONO).unwrap();
        assert_eq!(radio_twin(&o48, 0x8854), Some((0x8000, 2)), "no 48 kHz mono on the radio: duplicated to stereo");
        assert_eq!(radio_twin(&o48, 0x8800), Some((0x8000, 2)));
        assert_eq!(radio_twin(&format(AAC_LC_48K_STEREO).unwrap(), 0x8854), Some((0x8000, 2)));
        assert_eq!(radio_twin(&format(0x10).unwrap(), 0x8854), None, "PCM is relayed, not transcoded");
    }

    fn radio_like() -> Value {
        // the emulator's radio /info audio part (phase3 run 11), shortened
        let mut v = info::radio_fallback();
        let l = |at: &str, sr: i64, ch: i64, i: Option<i64>, o: i64| latency(100, at, sr, ch, i, o);
        v.set("audioLatencies", Value::Array(vec![
            Value::dict(vec![("inputLatencyMicros", Value::Int(20000)), ("outputLatencyMicros", Value::Int(20000))]),
            l("telephony", 16000, 1, Some(135000), 88000),
            l("media", 48000, 2, None, 29000),
            l("alert", 48000, 2, None, 29000),
        ]));
        v
    }

    #[test]
    fn pcm_leaves_info_byte_for_byte() {
        let before = radio_like();
        let mut after = before.clone();
        apply_info(&mut after, &AudioConfig::default());
        assert_eq!(encode(&after), encode(&before));
    }

    #[test]
    fn pcm_typed_info() {
        let mut v = radio_like();
        let lat = encode(v.get("audioLatencies").unwrap());
        apply_info(&mut v, &AudioConfig { preset: Preset::PcmTyped, ..Default::default() });
        let l = v.get("audioFormats").unwrap().array().unwrap();
        let k: Vec<(i64, &str, i64, i64)> = l.iter().map(|e| (e.get("type").unwrap().int().unwrap(), e.get("audioType").unwrap().str().unwrap(), e.get("audioInputFormats").and_then(Value::int).unwrap_or(0), e.get("audioOutputFormats").unwrap().int().unwrap())).collect();
        assert_eq!(k, vec![
            (100, "compatibility", 0x54, 0x8854),
            (100, "default", 0x54, 0x8854),
            (100, "telephony", 0x54, 0x8854),
            (100, "speechRecognition", 0x54, 0x8854),
            (100, "alert", 0, 0x8854),
            (100, "media", 0, 0x8800),
            (101, "compatibility", 0, 0x8800),
            (101, "default", 0, 0x8800),
        ]);
        assert_eq!(encode(v.get("audioLatencies").unwrap()), lat, "latencies unchanged");
    }

    #[test]
    fn opus_info() {
        let mut v = radio_like();
        apply_info(&mut v, &AudioConfig { preset: Preset::Opus, ..Default::default() });
        let l = v.get("audioFormats").unwrap().array().unwrap();
        let find = |ty: i64, at: &str| l.iter().find(|e| e.get("type").unwrap().int() == Some(ty) && e.get("audioType").unwrap().str() == Some(at)).unwrap();
        assert_eq!(l.len(), 8);
        for at in ["default", "telephony", "speechRecognition"] {
            let e = find(100, at);
            let both = OPUS_16K_MONO | OPUS_24K_MONO;
            assert_eq!((e.get("audioInputFormats").unwrap().int(), e.get("audioOutputFormats").unwrap().int()), (Some(both), Some(both)), "Opus 16 and 24 kHz (W008)");
        }
        assert_eq!(find(100, "alert").get("audioOutputFormats").unwrap().int(), Some(OPUS_48K_MONO));
        assert!(find(100, "alert").get("audioInputFormats").is_none());
        assert_eq!(find(101, "default").get("audioOutputFormats").unwrap().int(), Some(OPUS_48K_MONO));
        assert_eq!(find(102, "media").get("audioOutputFormats").unwrap().int(), Some(AAC_LC_48K_STEREO | AAC_LC_44K_STEREO), "AAC-LC 44.1 and 48 kHz (W008)");
        assert_eq!(find(100, "compatibility").get("audioOutputFormats").unwrap().int(), Some(0x8010));
        assert_eq!(find(101, "compatibility").get("audioOutputFormats").unwrap().int(), Some(0x8000));
        // every non-compatibility entry of 100 and 101 shares one base codec (Opus): research §2.2, legacy doc 40 §2d
        for e in l.iter().filter(|e| e.get("audioType").unwrap().str() != Some("compatibility") && e.get("type").unwrap().int() != Some(102)) {
            let m = e.get("audioOutputFormats").unwrap().int().unwrap();
            assert!((0..63).filter(|b| m & (1i64 << b) != 0).all(|b| format(1 << b).unwrap().codec == Codec::Opus), "{m:x}");
        }
        // every offered compressed rate has its PCM twin on the radio (no resampling): Opus 24k -> 24 kHz mono both
        // ways, AAC-LC 44.1k -> 44.1 kHz stereo
        assert_eq!(radio_twin(&format(OPUS_24K_MONO).unwrap(), 0x8854), Some((0x40, 1)));
        assert_eq!(radio_twin(&format(AAC_LC_44K_STEREO).unwrap(), 0x8854), Some((0x800, 2)));
        assert_eq!(0x54 & 0x40, 0x40, "the radio's microphone takes 24 kHz mono");
        let lat = v.get("audioLatencies").unwrap().array().unwrap();
        let i = |e: &Value, k: &str| e.get(k).and_then(Value::int);
        assert_eq!(lat.len(), 4 + 6 + 4, "the radio's own entries stay, six added, four more for 24 kHz and 44.1 kHz");
        assert!(lat.iter().any(|e| i(e, "type") == Some(102) && i(e, "sr") == Some(44100)));
        assert_eq!(lat.iter().filter(|e| i(e, "sr") == Some(24000)).count(), 3);
        let tel = lat.iter().find(|e| i(e, "type") == Some(100) && e.get("audioType").and_then(Value::str) == Some("telephony") && i(e, "sr") == Some(16000) && i(e, "ch") == Some(1) && i(e, "outputLatencyMicros") != Some(88000)).unwrap();
        assert_eq!((tel.get("inputLatencyMicros").unwrap().int(), tel.get("outputLatencyMicros").unwrap().int()), (Some(155000), Some(108000)));
        let media = lat.iter().find(|e| i(e, "type") == Some(102)).unwrap();
        assert_eq!(media.get("outputLatencyMicros").unwrap().int(), Some(29000 + 200_000));
    }

    #[test]
    fn opus_info_offers_24k_and_44k_only_where_the_radio_takes_that_pcm() {
        let mut v = radio_like();
        let d = |ty: i64, i: i64, o: i64| {
            let mut e = vec![("type", Value::Int(ty))];
            if i != 0 {
                e.push(("audioInputFormats", Value::Int(i)));
            }
            e.push(("audioOutputFormats", Value::Int(o)));
            Value::dict(e)
        };
        // a radio with 16 kHz mono and 48 kHz stereo only
        v.set("audioFormats", Value::Array(vec![d(100, 0x10, 0x8010), d(101, 0, 0x8000)]));
        apply_info(&mut v, &AudioConfig { preset: Preset::Opus, ..Default::default() });
        let l = v.get("audioFormats").unwrap().array().unwrap();
        let out = |ty: i64, at: &str| l.iter().find(|e| e.get("type").unwrap().int() == Some(ty) && e.get("audioType").unwrap().str() == Some(at)).unwrap().get("audioOutputFormats").unwrap().int();
        assert_eq!(out(100, "telephony"), Some(OPUS_16K_MONO));
        assert_eq!(out(102, "media"), Some(AAC_LC_48K_STEREO));
        assert_eq!(v.get("audioLatencies").unwrap().array().unwrap().len(), 4 + 6);
    }
}
