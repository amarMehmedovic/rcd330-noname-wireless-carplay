//! Timing and frame-rate log of one wireless session (docs/design/translator-design.md, "Logs (car runs)").
//!
//! The data threads (media.rs, events.rs) only add to the atomics in `Stats`. One reporter thread per session
//! wakes every `WCP_STAT_SECS` (2 s), turns the counters into one `stat` line and writes it to the translator
//! log only (not to stdout, so it is not doubled into wcpd.log: /tmp on the radio is a 5 MB RAM disk). It keeps
//! its own clock, so a frozen stream shows as `fps_in=0` lines. At the end `end_session` writes one `stat end`
//! summary with the totals and the worst values.
//!
//! CPU, load and Wi-Fi come from `<WCP_STAT_ROOT>/proc/...` (default `/`; unit tests use a fake tree). It is its
//! own setting, not `WCP_GUARD_ROOT`: the end-to-end tests and the emulator point the guard at a scratch tree
//! that has no `proc/stat`. Every read error is ignored (the field shows `-`); nothing here can end a session.
use super::media::{Stats, PHASE_PHONE, PHASE_RADIO};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Read the Wi-Fi driver's station table every this many lines (it is walked without a lock in the driver).
const WIFI_EVERY: u64 = 5;
/// The reporter checks `alive` this often (the translator's threads stop within 500 ms).
const SLICE: Duration = Duration::from_millis(200);
/// The screen thread's current wait is shown (`now=`) once it has lasted this long (normal frames take ms).
const STALL_NS: u64 = 500_000_000;

fn read(root: &Path, rel: &str) -> Option<String> {
    fs::read_to_string(root.join(rel)).ok()
}

/// `/proc/stat`: (busy, total) jiffies of all CPUs together, and the number of CPUs.
pub fn cpu_times(s: &str) -> Option<(u64, u64, u64)> {
    let line = s.lines().find(|l| l.starts_with("cpu "))?;
    // user nice system idle iowait irq softirq steal (guest and guest_nice are already counted in user/nice)
    let v: Vec<u64> = line.split_whitespace().skip(1).take(8).filter_map(|x| x.parse().ok()).collect();
    if v.len() < 4 {
        return None;
    }
    let total: u64 = v.iter().sum();
    let idle = v[3] + v.get(4).copied().unwrap_or(0);
    let n = s.lines().filter(|l| l.starts_with("cpu") && l.as_bytes().get(3).is_some_and(u8::is_ascii_digit)).count() as u64;
    Some((total.saturating_sub(idle), total, n.max(1)))
}

/// `/proc/<pid>/stat`: utime + stime (jiffies), all threads of the process. None for a zombie.
pub fn proc_ticks(s: &str) -> Option<u64> {
    let rest = s.get(s.rfind(')')? + 1..)?;
    let f: Vec<&str> = rest.split_whitespace().collect();
    // after the name: state(3) ppid pgrp session tty_nr tpgid flags minflt cminflt majflt cmajflt utime(14) stime(15)
    if f.first() == Some(&"Z") {
        return None;
    }
    Some(f.get(11)?.parse::<u64>().ok()? + f.get(12)?.parse::<u64>().ok()?)
}

/// `/proc/loadavg`: the 1-minute value.
pub fn loadavg(s: &str) -> Option<String> {
    let v = s.split_whitespace().next()?;
    v.parse::<f32>().ok().map(|_| v.to_string())
}

/// `/proc/cpuinfo`: processor count, model and BogoMIPS only.
pub fn cpuinfo_brief(s: &str) -> String {
    let val = |l: &str| l.split_once(':').map(|(_, v)| v.trim().to_string()).unwrap_or_default();
    let key = |l: &str| l.split(':').next().unwrap_or("").trim().to_string();
    let count = s.lines().filter(|l| key(l) == "processor").count();
    let model = s.lines().find(|l| matches!(key(l).as_str(), "model name" | "Processor")).map(val).unwrap_or_else(|| "?".into());
    let bogo: Vec<String> = s.lines().filter(|l| key(l).eq_ignore_ascii_case("bogomips")).map(val).collect();
    format!("{count} processor(s), {model}, BogoMIPS {}", if bogo.is_empty() { "?".into() } else { bogo.join("/") })
}

/// The RTL8821CU driver's `/proc/net/rtl8821cu/<if>/sta_tp_info`: per associated station
/// `tx_rate : <rate>(S|L)  rx_rate : <rate>, rx_rate_bmc : <rate>, rssi : <n> %` -> `60%/VHT1SS_MCS7/VHT1SS_MCS8`
/// (signal in percent, our send rate, the phone's send rate); several stations joined by `;` (at most 3).
pub fn wifi_realtek(s: &str) -> Option<String> {
    let after = |l: &str, k: &str| l.split_once(k).map(|(_, r)| r.trim_start().to_string());
    let mut out = Vec::new();
    for l in s.lines().filter(|l| l.contains("rssi :") && l.contains("tx_rate :")) {
        let rssi = after(l, "rssi :").and_then(|r| r.split_whitespace().next().map(String::from)).unwrap_or_else(|| "?".into());
        let tx = after(l, "tx_rate :").map(|r| r.split(['(', ' ', ',']).next().unwrap_or("").to_string()).unwrap_or_default();
        let rx = after(l, " rx_rate :").map(|r| r.split([',', ' ']).next().unwrap_or("").to_string()).unwrap_or_default();
        out.push(format!("{rssi}%/{tx}/{rx}"));
        if out.len() == 3 {
            break;
        }
    }
    if out.is_empty() { None } else { Some(out.join(";")) }
}

/// `/proc/net/wireless` (wireless extensions; absent on the radio's kernel): `<if>: <status> <link>. <level>. ...`
/// -> `q<link>/<level>`.
pub fn wifi_wext(s: &str, iface: &str) -> Option<String> {
    for l in s.lines() {
        let Some((name, rest)) = l.split_once(':') else { continue };
        if name.trim() != iface {
            continue;
        }
        let f: Vec<&str> = rest.split_whitespace().collect();
        let num = |i: usize| f.get(i).map(|v| v.trim_end_matches('.').to_string());
        return Some(format!("q{}/{}", num(1)?, num(2)?));
    }
    None
}

/// A running (not zombie) process whose `comm` is exactly `name`.
pub fn find_pid(root: &Path, name: &str) -> Option<u32> {
    for e in fs::read_dir(root.join("proc")).ok()?.flatten() {
        let Some(pid) = e.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else { continue };
        let comm = read(root, &format!("proc/{pid}/comm")).unwrap_or_default();
        if comm.trim_end() == name && read(root, &format!("proc/{pid}/stat")).as_deref().and_then(proc_ticks).is_some() {
            return Some(pid);
        }
    }
    None
}

/// The counters at one moment (totals only; maxima are swapped out separately).
#[derive(Clone, Copy, Default, Debug, PartialEq)]
pub struct Snap {
    pub frames: u64,
    pub bad: u64,
    pub out: u64,
    pub bytes: u64,
    pub wait_ns: u64,
    pub rewrap_ns: u64,
    pub write_ns: u64,
    pub aud_in: u64,
    pub aud_out: u64,
    pub aud_bad: u64,
    pub hid: u64,
    pub fb: u64,
    /// audio codec (the `opus` preset): packets decoded / failed / ns spent, the same for the encoder, concealed
    /// frames, media underruns, RTCP packets
    pub dec: u64,
    pub dec_bad: u64,
    pub dec_ns: u64,
    pub enc: u64,
    pub enc_bad: u64,
    pub enc_ns: u64,
    pub plc: u64,
    pub under: u64,
    pub rtcp: u64,
}

impl Snap {
    pub fn of(st: &Stats) -> Snap {
        let g = |a: &std::sync::atomic::AtomicU64| a.load(Ordering::Relaxed);
        Snap {
            frames: g(&st.screen_frames),
            bad: g(&st.screen_bad),
            out: g(&st.screen_out),
            bytes: g(&st.screen_bytes),
            wait_ns: g(&st.wait_ns),
            rewrap_ns: g(&st.rewrap_ns),
            write_ns: g(&st.write_ns),
            aud_in: g(&st.audio_down),
            aud_out: g(&st.audio_up),
            aud_bad: g(&st.audio_bad) + g(&st.audio_seal_bad),
            hid: g(&st.hid),
            fb: g(&st.feedback),
            dec: g(&st.dec_pkts),
            dec_bad: g(&st.dec_bad),
            dec_ns: g(&st.dec_ns),
            enc: g(&st.enc_pkts),
            enc_bad: g(&st.enc_bad),
            enc_ns: g(&st.enc_ns),
            plc: g(&st.plc),
            under: g(&st.underruns),
            rtcp: g(&st.rtcp),
        }
    }
    fn minus(&self, o: &Snap) -> Snap {
        let d = |a: u64, b: u64| a.saturating_sub(b);
        Snap {
            frames: d(self.frames, o.frames),
            bad: d(self.bad, o.bad),
            out: d(self.out, o.out),
            bytes: d(self.bytes, o.bytes),
            wait_ns: d(self.wait_ns, o.wait_ns),
            rewrap_ns: d(self.rewrap_ns, o.rewrap_ns),
            write_ns: d(self.write_ns, o.write_ns),
            aud_in: d(self.aud_in, o.aud_in),
            aud_out: d(self.aud_out, o.aud_out),
            aud_bad: d(self.aud_bad, o.aud_bad),
            hid: d(self.hid, o.hid),
            fb: d(self.fb, o.fb),
            dec: d(self.dec, o.dec),
            dec_bad: d(self.dec_bad, o.dec_bad),
            dec_ns: d(self.dec_ns, o.dec_ns),
            enc: d(self.enc, o.enc),
            enc_bad: d(self.enc_bad, o.enc_bad),
            enc_ns: d(self.enc_ns, o.enc_ns),
            plc: d(self.plc, o.plc),
            under: d(self.under, o.under),
            rtcp: d(self.rtcp, o.rtcp),
        }
    }
}

/// One reporting interval, ready to print. Optional fields print as `-`.
#[derive(Default, Debug)]
pub struct Tick {
    /// seconds since the session started
    pub t: f64,
    /// length of this interval in seconds
    pub secs: f64,
    pub d: Snap,
    pub total: Snap,
    pub rewrap_max_ns: u64,
    pub write_max_ns: u64,
    pub gap_max_ns: u64,
    /// The screen thread has been waiting this long, right now: ("phone" | "radio", ns); only past `STALL_NS`.
    pub stall: Option<(&'static str, u64)>,
    pub cpu: Option<f64>,
    pub wcpd: Option<f64>,
    pub carplayd: Option<f64>,
    pub load: Option<String>,
    /// None = not read this time (the field is left out)
    pub wifi: Option<String>,
    /// an audio decoder or encoder runs (the `opus` preset): the codec fields are added
    pub codec: bool,
    pub dec_max_ns: u64,
    pub enc_max_ns: u64,
}

fn rate(n: u64, secs: f64) -> f64 {
    if secs > 0.0 { n as f64 / secs } else { 0.0 }
}
fn avg_us(sum_ns: u64, n: u64) -> String {
    if n == 0 { "-".into() } else { format!("{}", sum_ns / n / 1000) }
}
fn pct(v: Option<f64>) -> String {
    v.map(|x| format!("{:.0}%", x)).unwrap_or_else(|| "-".into())
}
fn share(ns: u64, secs: f64) -> String {
    if secs > 0.0 { format!("{:.0}%", (ns as f64 / 1e9 / secs * 100.0).min(100.0)) } else { "-".into() }
}

/// The `stat` line (without the log's own prefix). Field meanings: docs/design/translator-design.md, "Logs".
pub fn format_tick(k: &Tick) -> String {
    let d = &k.d;
    let mut s = format!(
        "stat t={:.0} fps_in={:.1} fps_out={:.1} drop={} mbit={:.2} rewrap_us={}/{} write_us={}/{} gap_ms={} wait={} block={}{} aud_in={:.0} aud_out={:.0} aud_bad={} hid={} fb={} cpu={} wcpd={} carplayd={} load={}",
        k.t,
        rate(d.frames + d.bad, k.secs),
        rate(d.out, k.secs),
        d.bad,
        rate(d.bytes * 8, k.secs) / 1e6,
        avg_us(d.rewrap_ns, d.frames),
        if d.frames == 0 { "-".into() } else { (k.rewrap_max_ns / 1000).to_string() },
        avg_us(d.write_ns, d.frames),
        if d.frames == 0 { "-".into() } else { (k.write_max_ns / 1000).to_string() },
        if k.gap_max_ns == 0 { "-".into() } else { (k.gap_max_ns / 1_000_000).to_string() },
        share(d.wait_ns, k.secs),
        share(d.write_ns, k.secs),
        k.stall.map(|(w, n)| format!(" now={w}:{:.1}s", n as f64 / 1e9)).unwrap_or_default(),
        rate(d.aud_in, k.secs),
        rate(d.aud_out, k.secs),
        d.aud_bad,
        d.hid,
        d.fb,
        pct(k.cpu),
        pct(k.wcpd),
        pct(k.carplayd),
        k.load.as_deref().unwrap_or("-"),
    );
    if let Some(w) = &k.wifi {
        s.push_str(&format!(" wifi={w}"));
    }
    if k.codec {
        s.push_str(&codec_fields(d, k.dec_max_ns, k.enc_max_ns));
    }
    s.push_str(&format!(" tot={}/{}/{}", k.total.frames + k.total.bad, k.total.out, k.total.bad));
    s
}

/// ` dec=12/0 dec_us=310/900 enc=50/0 enc_us=200/400 plc=0 under=0 rtcp=1`: packets decoded/failed, µs per packet
/// avg/max, the same for the microphone encoder, concealed (lost) packets or AAC units, media underruns, RTCP packets.
pub fn codec_fields(d: &Snap, dec_max_ns: u64, enc_max_ns: u64) -> String {
    let mx = |n: u64, m: u64| if n == 0 { "-".to_string() } else { (m / 1000).to_string() };
    format!(
        " dec={}/{} dec_us={}/{} enc={}/{} enc_us={}/{} plc={} under={} rtcp={}",
        d.dec,
        d.dec_bad,
        avg_us(d.dec_ns, d.dec),
        mx(d.dec, dec_max_ns),
        d.enc,
        d.enc_bad,
        avg_us(d.enc_ns, d.enc),
        mx(d.enc, enc_max_ns),
        d.plc,
        d.under,
        d.rtcp
    )
}

/// The `stat end` summary of a session (written by `end_session`, once).
pub fn format_summary(st: &Stats) -> String {
    let t = Snap::of(st);
    let secs = st.start.elapsed().as_secs_f64();
    // video time: first to last video frame (pauses at the end, e.g. CarPlay in the background, left out)
    let first = st.first_video_ns.load(Ordering::Relaxed);
    let last = st.last_video_ns.load(Ordering::Relaxed);
    let video_secs = if first == 0 { 0.0 } else { (last as f64 - (first - 1) as f64).max(0.0) / 1e9 };
    let worst = |w: &std::sync::atomic::AtomicU64, cur: &std::sync::atomic::AtomicU64| w.load(Ordering::Relaxed).max(cur.load(Ordering::Relaxed));
    let wf = st.worst_fps10.load(Ordering::Relaxed);
    let codec = if st.codec_active.load(Ordering::Relaxed) {
        format!(
            "; audio decoder {} packets, {} failed, avg {} us max {} us; encoder {} packets, {} failed, avg {} us max {} us; concealed {}; underruns {}; RTCP {}",
            t.dec,
            t.dec_bad,
            avg_us(t.dec_ns, t.dec),
            worst(&st.worst_dec_ns, &st.dec_max_ns) / 1000,
            t.enc,
            t.enc_bad,
            avg_us(t.enc_ns, t.enc),
            worst(&st.worst_enc_ns, &st.enc_max_ns) / 1000,
            t.plc,
            t.under,
            t.rtcp
        )
    } else {
        String::new()
    };
    format!(
        "stat end: {:.0} s, video {:.0} s; frames in {} out {} dropped {}; avg {:.1} fps, {:.2} Mbit/s; lowest {}; rewrap avg {} us max {} us; write avg {} us max {} us; longest gap {} ms; audio in {} out {} bad {}; hid {}; feedback {}{}",
        secs,
        video_secs,
        t.frames + t.bad,
        t.out,
        t.bad,
        rate(t.frames + t.bad, video_secs),
        rate(t.bytes * 8, video_secs) / 1e6,
        if wf == 0 { "-".to_string() } else { format!("{:.1} fps", (wf - 1) as f64 / 10.0) },
        avg_us(t.rewrap_ns, t.frames),
        worst(&st.worst_rewrap_ns, &st.rewrap_max_ns) / 1000,
        avg_us(t.write_ns, t.frames),
        worst(&st.worst_write_ns, &st.write_max_ns) / 1000,
        worst(&st.worst_gap_ns, &st.gap_max_ns) / 1_000_000,
        t.aud_in,
        t.aud_out,
        t.aud_bad,
        t.hid,
        t.fb,
        codec,
    )
}

/// Reads `/proc` between two ticks; keeps the previous readings for the deltas.
pub struct Sampler {
    root: PathBuf,
    iface: String,
    prev: Snap,
    last: Instant,
    cpu: Option<(u64, u64, u64)>,
    me: Option<u64>,
    carplayd: Option<(u32, u64)>,
    ticks: u64,
}

impl Sampler {
    pub fn new(root: &Path, iface: &str, st: &Stats) -> Sampler {
        let mut s = Sampler { root: root.to_path_buf(), iface: iface.into(), prev: Snap::of(st), last: Instant::now(), cpu: None, me: None, carplayd: None, ticks: 0 };
        s.cpu = read(&s.root, "proc/stat").as_deref().and_then(cpu_times);
        s.me = read(&s.root, "proc/self/stat").as_deref().and_then(proc_ticks);
        s.carplayd = s.find_carplayd();
        s
    }

    fn find_carplayd(&self) -> Option<(u32, u64)> {
        let pid = find_pid(&self.root, "carplayd")?;
        Some((pid, read(&self.root, &format!("proc/{pid}/stat")).as_deref().and_then(proc_ticks)?))
    }

    pub fn carplayd_pid(&self) -> Option<u32> {
        self.carplayd.map(|c| c.0)
    }

    /// Which Wi-Fi source exists (logged once at the start).
    pub fn wifi_source(&self) -> String {
        let rt = format!("proc/net/rtl8821cu/{}/sta_tp_info", self.iface);
        if self.root.join(&rt).exists() {
            format!("/{rt}")
        } else if read(&self.root, "proc/net/wireless").is_some_and(|s| wifi_wext(&s, &self.iface).is_some()) {
            "/proc/net/wireless".into()
        } else {
            "none".into()
        }
    }

    fn wifi(&self) -> String {
        read(&self.root, &format!("proc/net/rtl8821cu/{}/sta_tp_info", self.iface))
            .and_then(|s| wifi_realtek(&s))
            .or_else(|| read(&self.root, "proc/net/wireless").and_then(|s| wifi_wext(&s, &self.iface)))
            .unwrap_or_else(|| "-".into())
    }

    /// One interval: deltas of the counters and of `/proc`, the maxima swapped out.
    pub fn tick(&mut self, st: &Stats) -> Tick {
        let now = Instant::now();
        let secs = now.saturating_duration_since(self.last).as_secs_f64();
        self.last = now;
        self.ticks += 1;
        let total = Snap::of(st);
        let d = total.minus(&self.prev);
        self.prev = total;
        let (rewrap_max_ns, write_max_ns, gap_max_ns) =
            (st.rewrap_max_ns.swap(0, Ordering::Relaxed), st.write_max_ns.swap(0, Ordering::Relaxed), st.gap_max_ns.swap(0, Ordering::Relaxed));
        st.worst_rewrap_ns.fetch_max(rewrap_max_ns, Ordering::Relaxed);
        st.worst_write_ns.fetch_max(write_max_ns, Ordering::Relaxed);
        st.worst_gap_ns.fetch_max(gap_max_ns, Ordering::Relaxed);
        let (dec_max_ns, enc_max_ns) = (st.dec_max_ns.swap(0, Ordering::Relaxed), st.enc_max_ns.swap(0, Ordering::Relaxed));
        st.worst_dec_ns.fetch_max(dec_max_ns, Ordering::Relaxed);
        st.worst_enc_ns.fetch_max(enc_max_ns, Ordering::Relaxed);
        // lowest frame rate: only intervals that lie wholly after the first video frame and had frames (no video
        // at all, e.g. CarPlay in the background, is not "slow"; a freeze shows as fps_in=0 lines and in gap_ms)
        let first = st.first_video_ns.load(Ordering::Relaxed);
        let t = st.start.elapsed().as_secs_f64();
        if first != 0 && secs > 0.0 && d.frames + d.bad > 0 && (first - 1) as f64 / 1e9 <= t - secs {
            let fps10 = (rate(d.frames + d.bad, secs) * 10.0).round() as u64;
            let w = st.worst_fps10.load(Ordering::Relaxed);
            if w == 0 || fps10 + 1 < w {
                st.worst_fps10.store(fps10 + 1, Ordering::Relaxed);
            }
        }
        // CPU: all cores together for cpu=; one core = 100 % for the processes
        let cpu = read(&self.root, "proc/stat").as_deref().and_then(cpu_times);
        // a frozen stream: no frame completes, so say what the screen thread waits for now, and how long since the
        // last video frame (the summary's "longest gap" stays with frames that did arrive)
        let now_ns = super::media::ns(st.start.elapsed());
        let since = now_ns.saturating_sub(st.phase_since_ns.load(Ordering::Relaxed));
        let stall = match st.phase.load(Ordering::Relaxed) {
            PHASE_PHONE if since >= STALL_NS => Some(("phone", since)),
            PHASE_RADIO if since >= STALL_NS => Some(("radio", since)),
            _ => None,
        };
        let gap_max_ns = if first != 0 { gap_max_ns.max(now_ns.saturating_sub(st.last_video_ns.load(Ordering::Relaxed))) } else { gap_max_ns };
        let codec = st.codec_active.load(Ordering::Relaxed);
        let mut k = Tick { t, secs, d, total, rewrap_max_ns, write_max_ns, gap_max_ns, stall, codec, dec_max_ns, enc_max_ns, ..Default::default() };
        let mut core_ticks = None;
        if let (Some((b0, t0, _)), Some((b1, t1, n))) = (self.cpu, cpu) {
            let dt = t1.saturating_sub(t0);
            if dt > 0 {
                k.cpu = Some(b1.saturating_sub(b0) as f64 * 100.0 / dt as f64);
                core_ticks = Some(dt as f64 / n as f64);
            }
        }
        if cpu.is_some() {
            self.cpu = cpu;
        }
        let me = read(&self.root, "proc/self/stat").as_deref().and_then(proc_ticks);
        if let (Some(a), Some(b), Some(c)) = (self.me, me, core_ticks) {
            k.wcpd = Some(b.saturating_sub(a) as f64 * 100.0 / c);
        }
        if me.is_some() {
            self.me = me;
        }
        let cp = self.carplayd.and_then(|(pid, t0)| read(&self.root, &format!("proc/{pid}/stat")).as_deref().and_then(proc_ticks).map(|t1| (pid, t0, t1)));
        match cp {
            Some((pid, t0, t1)) => {
                if let Some(c) = core_ticks {
                    k.carplayd = Some(t1.saturating_sub(t0) as f64 * 100.0 / c);
                }
                self.carplayd = Some((pid, t1));
            }
            // gone or not found yet: look again (every 5th interval, a /proc scan is not free)
            None if self.carplayd.is_some() || self.ticks % WIFI_EVERY == 1 => self.carplayd = self.find_carplayd(),
            None => {}
        }
        k.load = read(&self.root, "proc/loadavg").as_deref().and_then(loadavg);
        if self.ticks % WIFI_EVERY == 1 {
            k.wifi = Some(self.wifi());
        }
        k
    }
}

static CPUINFO_LOGGED: AtomicBool = AtomicBool::new(false);

/// The reporter thread of one session: a `stat` line every `every` until `alive` drops.
pub fn spawn(id: u64, root: PathBuf, iface: String, every: Duration, stats: Arc<Stats>, alive: Arc<AtomicBool>) {
    std::thread::spawn(move || {
        let mut s = Sampler::new(&root, &iface, &stats);
        if !CPUINFO_LOGGED.swap(true, Ordering::Relaxed) {
            let ci = read(&root, "proc/cpuinfo").map(|c| cpuinfo_brief(&c)).unwrap_or_else(|| "cpuinfo unreadable".into());
            super::log(&format!("stat: {ci}"));
        }
        super::log(&format!(
            "[{id}] stat: a line every {} s; carplayd pid {}; Wi-Fi ({iface}) from {} every {} s",
            every.as_secs(),
            s.carplayd_pid().map(|p| p.to_string()).unwrap_or_else(|| "not found yet".into()),
            s.wifi_source(),
            every.as_secs() * WIFI_EVERY
        ));
        let mut next = Instant::now() + every;
        while alive.load(Ordering::Relaxed) {
            let now = Instant::now();
            if now < next {
                std::thread::sleep(SLICE.min(next - now));
                continue;
            }
            next += every;
            if next < now {
                next = now + every;
            }
            let k = s.tick(&stats);
            super::log_file(&format!("[{id}] {}", format_tick(&k)));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tree(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("wcpd-stats-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("proc/self")).unwrap();
        d
    }
    fn put(root: &Path, rel: &str, s: &str) {
        let p = root.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, s).unwrap();
    }
    fn pstat(name: &str, state: &str, ut: u64, st: u64) -> String {
        format!("812 ({name}) {state} 1 812 812 0 -1 4202752 100 0 0 0 {ut} {st} 0 0 20 0 9 0 1234 0 0\n")
    }

    #[test]
    fn parses_proc_stat() {
        let s = "cpu  100 5 50 800 20 3 2 0 0 0\ncpu0 50 2 25 400 10 1 1 0 0 0\ncpu1 50 3 25 400 10 2 1 0 0 0\nintr 1 2\nctxt 5\n";
        assert_eq!(cpu_times(s), Some((160, 980, 2)));
        // the radio's 3.0 kernel: fewer fields, one CPU
        assert_eq!(cpu_times("cpu  10 0 10 80 0 0 0\ncpu0 10 0 10 80 0 0 0\n"), Some((20, 100, 1)));
        assert_eq!(cpu_times("cpu  1 2\n"), None);
        assert_eq!(cpu_times(""), None);
    }

    #[test]
    fn parses_process_stat() {
        assert_eq!(proc_ticks(&pstat("carplayd", "S", 300, 45)), Some(345));
        // a name with spaces and brackets
        assert_eq!(proc_ticks(&pstat("a) b (c", "R", 1, 2)), Some(3));
        assert_eq!(proc_ticks(&pstat("carplayd", "Z", 300, 45)), None);
        assert_eq!(proc_ticks("812 (x) S 1 2"), None);
        assert_eq!(proc_ticks("garbage"), None);
    }

    #[test]
    fn parses_loadavg_cpuinfo_and_wifi() {
        assert_eq!(loadavg("1.32 0.90 0.50 2/120 999\n").as_deref(), Some("1.32"));
        assert_eq!(loadavg(""), None);
        let arm = "Processor\t: ARMv7 Processor rev 10 (v7l)\nprocessor\t: 0\nBogoMIPS\t: 790.52\n\nprocessor\t: 1\nBogoMIPS\t: 790.52\n\nFeatures\t: swp half thumb\nHardware\t: Freescale i.MX 6\n";
        assert_eq!(cpuinfo_brief(arm), "2 processor(s), ARMv7 Processor rev 10 (v7l), BogoMIPS 790.52/790.52");
        assert_eq!(cpuinfo_brief(""), "0 processor(s), ?, BogoMIPS ?");
        let rt = "\n====== mac_id : 1 [aa:bb:cc:dd:ee:ff] ======\ntx_rate : VHT1SS_MCS7(S)  rx_rate : VHT1SS_MCS8, rx_rate_bmc : OFDM_6M, rssi : 60 %\nRTW: [TP] Tx : 5(Mbps) Rx : 20(Mbps) Total : 25(Mbps)\n";
        assert_eq!(wifi_realtek(rt).as_deref(), Some("60%/VHT1SS_MCS7/VHT1SS_MCS8"));
        assert_eq!(wifi_realtek("nothing here\n"), None);
        let we = "Inter-| sta-|   Quality        |   Discarded packets               | Missed | WE\n face | tus | link level noise |  nwid  crypt   frag  retry   misc | beacon | 22\n wlan0: 0000   70.  -40.  -256        0      0      0      0      0        0\n";
        assert_eq!(wifi_wext(we, "wlan0").as_deref(), Some("q70/-40"));
        assert_eq!(wifi_wext(we, "wlan1"), None);
    }

    #[test]
    fn finds_carplayd_and_skips_zombies() {
        let r = tree("pid");
        put(&r, "proc/700/comm", "carplayd\n");
        put(&r, "proc/700/stat", &pstat("carplayd", "Z", 0, 0));
        put(&r, "proc/701/comm", "carplay_App\n");
        put(&r, "proc/701/stat", &pstat("carplay_App", "S", 1, 1));
        assert_eq!(find_pid(&r, "carplayd"), None);
        put(&r, "proc/702/comm", "carplayd\n");
        put(&r, "proc/702/stat", &pstat("carplayd", "S", 1, 1));
        assert_eq!(find_pid(&r, "carplayd"), Some(702));
        assert_eq!(find_pid(Path::new("/nonexistent-wcpd-root"), "carplayd"), None);
        let _ = fs::remove_dir_all(&r);
    }

    #[test]
    fn formats_a_line_with_nothing_known() {
        let k = Tick::default();
        let s = format_tick(&k);
        assert!(s.starts_with("stat t=0 fps_in=0.0 fps_out=0.0 drop=0 mbit=0.00 rewrap_us=-/- write_us=-/- gap_ms=- wait=- block=- "), "{s}");
        assert!(s.ends_with("cpu=- wcpd=- carplayd=- load=- tot=0/0/0"), "{s}");
        assert!(!s.contains("wifi="));
    }

    #[test]
    fn formats_a_line() {
        let d = Snap { frames: 118, bad: 2, out: 118, bytes: 2_000_000, wait_ns: 1_400_000_000, rewrap_ns: 118 * 812_000, write_ns: 118 * 95_000, aud_in: 250, aud_out: 100, aud_bad: 1, hid: 4, fb: 1, ..Default::default() };
        let total = Snap { frames: 7178, bad: 2, out: 7178, ..Default::default() };
        let k = Tick {
            t: 124.0,
            secs: 2.0,
            d,
            total,
            rewrap_max_ns: 2_950_000,
            write_max_ns: 14_100_000,
            gap_max_ns: 48_700_000,
            stall: None,
            cpu: Some(63.4),
            wcpd: Some(18.0),
            carplayd: Some(35.2),
            load: Some("1.32".into()),
            wifi: Some("60%/VHT1SS_MCS7/VHT1SS_MCS8".into()),
            ..Default::default()
        };
        assert_eq!(
            format_tick(&k),
            "stat t=124 fps_in=60.0 fps_out=59.0 drop=2 mbit=8.00 rewrap_us=812/2950 write_us=95/14100 gap_ms=48 wait=70% block=1% aud_in=125 aud_out=50 aud_bad=1 hid=4 fb=1 cpu=63% wcpd=18% carplayd=35% load=1.32 wifi=60%/VHT1SS_MCS7/VHT1SS_MCS8 tot=7180/7178/2"
        );
    }

    /// The `opus` preset adds the codec fields before `tot=`; the summary gets its codec part only then too.
    #[test]
    fn codec_fields_only_with_a_codec() {
        let d = Snap { dec: 94, dec_bad: 1, dec_ns: 94 * 310_000, enc: 100, enc_ns: 100 * 205_000, plc: 2, under: 1, rtcp: 3, ..Default::default() };
        let mut k = Tick { t: 4.0, secs: 2.0, d, codec: true, dec_max_ns: 900_000, enc_max_ns: 400_000, ..Default::default() };
        let line = format_tick(&k);
        assert!(line.ends_with(" load=- dec=94/1 dec_us=310/900 enc=100/0 enc_us=205/400 plc=2 under=1 rtcp=3 tot=0/0/0"), "{line}");
        k.codec = false;
        assert!(!format_tick(&k).contains("dec="));
        let st = Stats::default();
        assert!(!format_summary(&st).contains("decoder"));
        st.codec_active.store(true, Ordering::Relaxed);
        st.dec_pkts.store(10, Ordering::Relaxed);
        st.dec_ns.store(10 * 500_000, Ordering::Relaxed);
        st.worst_dec_ns.store(2_000_000, Ordering::Relaxed);
        assert!(format_summary(&st).ends_with("; audio decoder 10 packets, 0 failed, avg 500 us max 2000 us; encoder 0 packets, 0 failed, avg - us max 0 us; concealed 0; underruns 0; RTCP 0"), "{}", format_summary(&st));
    }

    /// The sampler against a fake /proc: CPU deltas (one core = 100 %), carplayd found, Wi-Fi read on the
    /// first interval, counters turned into deltas and maxima swapped out; unreadable files give `-`.
    #[test]
    fn sampler_with_fake_proc() {
        let r = tree("sampler");
        put(&r, "proc/stat", "cpu  100 0 100 800 0 0 0 0\ncpu0 50 0 50 400 0 0 0 0\ncpu1 50 0 50 400 0 0 0 0\n");
        put(&r, "proc/self/stat", &pstat("wcpd", "S", 10, 10));
        put(&r, "proc/812/comm", "carplayd\n");
        put(&r, "proc/812/stat", &pstat("carplayd", "S", 100, 0));
        put(&r, "proc/loadavg", "0.50 0.40 0.30 1/80 900\n");
        put(&r, "proc/net/rtl8821cu/wlan0/sta_tp_info", "tx_rate : MCS7(S)  rx_rate : MCS5, rx_rate_bmc : OFDM_6M, rssi : 44 %\n");
        let st = Stats::default();
        st.screen_frames.store(5, Ordering::Relaxed);
        let mut s = Sampler::new(&r, "wlan0", &st);
        assert_eq!(s.carplayd_pid(), Some(812));
        assert_eq!(s.wifi_source(), "/proc/net/rtl8821cu/wlan0/sta_tp_info");
        // 2 CPUs, 1000 jiffies more in total (500 per core): 400 busy; wcpd +50, carplayd +250
        put(&r, "proc/stat", "cpu  300 0 300 1400 0 0 0 0\ncpu0 150 0 150 700 0 0 0 0\ncpu1 150 0 150 700 0 0 0 0\n");
        put(&r, "proc/self/stat", &pstat("wcpd", "S", 40, 30));
        put(&r, "proc/812/stat", &pstat("carplayd", "S", 300, 50));
        st.screen_frames.store(65, Ordering::Relaxed);
        st.screen_out.store(60, Ordering::Relaxed);
        st.rewrap_max_ns.store(3_000_000, Ordering::Relaxed);
        let k = s.tick(&st);
        assert_eq!(k.d.frames, 60);
        assert_eq!(k.total.frames, 65);
        assert_eq!(k.rewrap_max_ns, 3_000_000);
        assert_eq!(st.rewrap_max_ns.load(Ordering::Relaxed), 0, "interval maximum swapped out");
        assert_eq!(st.worst_rewrap_ns.load(Ordering::Relaxed), 3_000_000);
        assert_eq!(k.cpu.map(|v| v.round()), Some(40.0));
        assert_eq!(k.wcpd.map(|v| v.round()), Some(10.0));
        assert_eq!(k.carplayd.map(|v| v.round()), Some(50.0));
        assert_eq!(k.load.as_deref(), Some("0.50"));
        assert_eq!(k.wifi.as_deref(), Some("44%/MCS7/MCS5"));
        let line = format_tick(&k);
        assert!(line.contains(" cpu=40% wcpd=10% carplayd=50% load=0.50 wifi=44%/MCS7/MCS5 tot=65/60/0"), "{line}");
        // second interval: no new jiffies (no division by zero), carplayd gone, files missing, no Wi-Fi read
        fs::remove_dir_all(r.join("proc/812")).unwrap();
        fs::remove_file(r.join("proc/loadavg")).unwrap();
        let k = s.tick(&st);
        assert_eq!((k.cpu, k.wcpd, k.carplayd, k.load.as_deref(), k.wifi.as_deref()), (None, None, None, None, None));
        assert_eq!(k.d, Snap::default());
        assert!(format_tick(&k).contains("fps_in=0.0"));
        // a root without anything at all
        let mut e = Sampler::new(Path::new("/nonexistent-wcpd-root"), "wlan0", &st);
        assert_eq!(e.wifi_source(), "none");
        let k = e.tick(&st);
        assert_eq!(k.wifi.as_deref(), Some("-"));
        let _ = fs::remove_dir_all(&r);
    }

    /// A freeze: no frame completes, so `wait`/`block` stay 0; `now=` says which side the screen thread waits for,
    /// and `gap_ms` grows from the last video frame.
    #[test]
    fn freeze_shows_what_the_screen_thread_waits_for() {
        use super::super::media::PHASE_NONE;
        let Some(start) = Instant::now().checked_sub(Duration::from_secs(10)) else { return };
        let st = Stats { start, ..Default::default() };
        let mut s = Sampler::new(Path::new("/nonexistent-wcpd-root"), "wlan0", &st);
        st.first_video_ns.store(1_000_000_000 + 1, Ordering::Relaxed);
        st.last_video_ns.store(3_900_000_000, Ordering::Relaxed);
        st.phase_since_ns.store(4_000_000_000, Ordering::Relaxed);
        st.phase.store(PHASE_RADIO, Ordering::Relaxed);
        let k = s.tick(&st);
        let (w, n) = k.stall.unwrap();
        assert_eq!(w, "radio");
        assert!((5_900_000_000..7_000_000_000).contains(&n), "{n}");
        assert!(k.gap_max_ns >= 6_000_000_000, "gap counts from the last frame ({})", k.gap_max_ns);
        let line = format_tick(&k);
        assert!(line.contains(" block=0% now=radio:6.") && line.contains(" fps_in=0.0 "), "{line}");
        assert_eq!(st.worst_gap_ns.load(Ordering::Relaxed), 0, "an ongoing pause is not the session's longest gap");
        st.phase.store(PHASE_PHONE, Ordering::Relaxed);
        assert_eq!(s.tick(&st).stall.map(|x| x.0), Some("phone"));
        // a fresh wait (under 0.5 s) and no stream at all: no now= field
        st.phase_since_ns.store(super::super::media::ns(st.start.elapsed()), Ordering::Relaxed);
        assert!(!format_tick(&s.tick(&st)).contains("now="));
        st.phase.store(PHASE_NONE, Ordering::Relaxed);
        st.phase_since_ns.store(0, Ordering::Relaxed);
        assert_eq!(s.tick(&st).stall, None);
    }

    /// "lowest" counts only intervals that carried video: a pause (CarPlay in the background) is not 0 fps.
    #[test]
    fn lowest_fps_ignores_intervals_without_video() {
        let st = Stats::default();
        st.first_video_ns.store(1, Ordering::Relaxed);
        let mut s = Sampler::new(Path::new("/nonexistent-wcpd-root"), "wlan0", &st);
        std::thread::sleep(Duration::from_millis(100));
        st.screen_frames.store(3, Ordering::Relaxed);
        s.tick(&st);
        let w = st.worst_fps10.load(Ordering::Relaxed);
        assert!(w > 1, "an interval with frames sets the lowest rate ({w})");
        std::thread::sleep(Duration::from_millis(20));
        s.tick(&st);
        assert_eq!(st.worst_fps10.load(Ordering::Relaxed), w, "an empty interval leaves it alone");
    }

    #[test]
    fn summary_with_and_without_video() {
        let st = Stats::default();
        let s = format_summary(&st);
        assert!(s.contains("video 0 s; frames in 0 out 0 dropped 0; avg 0.0 fps, 0.00 Mbit/s; lowest -; rewrap avg - us"), "{s}");
        st.screen_frames.store(200, Ordering::Relaxed);
        st.screen_out.store(200, Ordering::Relaxed);
        st.first_video_ns.store(1, Ordering::Relaxed);
        st.last_video_ns.store(4_000_000_000, Ordering::Relaxed);
        st.worst_fps10.store(48 + 1, Ordering::Relaxed);
        st.gap_max_ns.store(250_000_000, Ordering::Relaxed);
        st.worst_gap_ns.store(100_000_000, Ordering::Relaxed);
        let s = format_summary(&st);
        assert!(s.contains("frames in 200 out 200 dropped 0; avg 50.0 fps"), "{s}");
        assert!(s.contains("lowest 4.8 fps"), "{s}");
        assert!(s.contains("longest gap 250 ms"), "{s}");
    }
}
