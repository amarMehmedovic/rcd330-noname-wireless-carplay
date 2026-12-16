//! The audio codecs (docs/research/audio-format-research.md §9), as safe Rust over `wcpd/codec/wcp_codec.c`:
//! - `AacDecoder`: FFmpeg's fixed-point AAC decoder (`aac_fixed`, LGPL-2.1-or-later), raw AAC-LC access units;
//! - `OpusDecoder` / `OpusEncoder`: libopus, fixed point (BSD-3-Clause).
//!
//! Only with the cargo feature `codecs` (scripts/build-all.sh codecs wcpd_audio). Without it `available()` is
//! false and every constructor returns None, so the translator keeps the `pcm` behaviour (audio.rs).
//! Samples are i16 in the machine's byte order, interleaved; the wire's byte order is media.rs's business.
//! No call here can panic on bad input: the C side checks lengths, and errors come back as `Err(code)`.

/// Most samples per channel one packet can hold: AAC-LC gives 1024; Opus at most 120 ms (5760 at 48 kHz).
pub const MAX_FRAME: usize = 5760;

#[cfg(feature = "codecs")]
mod ffi {
    use std::os::raw::{c_char, c_int, c_void};
    extern "C" {
        pub fn wcp_codec_versions() -> *const c_char;
        pub fn wcp_aac_open(rate: c_int, channels: c_int) -> *mut c_void;
        pub fn wcp_aac_decode(h: *mut c_void, input: *const u8, len: c_int, out: *mut i16, max_frames: c_int) -> c_int;
        pub fn wcp_aac_close(h: *mut c_void);
        pub fn wcp_opus_dec_open(rate: c_int, channels: c_int) -> *mut c_void;
        pub fn wcp_opus_decode(h: *mut c_void, input: *const u8, len: c_int, out: *mut i16, max_frames: c_int) -> c_int;
        pub fn wcp_opus_dec_close(h: *mut c_void);
        pub fn wcp_opus_enc_open(rate: c_int, channels: c_int, bitrate: c_int, application: c_int) -> *mut c_void;
        pub fn wcp_opus_encode(h: *mut c_void, pcm: *const i16, frames: c_int, out: *mut u8, max_bytes: c_int) -> c_int;
        pub fn wcp_opus_enc_close(h: *mut c_void);
    }
}

/// Whether this `wcpd` was built with the decoders.
pub fn available() -> bool {
    cfg!(feature = "codecs")
}

/// "FFmpeg libavcodec x.y.z aac_fixed, libopus 1.6.1 fixed-point", or why there are none.
pub fn versions() -> String {
    #[cfg(feature = "codecs")]
    unsafe {
        let p = ffi::wcp_codec_versions();
        if !p.is_null() {
            return std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned();
        }
    }
    "no decoders in this build (cargo feature `codecs` off)".into()
}

/// FFmpeg is built without threads (`--disable-pthreads`), so its one-time table set-up (`ff_thread_once`) has no
/// lock: two decoders opened at the same moment could see half-built tables (seen in the parallel unit tests as a
/// silent decode). Every open and close goes through this lock.
#[cfg(feature = "codecs")]
static OPEN: std::sync::Mutex<()> = std::sync::Mutex::new(());
#[cfg(feature = "codecs")]
fn open_lock() -> std::sync::MutexGuard<'static, ()> {
    OPEN.lock().unwrap_or_else(|e| e.into_inner())
}

/// Decodes into a fresh buffer of `MAX_FRAME * channels`, then keeps only what the decoder produced.
#[cfg(feature = "codecs")]
fn decode_with(channels: usize, out: &mut Vec<i16>, f: impl FnOnce(*mut i16, i32) -> i32) -> Result<usize, i32> {
    let start = out.len();
    out.resize(start + MAX_FRAME * channels, 0);
    let n = f(out[start..].as_mut_ptr(), MAX_FRAME as i32);
    if n < 0 {
        out.truncate(start);
        return Err(n);
    }
    let n = (n as usize).min(MAX_FRAME);
    out.truncate(start + n * channels);
    Ok(n)
}

pub struct AacDecoder {
    #[cfg(feature = "codecs")]
    h: *mut std::os::raw::c_void,
    #[allow(dead_code)]
    pub rate: u32,
    pub channels: usize,
}
// The handle is only ever used by the one thread that owns the decoder.
unsafe impl Send for AacDecoder {}

impl AacDecoder {
    /// Plain AAC-LC (AudioSpecificConfig object type 2, no SBR) at `rate` with `channels`.
    pub fn new(rate: u32, channels: usize) -> Option<AacDecoder> {
        #[cfg(feature = "codecs")]
        {
            let _g = open_lock();
            let h = unsafe { ffi::wcp_aac_open(rate as i32, channels as i32) };
            // not `then_some`: that would build (and drop, closing a NULL handle under the lock) a AacDecoder on failure
            if h.is_null() { None } else { Some(AacDecoder { h, rate, channels }) }
        }
        #[cfg(not(feature = "codecs"))]
        {
            let _ = (rate, channels);
            None
        }
    }

    /// One raw access unit -> interleaved samples appended to `out`; Ok(samples per channel).
    pub fn decode(&mut self, au: &[u8], out: &mut Vec<i16>) -> Result<usize, i32> {
        #[cfg(feature = "codecs")]
        {
            if au.is_empty() || au.len() > 1 << 16 {
                return Err(-1);
            }
            let h = self.h;
            decode_with(self.channels, out, |o, max| unsafe { ffi::wcp_aac_decode(h, au.as_ptr(), au.len() as i32, o, max) })
        }
        #[cfg(not(feature = "codecs"))]
        {
            let _ = (au, out);
            Err(-1)
        }
    }
}

impl Drop for AacDecoder {
    fn drop(&mut self) {
        #[cfg(feature = "codecs")]
        {
            let _g = open_lock();
            unsafe { ffi::wcp_aac_close(self.h) }
        }
    }
}

pub struct OpusDecoder {
    #[cfg(feature = "codecs")]
    h: *mut std::os::raw::c_void,
    #[allow(dead_code)]
    pub rate: u32,
    pub channels: usize,
}
unsafe impl Send for OpusDecoder {}

impl OpusDecoder {
    pub fn new(rate: u32, channels: usize) -> Option<OpusDecoder> {
        #[cfg(feature = "codecs")]
        {
            let _g = open_lock();
            let h = unsafe { ffi::wcp_opus_dec_open(rate as i32, channels as i32) };
            // not `then_some`: that would build (and drop, closing a NULL handle under the lock) a OpusDecoder on failure
            if h.is_null() { None } else { Some(OpusDecoder { h, rate, channels }) }
        }
        #[cfg(not(feature = "codecs"))]
        {
            let _ = (rate, channels);
            None
        }
    }

    /// One packet -> interleaved samples appended to `out`. An empty `pkt` asks the decoder to conceal a lost one.
    pub fn decode(&mut self, pkt: &[u8], out: &mut Vec<i16>) -> Result<usize, i32> {
        #[cfg(feature = "codecs")]
        {
            if pkt.len() > 1500 {
                return Err(-1);
            }
            let h = self.h;
            decode_with(self.channels, out, |o, max| unsafe { ffi::wcp_opus_decode(h, pkt.as_ptr(), pkt.len() as i32, o, max) })
        }
        #[cfg(not(feature = "codecs"))]
        {
            let _ = (pkt, out);
            Err(-1)
        }
    }
}

impl Drop for OpusDecoder {
    fn drop(&mut self) {
        #[cfg(feature = "codecs")]
        unsafe {
            ffi::wcp_opus_dec_close(self.h)
        }
    }
}

pub struct OpusEncoder {
    #[cfg(feature = "codecs")]
    h: *mut std::os::raw::c_void,
    #[allow(dead_code)]
    pub rate: u32,
    pub channels: usize,
}
unsafe impl Send for OpusEncoder {}

/// Opus frame lengths in samples per channel at `rate` (2.5, 5, 10, 20, 40, 60 ms).
pub fn opus_frame_ok(rate: u32, frames: usize) -> bool {
    [400usize, 200, 100, 50, 25].iter().any(|d| rate as usize % d == 0 && frames == rate as usize / d) || (rate % 50 == 0 && (frames == rate as usize * 3 / 50))
}

impl OpusEncoder {
    /// A speech encoder (OPUS_APPLICATION_VOIP) at `bitrate` bit/s (0 = libopus's choice).
    pub fn new(rate: u32, channels: usize, bitrate: u32) -> Option<OpusEncoder> {
        #[cfg(feature = "codecs")]
        {
            let _g = open_lock();
            let h = unsafe { ffi::wcp_opus_enc_open(rate as i32, channels as i32, bitrate as i32, 0) };
            // not `then_some`: that would build (and drop, closing a NULL handle under the lock) a OpusEncoder on failure
            if h.is_null() { None } else { Some(OpusEncoder { h, rate, channels }) }
        }
        #[cfg(not(feature = "codecs"))]
        {
            let _ = (rate, channels, bitrate);
            None
        }
    }

    /// One frame (`pcm.len() / channels` samples per channel, a legal Opus length) -> one packet.
    pub fn encode(&mut self, pcm: &[i16]) -> Result<Vec<u8>, i32> {
        let frames = pcm.len() / self.channels.max(1);
        if frames == 0 || frames * self.channels != pcm.len() || !opus_frame_ok(self.rate, frames) {
            return Err(-1);
        }
        #[cfg(feature = "codecs")]
        {
            let mut out = vec![0u8; 1500];
            let n = unsafe { ffi::wcp_opus_encode(self.h, pcm.as_ptr(), frames as i32, out.as_mut_ptr(), out.len() as i32) };
            if n < 0 {
                return Err(n);
            }
            out.truncate(n as usize);
            Ok(out)
        }
        #[cfg(not(feature = "codecs"))]
        Err(-1)
    }
}

impl Drop for OpusEncoder {
    fn drop(&mut self) {
        #[cfg(feature = "codecs")]
        unsafe {
            ffi::wcp_opus_enc_close(self.h)
        }
    }
}

/// CPU time of this thread so far (CLOCK_THREAD_CPUTIME_ID), in ns.
fn thread_cpu_ns() -> u64 {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut t) };
    t.tv_sec as u64 * 1_000_000_000 + t.tv_nsec as u64
}

/// `[u16 BE length][packet]...` (test/sim/audio/au.py)
fn read_au(path: &str) -> Result<Vec<Vec<u8>>, String> {
    let b = std::fs::read(path).map_err(|e| format!("{path}: {e}"))?;
    let (mut v, mut i) = (Vec::new(), 0);
    while i + 2 <= b.len() {
        let n = u16::from_be_bytes([b[i], b[i + 1]]) as usize;
        if n == 0 || i + 2 + n > b.len() {
            return Err(format!("{path}: bad framing"));
        }
        v.push(b[i + 2..i + 2 + n].to_vec());
        i += 2 + n;
    }
    Ok(v)
}

/// `wcpd --codec-bench DIR [SECONDS]`: CPU time per second of audio for each codec job the `opus` preset runs,
/// on the clips in DIR (test/sim/audio: tone-aaclc-48k-stereo.au, voice-opus-16k-mono.au, alert-opus-48k-mono.au),
/// each looped to SECONDS of audio (default 20), single thread, thread CPU time. Also a fixed integer loop
/// (`calib`) so runs on different machines can be compared. Lines: `bench <job>: <cpu ms> ms for <s> s = <pct>%`.
/// `only`: run just the jobs whose name contains it (for instruction counts per job under an emulator).
pub fn bench(dir: &str, secs: u32, only: Option<&str>) -> Result<Vec<String>, String> {
    if !available() {
        return Err("this wcpd was built without the decoders".into());
    }
    let mut out = vec![format!("bench: {}", versions())];
    let run = |job: &str| only.map_or(true, |o| job.contains(o));
    let mut line = |job: &str, ns: u64, audio_s: f64, extra: String| {
        out.push(format!("bench {job}: {:.1} ms CPU for {audio_s:.1} s of audio = {:.2}% of one core{extra}", ns as f64 / 1e6, ns as f64 / 1e7 / audio_s));
    };
    let mut pcm = Vec::with_capacity(MAX_FRAME * 2);
    // AAC-LC 48 kHz stereo (102 media)
    if run("aac-lc-48k-stereo-decode") {
    let aac = read_au(&format!("{dir}/tone-aaclc-48k-stereo.au"))?;
    let mut d = AacDecoder::new(48000, 2).ok_or("AAC decoder does not open")?;
    let n = (secs as usize * 48000 / 1024).max(1);
    let (t, mut worst) = (thread_cpu_ns(), 0u64);
    for i in 0..n {
        pcm.clear();
        let a = thread_cpu_ns();
        d.decode(&aac[i % aac.len()], &mut pcm).map_err(|e| format!("AAC decode {e}"))?;
        worst = worst.max(thread_cpu_ns() - a);
    }
    line("aac-lc-48k-stereo-decode", thread_cpu_ns() - t, n as f64 * 1024.0 / 48000.0, format!(", {} packets, worst {} us", n, worst / 1000));
    }
    // Opus decode: 16 kHz mono voice, 48 kHz mono alerts (20 ms packets)
    for (job, file, rate) in [("opus-16k-mono-decode", "voice-opus-16k-mono.au", 16000u32), ("opus-48k-mono-decode", "alert-opus-48k-mono.au", 48000)] {
        if !run(job) {
            continue;
        }
        let p = read_au(&format!("{dir}/{file}"))?;
        let mut d = OpusDecoder::new(rate, 1).ok_or("Opus decoder does not open")?;
        let n = secs as usize * 50;
        let (t, mut worst) = (thread_cpu_ns(), 0u64);
        for i in 0..n {
            pcm.clear();
            let a = thread_cpu_ns();
            d.decode(&p[i % p.len()], &mut pcm).map_err(|e| format!("Opus decode {e}"))?;
            worst = worst.max(thread_cpu_ns() - a);
        }
        line(job, thread_cpu_ns() - t, n as f64 / 50.0, format!(", {n} packets, worst {} us", worst / 1000));
    }
    // Opus encode: the microphone, 16 kHz mono, 20 ms, a tone with some noise
    if run("opus-16k-mono-encode-24k") {
    let mut e = OpusEncoder::new(16000, 1, 24000).ok_or("Opus encoder does not open")?;
    let mut x = 12345u32;
    let frames: Vec<Vec<i16>> = (0..50)
        .map(|f| {
            (0..320)
                .map(|k| {
                    x = x.wrapping_mul(1103515245).wrapping_add(12345);
                    let ph = ((f * 320 + k) as u32).wrapping_mul(500 * 65536 / 16000) >> 6;
                    let tri = ((ph & 1023) as i32 - 512).abs() * 16 - 4096; // triangle (no float needed)
                    (tri + ((x >> 20) as i32 & 1023) - 512) as i16
                })
                .collect()
        })
        .collect();
    let n = secs as usize * 50;
    let (t, mut worst) = (thread_cpu_ns(), 0u64);
    for i in 0..n {
        let a = thread_cpu_ns();
        e.encode(&frames[i % 50]).map_err(|e| format!("Opus encode {e}"))?;
        worst = worst.max(thread_cpu_ns() - a);
    }
    line("opus-16k-mono-encode-24k", thread_cpu_ns() - t, n as f64 / 50.0, format!(", {n} packets, worst {} us", worst / 1000));
    }
    // calibration: 50 M rounds of an integer multiply-add chain
    if !run("calib") {
        return Ok(out);
    }
    let t = thread_cpu_ns();
    let mut y = 1u32;
    for i in 0..50_000_000u32 {
        y = std::hint::black_box(y.wrapping_mul(1664525).wrapping_add(i));
    }
    let c = thread_cpu_ns() - t;
    out.push(format!("bench calib: 50 M integer multiply-add rounds in {:.1} ms ({:.0} M rounds/s) [{y}]", c as f64 / 1e6, 50e3 / (c as f64 / 1e6)));
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opus_frame_lengths() {
        assert!(opus_frame_ok(16000, 320) && opus_frame_ok(16000, 40) && opus_frame_ok(16000, 960) && opus_frame_ok(48000, 120));
        assert!(!opus_frame_ok(16000, 321) && !opus_frame_ok(16000, 0) && !opus_frame_ok(48000, 1024));
    }

    #[cfg(not(feature = "codecs"))]
    #[test]
    fn without_the_feature_nothing_opens() {
        assert!(!available());
        assert!(AacDecoder::new(48000, 2).is_none() && OpusDecoder::new(16000, 1).is_none() && OpusEncoder::new(16000, 1, 24000).is_none());
    }

    /// Test clips made on the build machine with the distribution's ffmpeg (test/sim/audio/make.sh): the encoded
    /// packets as `[u16 BE length][packet]...` and the distribution ffmpeg's own decode of the same file as the
    /// reference (s16le, interleaved).
    #[cfg(feature = "codecs")]
    mod clips {
        use super::super::*;

        fn packets(b: &[u8]) -> Vec<&[u8]> {
            let (mut v, mut i) = (Vec::new(), 0);
            while i + 2 <= b.len() {
                let n = u16::from_be_bytes([b[i], b[i + 1]]) as usize;
                v.push(&b[i + 2..i + 2 + n]);
                i += 2 + n;
            }
            v
        }
        fn s16le(b: &[u8]) -> Vec<i16> {
            b.chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect()
        }
        fn rms(x: &[i16]) -> f64 {
            (x.iter().map(|&s| (s as f64).powi(2)).sum::<f64>() / x.len().max(1) as f64).sqrt()
        }
        /// RMS of the difference over the common length (in sample units) and the signal's RMS.
        fn rms_err(a: &[i16], b: &[i16]) -> (f64, f64) {
            let n = a.len().min(b.len());
            let d: Vec<i16> = (0..n).map(|i| (a[i] as i32 - b[i] as i32).clamp(-32768, 32767) as i16).collect();
            (rms(&d), rms(&b[..n]))
        }

        const AAC: &[u8] = include_bytes!("../../../test/sim/audio/tone-aaclc-48k-stereo.au");
        const AAC_REF: &[u8] = include_bytes!("../../../test/sim/audio/tone-aaclc-48k-stereo.ref.s16le");
        const OPUS: &[u8] = include_bytes!("../../../test/sim/audio/voice-opus-16k-mono.au");
        const OPUS_REF: &[u8] = include_bytes!("../../../test/sim/audio/voice-opus-16k-mono.ref.s16le");

        #[test]
        fn versions_name_both_libraries() {
            let v = versions();
            assert!(available() && v.contains("aac_fixed") && v.contains("libopus"), "{v}");
        }

        #[test]
        fn aac_lc_clip_matches_the_reference_decode() {
            let mut d = AacDecoder::new(48000, 2).unwrap();
            let mut out = Vec::new();
            let pk = packets(AAC);
            assert!(pk.len() > 40);
            for p in &pk {
                let n = d.decode(p, &mut out).unwrap();
                assert!(n == 1024 || n == 0, "{n}");
            }
            let reference = s16le(AAC_REF);
            // the reference skips the encoder delay (priming) that our raw decode keeps: line them up first
            let skip = (0..=4096).step_by(2).min_by_key(|s| {
                let n = 4800.min(out.len().saturating_sub(*s)).min(reference.len());
                (0..n).map(|i| ((out[s + i] as i64 - reference[i] as i64).abs()) as u64).sum::<u64>()
            }).unwrap();
            let (e, sig) = rms_err(&out[skip..], &reference);
            assert!(sig > 1000.0, "reference too quiet: {sig}");
            assert!(e < sig * 0.01, "RMS error {e:.1} against a signal RMS of {sig:.1} (skip {skip})");
        }

        #[test]
        fn opus_clip_matches_the_reference_decode() {
            let mut d = OpusDecoder::new(16000, 1).unwrap();
            let mut out = Vec::new();
            for p in packets(OPUS) {
                d.decode(p, &mut out).unwrap();
            }
            let reference = s16le(OPUS_REF);
            let skip = (0..=1000).min_by_key(|s| {
                let n = 1600.min(out.len().saturating_sub(*s)).min(reference.len());
                (0..n).map(|i| ((out[s + i] as i64 - reference[i] as i64).abs()) as u64).sum::<u64>()
            }).unwrap();
            let (e, sig) = rms_err(&out[skip..], &reference);
            assert!(sig > 1000.0, "reference too quiet: {sig}");
            assert!(e < sig * 0.02, "RMS error {e:.1} against a signal RMS of {sig:.1} (skip {skip})");
        }

        /// Microphone path: a 440 Hz tone, 20 ms frames, encoded and decoded again, keeps its level and pitch.
        #[test]
        fn mic_encode_round_trip() {
            let mut e = OpusEncoder::new(16000, 1, 24000).unwrap();
            let mut d = OpusDecoder::new(16000, 1).unwrap();
            let tone: Vec<i16> = (0..16000).map(|i| ((i as f64 * 440.0 * std::f64::consts::TAU / 16000.0).sin() * 8000.0) as i16).collect();
            let mut out = Vec::new();
            for f in tone.chunks_exact(320) {
                let p = e.encode(f).unwrap();
                assert!(!p.is_empty() && p.len() < 200, "{}", p.len());
                assert_eq!(d.decode(&p, &mut out).unwrap(), 320);
            }
            let tail = &out[8000..];
            let level = rms(tail);
            assert!((level - rms(&tone[8000..])).abs() < 1500.0, "level {level}");
            let crossings = tail.windows(2).filter(|w| (w[0] < 0) != (w[1] < 0)).count();
            assert!((crossings as i64 - 440).abs() < 20, "{crossings} zero crossings in 0.5 s (440 Hz tone: 440)");
            assert!(e.encode(&tone[..321]).is_err(), "an illegal frame length is refused, not encoded");
        }

        #[test]
        fn garbage_is_an_error_not_a_crash() {
            let mut a = AacDecoder::new(48000, 2).unwrap();
            let mut o = OpusDecoder::new(16000, 1).unwrap();
            let mut out = Vec::new();
            let mut x = 0x1234_5678u32;
            let mut bad = (0, 0);
            for len in [1usize, 2, 7, 40, 300, 700, 1400] {
                for _ in 0..20 {
                    let g: Vec<u8> = (0..len).map(|_| { x ^= x << 13; x ^= x >> 17; x ^= x << 5; x as u8 }).collect();
                    bad.0 += a.decode(&g, &mut out).is_err() as u32;
                    bad.1 += o.decode(&g, &mut out).is_err() as u32;
                }
            }
            assert!(a.decode(&[], &mut out).is_err() && a.decode(&vec![0; 70000], &mut out).is_err());
            assert!(bad.0 > 0 && bad.1 > 0, "{bad:?}");
            // still usable afterwards
            let mut out2 = Vec::new();
            assert_eq!(o.decode(&[], &mut out2).unwrap() > 0, true, "concealment of a lost packet");
            assert!(AacDecoder::new(12345, 2).is_none() && AacDecoder::new(48000, 9).is_none());
        }
    }
}
