//! The radio's own load during a card test (`wcpd --load-log <file>`, started by run.sh for the whole test boot, also
//! when no dongle is plugged in). NOT RUN ON THE REAL RADIO YET. Owner's sheet: docs/car/WCPFULL-STEPS.md "Load log".
//!
//! Purpose: measure the stock radio (FM, USB music, cable CarPlay, and our parts when they run) on its real CPU, an
//! i.MX6 Solo (one Cortex-A9). Emulator numbers say nothing about it.
//!
//! What it writes (to RAM, `/tmp/wcp/load.log`; run.sh copies it to the card as `wcp-load.txt`; this program never
//! writes anywhere else):
//! - once at the start: `/proc/cpuinfo`, `/proc/meminfo`, `/proc/mounts`, free space of `/`, `/opt`, `/pss1`,
//!   `/pss2`, `/tmp` (statvfs) and the whole process list with RSS;
//! - every 10 s one `load` line: uptime, total CPU % with its user/system/iowait/irq/softirq split (from `/proc/stat`),
//!   load average, memory (MemTotal, MemFree, Buffers, Cached; the 3.0 kernel has no MemAvailable; swap only if
//!   there is any), our RAM disk's use (`wcpram=used/size`, `/tmp/wcp`), the radio's own `/tmp` use (`tmp=used/size`)
//!   and the 5 busiest processes of those 10 s (name[pid]:CPU %:RSS);
//! - at the end (TERM or INT): a `summary` (min/avg/max total CPU, memory, the most `wcpram` and `tmp` used, and the
//!   busiest processes of the whole test).
//!
//! `wcpram=`/`tmp=`: statvfs, used = (blocks - bfree) x frsize, size = blocks x frsize, in kB. Only for a folder that
//! is its own mount: `/tmp/wcp` must sit on another device (`stat` st_dev) than `/tmp`, and `/tmp` on another than
//! `/`; else (or if unreadable) `-`. st_dev, not statvfs's f_fsid: the 3.0 kernel's tmpfs and ramfs leave f_fsid 0,
//! so two tmpfs mounts would look the same. On the radio `/tmp` is a 5 MiB tmpfs of its own, and our 24 MiB RAM
//! disk keeps our files out of it.
//!
//! Low overhead on purpose: no threads, no child processes; per sample one read of `/proc/stat`, `/proc/uptime`,
//! `/proc/loadavg`, `/proc/meminfo` and one `/proc/<pid>/stat` per process (RSS is in it), into one reused buffer;
//! between samples it sleeps in `sigtimedwait` (TERM/INT blocked), so a stop wakes it at once and nothing else does.
//! `cpu=` vs `procs=`: the 3.0 kernel fills `/proc/stat` by charging each timer tick to whatever runs at that moment,
//! while `/proc/<pid>/stat` scales each process's utime/stime to its exact scheduler run time. Work that runs between
//! ticks is missed by the first. Seen in the emulator (15 Dec 2026, raw counters over 10 s): `/proc/stat` busy 46 of
//! 999 ticks, `hmi` alone 73. So each line also carries `procs=` (all processes' ticks together, % of all CPU time);
//! when they differ, `procs=` is the better number (processes that start and end between samples are missed).
//! CPU % of a process: its utime+stime ticks over the interval against the interval's total ticks of one CPU (one
//! core = 100 %; the radio has one). Processes are told apart by pid and start time (a reused pid is a new process).
//! A process that starts and ends between two samples is not seen.
//!
//! `WCP_LOAD_ROOT` (unit tests only) reads `<root>/proc/...` instead of `/proc/...`.
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::path::Path;

/// Seconds between two samples.
pub const EVERY_SECS: i64 = 10;
/// The log stops taking sample lines beyond this size (it lives on our 24 MiB RAM disk `/tmp/wcp`). 20 minutes
/// are about 45 KB; the summary is always written.
const MAX_BYTES: u64 = 1 << 20;
/// Processes that ended are remembered for the summary only if they used CPU, and at most this many.
const MAX_GONE: usize = 256;
/// Lines in the summary's list of busiest processes.
const SUMMARY_TOP: usize = 10;
/// Processes in each sample line.
const LINE_TOP: usize = 5;
/// Free space is reported for these folders at the start.
const SPACE: [&str; 6] = ["/", "/opt", "/pss1", "/pss2", "/tmp", "/tmp/wcp"];

// ---------- parsers (each takes the text of one /proc file) ----------

/// The `cpu ` line of `/proc/stat`, in ticks. Fields a kernel does not have are 0 (the radio's 3.0 kernel has 8;
/// older ones 7 or fewer; at least user, nice, system, idle are needed).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Cpu {
    pub user: u64,
    pub nice: u64,
    pub system: u64,
    pub idle: u64,
    pub iowait: u64,
    pub irq: u64,
    pub softirq: u64,
    pub steal: u64,
}

impl Cpu {
    /// All ticks (guest time is already inside user/nice).
    pub fn total(&self) -> u64 {
        self.user + self.nice + self.system + self.idle + self.iowait + self.irq + self.softirq + self.steal
    }
    fn minus(&self, o: &Cpu) -> Cpu {
        Cpu {
            user: self.user.saturating_sub(o.user),
            nice: self.nice.saturating_sub(o.nice),
            system: self.system.saturating_sub(o.system),
            idle: self.idle.saturating_sub(o.idle),
            iowait: self.iowait.saturating_sub(o.iowait),
            irq: self.irq.saturating_sub(o.irq),
            softirq: self.softirq.saturating_sub(o.softirq),
            steal: self.steal.saturating_sub(o.steal),
        }
    }
}

/// `/proc/stat`: the all-CPU line and the number of CPUs (`cpuN` lines).
pub fn parse_cpu(s: &str) -> Option<(Cpu, u64)> {
    let line = s.lines().find(|l| l.starts_with("cpu "))?;
    let mut v = [0u64; 8];
    let mut n = 0;
    for (i, x) in line.split_whitespace().skip(1).take(8).enumerate() {
        v[i] = x.parse().ok()?;
        n = i + 1;
    }
    if n < 4 {
        return None;
    }
    let cpus = s.lines().filter(|l| l.starts_with("cpu") && l.as_bytes().get(3).is_some_and(u8::is_ascii_digit)).count() as u64;
    let c = Cpu { user: v[0], nice: v[1], system: v[2], idle: v[3], iowait: v[4], irq: v[5], softirq: v[6], steal: v[7] };
    Some((c, cpus.max(1)))
}

/// One `/proc/<pid>/stat`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Task<'a> {
    pub pid: u32,
    /// `comm` (at most 15 characters; may hold spaces and brackets).
    pub name: &'a str,
    pub state: char,
    pub ppid: u32,
    /// utime + stime of all threads.
    pub ticks: u64,
    pub threads: u64,
    /// Start time in ticks after boot (tells a reused pid apart).
    pub start: u64,
    pub rss_pages: u64,
}

/// `/proc/<pid>/stat`. The name is everything between the first `(` and the last `)`, so names with spaces or
/// brackets parse. None if the line is cut or not a number where one belongs.
pub fn parse_task(s: &str) -> Option<Task<'_>> {
    let open = s.find('(')?;
    let close = s.rfind(')')?;
    if close < open {
        return None;
    }
    let pid = s[..open].trim().parse().ok()?;
    let name = &s[open + 1..close];
    let mut f = s[close + 1..].split_whitespace();
    // after the name: state(0) ppid(1) pgrp session tty_nr tpgid flags minflt cminflt majflt cmajflt utime(11)
    // stime(12) cutime cstime priority nice num_threads(17) itrealvalue starttime(19) vsize rss(21)
    let mut v = [0u64; 22];
    let state = f.next()?.chars().next()?;
    for (i, slot) in v.iter_mut().enumerate().skip(1) {
        let x = f.next()?;
        // only the fields used here must be numbers (tty_nr etc. can be negative)
        if matches!(i, 1 | 11 | 12 | 17 | 19 | 21) {
            *slot = x.parse().ok()?;
        }
    }
    Some(Task { pid, name, state, ppid: v[1] as u32, ticks: v[11] + v[12], threads: v[17], start: v[19], rss_pages: v[21] })
}

/// `/proc/meminfo`, in kB.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Mem {
    pub total: u64,
    pub free: u64,
    pub buffers: u64,
    pub cached: u64,
    pub swap_total: u64,
    pub swap_free: u64,
}

pub fn parse_mem(s: &str) -> Option<Mem> {
    let mut m = Mem::default();
    let mut seen = 0;
    for l in s.lines() {
        let Some((k, rest)) = l.split_once(':') else { continue };
        let Some(v) = rest.split_whitespace().next().and_then(|x| x.parse::<u64>().ok()) else { continue };
        let slot = match k.trim() {
            "MemTotal" => &mut m.total,
            "MemFree" => &mut m.free,
            "Buffers" => &mut m.buffers,
            "Cached" => &mut m.cached,
            "SwapTotal" => &mut m.swap_total,
            "SwapFree" => &mut m.swap_free,
            _ => continue,
        };
        *slot = v;
        seen += 1;
    }
    (seen > 0 && m.total > 0).then_some(m)
}

/// `/proc/loadavg`: "1.20,0.95,0.80" and "running/total" tasks.
pub fn parse_loadavg(s: &str) -> Option<(String, String)> {
    let f: Vec<&str> = s.split_whitespace().collect();
    if f.len() < 4 || f[..3].iter().any(|x| x.parse::<f32>().is_err()) {
        return None;
    }
    Some((format!("{},{},{}", f[0], f[1], f[2]), f[3].to_string()))
}

/// `/proc/uptime`: seconds since boot.
pub fn parse_uptime(s: &str) -> Option<f64> {
    s.split_whitespace().next()?.parse().ok()
}

/// A process name for a log line: characters that separate fields there (white space, `,` `:` `/` `=`) become `_`.
pub fn clean(name: &str) -> String {
    name.chars().map(|c| if c.is_whitespace() || matches!(c, ',' | ':' | '/' | '=') || c.is_control() { '_' } else { c }).collect()
}

fn pct(part: u64, whole: u64) -> f64 {
    if whole == 0 {
        0.0
    } else {
        part as f64 * 100.0 / whole as f64
    }
}

// ---------- the sampler ----------

struct Proc {
    start: u64,
    name: String,
    last: u64,
    /// ticks used while logged (sum of the intervals)
    used: u64,
    max_pct: f64,
    max_rss_kb: u64,
    seen: bool,
}

/// One process as one sample saw it (fixed size: the per-sample table needs no allocation).
#[derive(Clone, Copy)]
struct Seen {
    pid: u32,
    ticks: u64,
    start: u64,
    rss_kb: u64,
    name: [u8; 16],
    nlen: u8,
}

impl Seen {
    fn name(&self) -> String {
        clean(&String::from_utf8_lossy(&self.name[..self.nlen as usize]))
    }
}

/// One interval's numbers.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Sample {
    pub up: Option<f64>,
    /// total busy % (all but idle and iowait), then usr (user+nice), sys, io, irq, sirq
    pub cpu: Option<[f64; 6]>,
    /// all processes together, % of all CPU time (from their own run time, see the module notes)
    pub procs: Option<f64>,
    pub load: Option<(String, String)>,
    pub mem: Option<Mem>,
    /// our RAM disk `/tmp/wcp`: used kB, size kB; None = not its own mount or unreadable
    pub wcpram: Option<(u64, u64)>,
    /// the radio's `/tmp`: used kB, size kB; None = not its own mount or unreadable
    pub tmp: Option<(u64, u64)>,
    /// name, pid, CPU % (one core = 100), RSS kB; busiest first, only processes that used CPU
    pub top: Vec<(String, u32, f64, u64)>,
}

pub struct Sampler {
    /// "" for the real /proc, else the test root (no trailing '/')
    root: String,
    proc_dir: std::ffi::CString,
    /// `<root>/tmp/wcp`, `<root>/tmp`, `<root>/` (made once; statvfs/stat need C strings)
    wcp_dir: std::ffi::CString,
    tmp_dir: std::ffi::CString,
    root_dir: std::ffi::CString,
    buf: Vec<u8>,
    path: String,
    seen: Vec<Seen>,
    page_kb: u64,
    hz: u64,
    cpu: Option<(Cpu, u64)>,
    procs: HashMap<u32, Proc>,
    gone: Vec<Proc>,
    // summary
    n: u64,
    cpu_min: f64,
    cpu_max: f64,
    cpu_max_up: f64,
    sums: [f64; 6],
    procs_n: u64,
    procs_min: f64,
    procs_max: f64,
    procs_max_up: f64,
    procs_sum: f64,
    ticks_logged: u64,
    first_up: Option<f64>,
    last_up: Option<f64>,
    free_min: u64,
    free_max: u64,
    free_sum: u64,
    mem_n: u64,
    cached_min: u64,
    load_max: (f32, f64),
    /// most used seen (used kB, size kB at that moment)
    wcpram_max: Option<(u64, u64)>,
    tmp_max: Option<(u64, u64)>,
}

impl Sampler {
    pub fn new(root: &Path) -> Sampler {
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        let r = root.to_string_lossy().trim_end_matches('/').to_string();
        Sampler {
            proc_dir: std::ffi::CString::new(format!("{r}/proc")).unwrap_or_default(),
            wcp_dir: std::ffi::CString::new(format!("{r}/tmp/wcp")).unwrap_or_default(),
            tmp_dir: std::ffi::CString::new(format!("{r}/tmp")).unwrap_or_default(),
            root_dir: std::ffi::CString::new(format!("{r}/")).unwrap_or_default(),
            root: r,
            buf: Vec::with_capacity(4096),
            path: String::with_capacity(96),
            seen: Vec::with_capacity(256),
            page_kb: if page > 0 { page as u64 / 1024 } else { 4 },
            hz: if hz > 0 { hz as u64 } else { 100 },
            cpu: None,
            procs: HashMap::with_capacity(256),
            gone: Vec::new(),
            n: 0,
            cpu_min: f64::MAX,
            cpu_max: 0.0,
            cpu_max_up: 0.0,
            sums: [0.0; 6],
            procs_n: 0,
            procs_min: f64::MAX,
            procs_max: 0.0,
            procs_max_up: 0.0,
            procs_sum: 0.0,
            ticks_logged: 0,
            first_up: None,
            last_up: None,
            free_min: u64::MAX,
            free_max: 0,
            free_sum: 0,
            mem_n: 0,
            cached_min: u64::MAX,
            load_max: (-1.0, 0.0),
            wcpram_max: None,
            tmp_max: None,
        }
    }

    /// Reads `<root>/<rel>` into the shared buffer; false if it cannot be read. One path buffer, one data buffer.
    fn load(&mut self, rel: &str) -> bool {
        self.path.clear();
        self.path.push_str(&self.root);
        self.path.push('/');
        self.path.push_str(rel);
        self.read_path()
    }
    fn read_path(&mut self) -> bool {
        self.buf.clear();
        match File::open(&self.path) {
            Ok(mut f) => f.read_to_end(&mut self.buf).is_ok(),
            Err(_) => false,
        }
    }
    fn text(&self) -> &str {
        std::str::from_utf8(&self.buf).unwrap_or("")
    }
    fn read_string(&mut self, rel: &str) -> Option<String> {
        self.load(rel).then(|| String::from_utf8_lossy(&self.buf).into_owned())
    }

    /// The process table now, into `self.seen` (zombies skipped): one readdir of /proc (libc, no allocation per
    /// entry) and one /proc/<pid>/stat read per process.
    fn scan(&mut self) {
        self.seen.clear();
        let dir = unsafe { libc::opendir(self.proc_dir.as_ptr()) };
        if dir.is_null() {
            return;
        }
        loop {
            let e = unsafe { libc::readdir(dir) };
            if e.is_null() {
                break;
            }
            let name = unsafe { std::ffi::CStr::from_ptr((*e).d_name.as_ptr()) }.to_bytes();
            if name.is_empty() || !name.iter().all(u8::is_ascii_digit) || name.len() > 10 {
                continue;
            }
            self.path.clear();
            self.path.push_str(&self.root);
            self.path.push_str("/proc/");
            self.path.push_str(std::str::from_utf8(name).unwrap_or("0"));
            self.path.push_str("/stat");
            if !self.read_path() {
                continue;
            }
            let Some(t) = parse_task(std::str::from_utf8(&self.buf).unwrap_or("")) else { continue };
            if t.state == 'Z' {
                continue;
            }
            let mut n = Seen { pid: t.pid, ticks: t.ticks, start: t.start, rss_kb: t.rss_pages * self.page_kb, name: [0; 16], nlen: 0 };
            let b = t.name.as_bytes();
            let k = b.len().min(16);
            n.name[..k].copy_from_slice(&b[..k]);
            n.nlen = k as u8;
            self.seen.push(n);
        }
        unsafe { libc::closedir(dir) };
    }

    /// The start block: process list (pid ppid state threads rss name), sorted by pid. Also takes the baseline.
    pub fn start_block(&mut self, out: &mut String) {
        use std::fmt::Write as _;
        if let Some(c) = self.read_string("proc/cpuinfo") {
            let _ = writeln!(out, "== cpuinfo: {}", crate::translate::stats::cpuinfo_brief(&c));
            for l in c.lines().filter(|l| !l.trim().is_empty()) {
                let _ = writeln!(out, "  {l}");
            }
        } else {
            out.push_str("== cpuinfo: unreadable\n");
        }
        for (title, rel) in [("meminfo", "proc/meminfo"), ("mounts", "proc/mounts")] {
            match self.read_string(rel) {
                Some(t) => {
                    let _ = writeln!(out, "== {title}");
                    for l in t.lines() {
                        let _ = writeln!(out, "  {l}");
                    }
                }
                None => {
                    let _ = writeln!(out, "== {title}: unreadable");
                }
            }
        }
        out.push_str("== free space (kB): folder size used free-for-users\n");
        for d in SPACE {
            let _ = writeln!(out, "  {d} {}", space(&self.root, d));
        }
        // the start list wants ppid, state and threads too: its own pass (once)
        let mut list: Vec<(u32, u32, char, u64, u64, String)> = Vec::new();
        self.scan();
        for i in 0..self.seen.len() {
            let n = self.seen[i];
            self.load(&format!("proc/{}/stat", n.pid));
            if let Some(t) = parse_task(self.text()) {
                list.push((n.pid, t.ppid, t.state, t.threads, n.rss_kb, n.name()));
            }
        }
        list.sort_unstable_by_key(|x| x.0);
        let total_rss: u64 = list.iter().map(|x| x.4).sum();
        let _ = writeln!(out, "== processes: {} (zombies not listed), RSS together {} kB; pid ppid state threads rss_kB name", list.len(), total_rss);
        for (pid, ppid, st, th, rss, name) in &list {
            let _ = writeln!(out, "  {pid} {ppid} {st} {th} {rss} {name}");
        }
        for i in 0..self.seen.len() {
            let n = self.seen[i];
            self.procs.insert(n.pid, Proc { start: n.start, name: n.name(), last: n.ticks, used: 0, max_pct: 0.0, max_rss_kb: n.rss_kb, seen: true });
        }
        self.load("proc/stat");
        self.cpu = parse_cpu(self.text());
        self.load("proc/uptime");
        self.first_up = parse_uptime(self.text());
    }

    /// One interval since the last call (or the start block).
    pub fn sample(&mut self) -> Sample {
        let mut s = Sample::default();
        self.load("proc/uptime");
        s.up = parse_uptime(self.text());
        self.load("proc/stat");
        let now = parse_cpu(self.text());
        // ticks of one CPU in this interval: the denominator for processes
        let mut one_cpu = 0;
        let mut all_cpus = 0;
        if let (Some((c1, n)), Some((c0, _))) = (now, self.cpu) {
            let d = c1.minus(&c0);
            let t = d.total();
            if t > 0 {
                let busy = t - d.idle - d.iowait;
                s.cpu = Some([pct(busy, t), pct(d.user + d.nice, t), pct(d.system, t), pct(d.iowait, t), pct(d.irq, t), pct(d.softirq, t)]);
                one_cpu = t / n.max(1);
                all_cpus = t;
                self.ticks_logged += one_cpu;
            }
        }
        if now.is_some() {
            self.cpu = now;
        }
        self.load("proc/loadavg");
        s.load = parse_loadavg(self.text());
        self.load("proc/meminfo");
        s.mem = parse_mem(self.text());
        s.wcpram = own_mount_use(vfs(&self.wcp_dir), vfs(&self.tmp_dir));
        s.tmp = own_mount_use(vfs(&self.tmp_dir), vfs(&self.root_dir));
        // processes
        for p in self.procs.values_mut() {
            p.seen = false;
        }
        self.scan();
        let mut procs_ticks = 0;
        for i in 0..self.seen.len() {
            let Seen { pid, ticks, start, rss_kb: rss, .. } = self.seen[i];
            let fresh = match self.procs.get(&pid) {
                Some(p) => p.start != start,
                None => true,
            };
            if fresh {
                // started after the last sample (or a reused pid): all its ticks are from this interval
                if let Some(old) = self.procs.remove(&pid) {
                    self.retire(old);
                }
                let name = self.seen[i].name();
                self.procs.insert(pid, Proc { start, name, last: 0, used: 0, max_pct: 0.0, max_rss_kb: 0, seen: false });
            }
            let p = self.procs.get_mut(&pid).expect("inserted above");
            let d = ticks.saturating_sub(p.last);
            p.last = ticks;
            p.seen = true;
            p.used += d;
            procs_ticks += d;
            p.max_rss_kb = p.max_rss_kb.max(rss);
            let pc = pct(d, one_cpu);
            if one_cpu > 0 && pc > p.max_pct {
                p.max_pct = pc;
            }
            if d > 0 && one_cpu > 0 {
                s.top.push((p.name.clone(), pid, pc, rss));
            }
        }
        let ended: Vec<u32> = self.procs.iter().filter(|(_, p)| !p.seen).map(|(k, _)| *k).collect();
        for pid in ended {
            if let Some(p) = self.procs.remove(&pid) {
                self.retire(p);
            }
        }
        if all_cpus > 0 {
            s.procs = Some(pct(procs_ticks, all_cpus));
        }
        s.top.sort_by(|a, b| b.2.partial_cmp(&a.2).unwrap_or(std::cmp::Ordering::Equal).then(a.1.cmp(&b.1)));
        s.top.truncate(LINE_TOP);
        self.account(&s);
        s
    }

    /// A process that ended (or whose pid was reused): kept for the summary if it used CPU.
    fn retire(&mut self, p: Proc) {
        if p.used == 0 {
            return;
        }
        self.gone.push(p);
        if self.gone.len() > MAX_GONE {
            // drop the one that used the least
            if let Some(i) = self.gone.iter().enumerate().min_by_key(|(_, p)| p.used).map(|(i, _)| i) {
                self.gone.swap_remove(i);
            }
        }
    }

    fn account(&mut self, s: &Sample) {
        if s.up.is_some() {
            self.last_up = s.up;
        }
        if let Some(c) = s.cpu {
            self.n += 1;
            if c[0] < self.cpu_min {
                self.cpu_min = c[0];
            }
            if c[0] >= self.cpu_max {
                self.cpu_max = c[0];
                self.cpu_max_up = s.up.unwrap_or(0.0);
            }
            for (sum, v) in self.sums.iter_mut().zip(c) {
                *sum += v;
            }
        }
        if let Some(p) = s.procs {
            self.procs_n += 1;
            self.procs_sum += p;
            self.procs_min = self.procs_min.min(p);
            if p >= self.procs_max {
                self.procs_max = p;
                self.procs_max_up = s.up.unwrap_or(0.0);
            }
        }
        if let Some(m) = s.mem {
            self.mem_n += 1;
            self.free_min = self.free_min.min(m.free);
            self.free_max = self.free_max.max(m.free);
            self.free_sum += m.free;
            self.cached_min = self.cached_min.min(m.cached);
        }
        for (max, now) in [(&mut self.wcpram_max, s.wcpram), (&mut self.tmp_max, s.tmp)] {
            if let Some((u, t)) = now {
                if max.is_none_or(|(m, _)| u > m) {
                    *max = Some((u, t));
                }
            }
        }
        if let Some(l) = s.load.as_ref().and_then(|(l, _)| l.split(',').next()?.parse::<f32>().ok()) {
            if l > self.load_max.0 {
                self.load_max = (l, s.up.unwrap_or(0.0));
            }
        }
    }

    /// The end: min/avg/max CPU, memory, and the busiest processes of the whole log.
    pub fn summary(&self) -> String {
        use std::fmt::Write as _;
        let mut o = String::new();
        let span = match (self.first_up, self.last_up) {
            (Some(a), Some(b)) if b >= a => format!("{:.0} s (up {a:.0} to {b:.0})", b - a),
            _ => "unknown time".into(),
        };
        let _ = writeln!(o, "summary samples={} over {span}, every {EVERY_SECS} s", self.n);
        if self.n > 0 {
            let a = |i: usize| self.sums[i] / self.n as f64;
            let _ = writeln!(
                o,
                "summary cpu min/avg/max={:.1}/{:.1}/{:.1}% (max at up={:.0}) avg usr={:.1} sys={:.1} io={:.1} irq={:.1} sirq={:.1}",
                self.cpu_min, a(0), self.cpu_max, self.cpu_max_up, a(1), a(2), a(3), a(4), a(5)
            );
        } else {
            o.push_str("summary cpu: no complete sample\n");
        }
        if self.procs_n > 0 {
            let _ = writeln!(
                o,
                "summary procs (all processes together) min/avg/max={:.1}/{:.1}/{:.1}% (max at up={:.0})",
                self.procs_min,
                self.procs_sum / self.procs_n as f64,
                self.procs_max,
                self.procs_max_up
            );
        }
        if self.mem_n > 0 {
            let _ = writeln!(
                o,
                "summary mem free_kB min/avg/max={}/{}/{} cached_kB min={}",
                self.free_min,
                self.free_sum / self.mem_n,
                self.free_max,
                self.cached_min
            );
        }
        if self.load_max.0 >= 0.0 {
            let _ = writeln!(o, "summary load 1-min max={:.2} at up={:.0}", self.load_max.0, self.load_max.1);
        }
        for (name, what, max) in [("wcpram", "our RAM disk /tmp/wcp", self.wcpram_max), ("tmp", "the radio's /tmp", self.tmp_max)] {
            match max {
                Some((u, t)) => {
                    let _ = writeln!(o, "summary {name} max={u}k of {t}k ({what}, most used in any sample)");
                }
                None => {
                    let _ = writeln!(o, "summary {name} max=- ({what}: never seen as its own mount)");
                }
            }
        }
        let mut all: Vec<(&str, u32, u64, f64, u64, bool)> = Vec::with_capacity(self.procs.len() + self.gone.len());
        for (pid, p) in &self.procs {
            if p.used > 0 {
                all.push((&p.name, *pid, p.used, p.max_pct, p.max_rss_kb, false));
            }
        }
        // ended processes have no pid key any more; 0 marks them
        for p in &self.gone {
            all.push((&p.name, 0, p.used, p.max_pct, p.max_rss_kb, true));
        }
        all.sort_by(|a, b| b.2.cmp(&a.2).then(a.1.cmp(&b.1)));
        let _ = writeln!(
            o,
            "summary busiest processes over the log (CPU seconds, average % of one core over the log, highest {EVERY_SECS}-s %, highest RSS):"
        );
        if all.is_empty() {
            o.push_str("summary   none\n");
        }
        for (name, pid, used, max_pct, rss, ended) in all.into_iter().take(SUMMARY_TOP) {
            let who = if ended { format!("{name} (ended)") } else { format!("{name}[{pid}]") };
            let _ = writeln!(
                o,
                "summary   {who} cpu_s={:.1} avg={:.1}% max={:.1}% rss_max={rss}k",
                used as f64 / self.hz as f64,
                pct(used, self.ticks_logged),
                max_pct
            );
        }
        o
    }
}

/// statvfs of `<root><dir>`: "size used avail" in kB, or "-" (missing or not readable).
fn space(root: &str, dir: &str) -> String {
    let Ok(c) = std::ffi::CString::new(format!("{root}{dir}")) else { return "-".into() };
    let mut v: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut v) } != 0 {
        return "-".into();
    }
    let k = |blocks: u64| blocks.saturating_mul(v.f_frsize as u64) / 1024;
    let (size, free, avail) = (k(v.f_blocks as u64), k(v.f_bfree as u64), k(v.f_bavail as u64));
    format!("{size} {} {avail}", size.saturating_sub(free))
}

/// What one statvfs + stat of a folder gives: device, blocks, free blocks, fragment size.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Vfs {
    pub dev: u64,
    pub blocks: u64,
    pub bfree: u64,
    pub frsize: u64,
}

/// stat + statvfs of a folder, no allocation; None if either fails.
fn vfs(path: &std::ffi::CStr) -> Option<Vfs> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::stat(path.as_ptr(), &mut st) } != 0 {
        return None;
    }
    let mut v: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(path.as_ptr(), &mut v) } != 0 {
        return None;
    }
    #[allow(clippy::unnecessary_cast)]
    Some(Vfs { dev: st.st_dev as u64, blocks: v.f_blocks as u64, bfree: v.f_bfree as u64, frsize: v.f_frsize as u64 })
}

/// Used and size in kB of `dir`, only if it is its own mount (another device than `parent`); else None.
pub fn own_mount_use(dir: Option<Vfs>, parent: Option<Vfs>) -> Option<(u64, u64)> {
    let (d, p) = (dir?, parent?);
    if d.dev == p.dev {
        return None;
    }
    let k = |b: u64| b.saturating_mul(d.frsize) / 1024;
    Some((k(d.blocks.saturating_sub(d.bfree)), k(d.blocks)))
}

/// One `load` line.
pub fn format_sample(s: &Sample) -> String {
    use std::fmt::Write as _;
    let mut o = String::with_capacity(320);
    match s.up {
        Some(u) => {
            let _ = write!(o, "load up={u:.1}");
        }
        None => o.push_str("load up=-"),
    }
    match s.cpu {
        Some(c) => {
            let _ = write!(o, " cpu={:.1}% usr={:.1} sys={:.1} io={:.1} irq={:.1} sirq={:.1}", c[0], c[1], c[2], c[3], c[4], c[5]);
        }
        None => o.push_str(" cpu=-"),
    }
    match s.procs {
        Some(p) => {
            let _ = write!(o, " procs={p:.1}%");
        }
        None => o.push_str(" procs=-"),
    }
    match &s.load {
        Some((l, t)) => {
            let _ = write!(o, " load={l} tasks={t}");
        }
        None => o.push_str(" load=-"),
    }
    match s.mem {
        Some(m) => {
            let _ = write!(o, " mem_kB total={} free={} buf={} cached={}", m.total, m.free, m.buffers, m.cached);
            if m.swap_total > 0 {
                let _ = write!(o, " swapfree={}/{}", m.swap_free, m.swap_total);
            }
        }
        None => o.push_str(" mem=-"),
    }
    for (name, v) in [(" wcpram=", s.wcpram), (" tmp=", s.tmp)] {
        o.push_str(name);
        match v {
            Some((u, t)) => {
                let _ = write!(o, "{u}k/{t}k");
            }
            None => o.push('-'),
        }
    }
    o.push_str(" top=");
    if s.top.is_empty() {
        o.push('-');
    }
    for (i, (name, pid, pc, rss)) in s.top.iter().enumerate() {
        let _ = write!(o, "{}{name}[{pid}]:{pc:.1}%:{rss}k", if i > 0 { "," } else { "" });
    }
    o.push('\n');
    o
}

/// `wcpd --load-log <file>`: runs until TERM or INT, then writes the summary and exits 0.
pub fn run(file: &str) -> ! {
    // TERM/INT are blocked and taken with sigtimedwait: the 10 s wait ends at once on a stop, and no handler,
    // thread or timer runs in between.
    let mut set: libc::sigset_t = unsafe { std::mem::zeroed() };
    unsafe {
        libc::sigemptyset(&mut set);
        libc::sigaddset(&mut set, libc::SIGTERM);
        libc::sigaddset(&mut set, libc::SIGINT);
        libc::sigprocmask(libc::SIG_BLOCK, &set, std::ptr::null_mut());
    }
    let mut out = match OpenOptions::new().create(true).append(true).open(file) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("load log: cannot open {file}: {e}");
            std::process::exit(2);
        }
    };
    let root = std::env::var("WCP_LOAD_ROOT").ok().filter(|r| !r.is_empty()).unwrap_or_else(|| "/".into());
    let mut sm = Sampler::new(Path::new(&root));
    let mut head = format!(
        "== wcpd load log, pid {}, one line every {EVERY_SECS} s until the end of the test. cpu=% of all CPU time (busy = all but idle and iowait), \
         usr/sys/io/irq/sirq = its parts, both from /proc/stat, which the 3.0 kernel counts by sampling at each timer tick and \
         which can read low; procs=% of all CPU time used by all processes together, from each process's own run time \
         (/proc/<pid>/stat): if the two differ, trust procs. wcpram = our RAM disk /tmp/wcp used/size, tmp = the radio's own /tmp \
         used/size (kB; - = not its own mount). top = the 5 busiest processes of the interval, name[pid]:% of one core:RSS. Emulator numbers mean nothing.\n",
        std::process::id()
    );
    sm.start_block(&mut head);
    head.push_str("== samples\n");
    let mut written = head.len() as u64;
    let _ = out.write_all(head.as_bytes());
    drop(head);
    let mut capped = false;
    loop {
        let ts = libc::timespec { tv_sec: EVERY_SECS as libc::time_t, tv_nsec: 0 };
        let sig = unsafe { libc::sigtimedwait(&set, std::ptr::null_mut(), &ts) };
        if sig == libc::SIGTERM || sig == libc::SIGINT {
            break;
        }
        if sig == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        let line = format_sample(&sm.sample());
        if written + line.len() as u64 <= MAX_BYTES {
            written += line.len() as u64;
            let _ = out.write_all(line.as_bytes());
        } else if !capped {
            capped = true;
            let _ = out.write_all(b"== the log is full (1 MiB): no more sample lines; the summary still follows\n");
        }
    }
    let _ = out.write_all(format!("== end (stop signal)\n{}", sm.summary()).as_bytes());
    let _ = out.flush();
    std::process::exit(0);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;

    // /proc/stat as the radio's 3.0.35 kernel writes it on one CPU: 7 numbers after "cpu" in this sample (no steal,
    // no guest), then the cpu0 line and the rest.
    const STAT_30: &str = "cpu  1000 20 500 8000 100 5 75\ncpu0 1000 20 500 8000 100 5 75\nintr 123 0 0\nctxt 4567\nbtime 1700000000\nprocesses 900\nprocs_running 1\nprocs_blocked 0\n";

    fn pstat(pid: u32, name: &str, state: &str, ppid: u32, ut: u64, st: u64, threads: u64, start: u64, rss: u64) -> String {
        format!("{pid} ({name}) {state} {ppid} {pid} {pid} 0 -1 4202752 100 0 0 0 {ut} {st} 0 0 20 0 {threads} 0 {start} 12345678 {rss} 4294967295 32768 2465972 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0\n")
    }

    #[test]
    fn parses_proc_stat_of_the_3_0_kernel() {
        let (c, n) = parse_cpu(STAT_30).unwrap();
        assert_eq!(n, 1);
        assert_eq!(c, Cpu { user: 1000, nice: 20, system: 500, idle: 8000, iowait: 100, irq: 5, softirq: 75, steal: 0 });
        assert_eq!(c.total(), 9700);
        // a newer kernel's 10 numbers, two CPUs
        let (c, n) = parse_cpu("cpu  10 0 10 80 1 2 3 4 5 6\ncpu0 5 0 5 40 0 1 1 2 0 0\ncpu1 5 0 5 40 1 1 2 2 0 0\n").unwrap();
        assert_eq!((c.steal, c.total(), n), (4, 110, 2));
        // only the four oldest fields
        assert_eq!(parse_cpu("cpu  1 2 3 4\n").unwrap().0.total(), 10);
        assert_eq!(parse_cpu("cpu  1 2 3\n"), None);
        assert_eq!(parse_cpu("cpu  1 x 3 4\n"), None);
        assert_eq!(parse_cpu("intr 1\n"), None);
        assert_eq!(parse_cpu(""), None);
    }

    #[test]
    fn parses_process_stat_with_odd_names() {
        let t = pstat(812, "carplayd", "S", 1, 300, 45, 9, 1234, 3550);
        let t = parse_task(&t).unwrap();
        assert_eq!((t.pid, t.name, t.state, t.ppid, t.ticks, t.threads, t.start, t.rss_pages), (812, "carplayd", 'S', 1, 345, 9, 1234, 3550));
        // spaces and brackets in the name: the name ends at the LAST ')'
        let s = pstat(77, "a) b (c", "R", 5, 1, 2, 1, 50, 10);
        let t = parse_task(&s).unwrap();
        assert_eq!((t.name, t.state, t.ppid, t.ticks, t.rss_pages), ("a) b (c", 'R', 5, 3, 10));
        let s = pstat(78, "Web Content", "S", 5, 7, 8, 3, 60, 20);
        assert_eq!(parse_task(&s).unwrap().name, "Web Content");
        let s = pstat(79, ")", "S", 5, 7, 8, 3, 60, 20);
        assert_eq!(parse_task(&s).unwrap().name, ")");
        // kernel thread: rss 0
        let s = pstat(9, "kworker/0:1", "S", 2, 0, 12, 1, 3, 0);
        assert_eq!(parse_task(&s).unwrap().rss_pages, 0);
        // zombie: parsed (the sampler skips it)
        assert_eq!(parse_task(&pstat(80, "sh", "Z", 5, 0, 0, 1, 70, 0)).unwrap().state, 'Z');
        // cut lines and garbage
        assert_eq!(parse_task("812 (x) S 1 2"), None);
        assert_eq!(parse_task("garbage"), None);
        assert_eq!(parse_task(") 812 (x"), None);
        assert_eq!(parse_task(""), None);
        assert_eq!(clean("a) b (c"), "a)_b_(c");
        assert_eq!(clean("kworker/0:1"), "kworker_0_1");
        assert_eq!(clean("x,y=z\tw"), "x_y_z_w");
    }

    #[test]
    fn parses_meminfo_loadavg_uptime() {
        // the 3.0 kernel's meminfo: no MemAvailable
        let m = "MemTotal:         503648 kB\nMemFree:           12004 kB\nBuffers:            3020 kB\nCached:            80112 kB\nSwapCached:            0 kB\nActive:           200000 kB\nSwapTotal:             0 kB\nSwapFree:              0 kB\n";
        assert_eq!(parse_mem(m), Some(Mem { total: 503648, free: 12004, buffers: 3020, cached: 80112, swap_total: 0, swap_free: 0 }));
        let m2 = "MemTotal: 1000 kB\nMemFree: 10 kB\nSwapTotal: 2048 kB\nSwapFree: 1024 kB\n";
        assert_eq!(parse_mem(m2).unwrap().swap_free, 1024);
        assert_eq!(parse_mem("garbage"), None);
        assert_eq!(parse_mem(""), None);
        assert_eq!(parse_loadavg("1.20 0.95 0.80 2/98 4321\n"), Some(("1.20,0.95,0.80".into(), "2/98".into())));
        assert_eq!(parse_loadavg("1.20 0.95\n"), None);
        assert_eq!(parse_loadavg("x y z 1/2 3\n"), None);
        assert_eq!(parse_uptime("612.34 580.00\n"), Some(612.34));
        assert_eq!(parse_uptime(""), None);
    }

    fn tree(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("wcpd-loadlog-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("proc")).unwrap();
        d
    }
    fn put(root: &Path, rel: &str, s: &str) {
        let p = root.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, s).unwrap();
    }
    fn task(root: &Path, pid: u32, name: &str, state: &str, ticks: u64, start: u64, rss_pages: u64) {
        put(root, &format!("proc/{pid}/stat"), &pstat(pid, name, state, 1, ticks, 0, 1, start, rss_pages));
    }

    #[test]
    fn samples_a_fake_radio() {
        let r = tree("fake");
        put(&r, "proc/cpuinfo", "Processor\t: ARMv7 Processor rev 10 (v7l)\nprocessor\t: 0\nBogoMIPS\t: 790.52\n\nHardware\t: Freescale i.MX 6Quad/DualLite/Solo Sabre-SD Board\n");
        put(&r, "proc/meminfo", "MemTotal: 503648 kB\nMemFree: 20000 kB\nBuffers: 3000 kB\nCached: 80000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n");
        put(&r, "proc/mounts", "rootfs / rootfs rw 0 0\nubi0:rootfs / ubifs rw,relatime 0 0\n");
        put(&r, "proc/uptime", "100.00 90.00\n");
        put(&r, "proc/loadavg", "0.50 0.40 0.30 1/80 900\n");
        put(&r, "proc/stat", "cpu  1000 0 500 8000 100 0 0\ncpu0 1000 0 500 8000 100 0 0\n");
        task(&r, 1, "init", "S", 50, 1, 100);
        task(&r, 300, "hmi", "S", 1000, 500, 7000);
        task(&r, 400, "carplayd", "S", 200, 600, 3500);
        task(&r, 500, "my prog (x)", "S", 10, 700, 50);
        task(&r, 600, "sh", "Z", 0, 800, 0);
        task(&r, 700, "dies", "S", 5, 900, 10);
        let mut sm = Sampler::new(&r);
        sm.page_kb = 4;
        sm.hz = 100;
        let mut head = String::new();
        sm.start_block(&mut head);
        assert!(head.contains("== cpuinfo: 1 processor(s), ARMv7 Processor rev 10 (v7l), BogoMIPS 790.52"), "{head}");
        assert!(head.contains("  MemTotal: 503648 kB") && head.contains("  ubi0:rootfs / ubifs rw,relatime 0 0"), "{head}");
        assert!(head.contains("== processes: 5 (zombies not listed), RSS together 42640 kB"), "{head}");
        assert!(head.contains("  300 1 S 1 28000 hmi\n") && head.contains("  500 1 S 1 200 my_prog_(x)\n"), "{head}");
        assert!(!head.contains(" sh\n"), "zombie listed: {head}");
        assert!(head.contains("== free space (kB)") && head.contains("  /pss1 -\n"), "{head}");

        // 10 s later: 1000 ticks passed on the one CPU; hmi used 300, carplayd 150, "my prog" 0, init 10;
        // "dies" ended; pid 400 is the same carplayd; a new process 800 used 40 since it started; pid 700 gone.
        put(&r, "proc/uptime", "110.00 99.00\n");
        put(&r, "proc/stat", "cpu  1400 0 600 8450 120 10 20\ncpu0 1400 0 600 8450 120 10 20\n");
        put(&r, "proc/meminfo", "MemTotal: 503648 kB\nMemFree: 15000 kB\nBuffers: 3000 kB\nCached: 79000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n");
        put(&r, "proc/loadavg", "1.50 0.60 0.40 2/81 901\n");
        task(&r, 1, "init", "S", 60, 1, 100);
        task(&r, 300, "hmi", "S", 1300, 500, 7100);
        task(&r, 400, "carplayd", "R", 350, 600, 3600);
        fs::remove_dir_all(r.join("proc/700")).unwrap();
        task(&r, 800, "new one", "S", 40, 10500, 20);
        let s = sm.sample();
        let c = s.cpu.unwrap();
        // busy = total(1000) - idle(450) - iowait(20) = 530
        assert!((c[0] - 53.0).abs() < 0.01 && (c[1] - 40.0).abs() < 0.01 && (c[2] - 10.0).abs() < 0.01, "{c:?}");
        assert!((c[3] - 2.0).abs() < 0.01 && (c[4] - 1.0).abs() < 0.01 && (c[5] - 2.0).abs() < 0.01, "{c:?}");
        // all processes together: 300 + 150 + 40 + 10 = 500 of 1000 ticks
        assert_eq!(s.procs, Some(50.0));
        let line = format_sample(&s);
        assert_eq!(
            line,
            "load up=110.0 cpu=53.0% usr=40.0 sys=10.0 io=2.0 irq=1.0 sirq=2.0 procs=50.0% load=1.50,0.60,0.40 tasks=2/81 mem_kB total=503648 free=15000 buf=3000 cached=79000 wcpram=- tmp=- top=hmi[300]:30.0%:28400k,carplayd[400]:15.0%:14400k,new_one[800]:4.0%:80k,init[1]:1.0%:400k\n"
        );

        // pid 400 reused by another program (new start time): counted as new, the old carplayd kept for the summary
        put(&r, "proc/uptime", "120.00 108.00\n");
        put(&r, "proc/stat", "cpu  1800 0 700 8900 140 20 40\ncpu0 1800 0 700 8900 140 20 40\n");
        task(&r, 400, "other", "S", 30, 11500, 10);
        task(&r, 300, "hmi", "S", 1400, 500, 7100);
        let s = sm.sample();
        assert_eq!(s.top.iter().map(|t| (t.0.as_str(), t.1)).collect::<Vec<_>>(), vec![("hmi", 300), ("other", 400)]);
        // hmi 100 + "other" 30 (new: all its ticks) = 130 of 1000
        assert_eq!(s.procs, Some(13.0));
        let sum = sm.summary();
        assert!(sum.contains("summary procs (all processes together) min/avg/max=13.0/31.5/50.0% (max at up=110)"), "{sum}");
        assert!(sum.contains("summary samples=2 over 20 s (up 100 to 120)"), "{sum}");
        // second interval: total 1000, busy 1000-450-20 = 530 again
        assert!(sum.contains("summary cpu min/avg/max=53.0/53.0/53.0%"), "{sum}");
        assert!(sum.contains("summary mem free_kB min/avg/max=15000/15000/15000 cached_kB min=79000"), "{sum}");
        assert!(sum.contains("summary load 1-min max=1.50 at up=110"), "{sum}");
        // a fake tree is one file system: /tmp/wcp and /tmp are not their own mounts
        assert!(sum.contains("summary wcpram max=- (our RAM disk /tmp/wcp: never seen as its own mount)"), "{sum}");
        assert!(sum.contains("summary tmp max=- (the radio's /tmp: never seen as its own mount)"), "{sum}");
        // hmi 400 ticks over 2000 ticks logged = 20 %, 4.0 CPU seconds
        assert!(sum.contains("summary   hmi[300] cpu_s=4.0 avg=20.0% max=30.0% rss_max=28400k\n"), "{sum}");
        assert!(sum.contains("summary   carplayd (ended) cpu_s=1.5 avg=7.5% max=15.0% rss_max=14400k\n"), "{sum}");
        let order: Vec<&str> = sum.lines().filter(|l| l.starts_with("summary   ")).map(|l| l.split_whitespace().nth(1).unwrap()).collect();
        assert_eq!(order, vec!["hmi[300]", "carplayd", "new_one[800]", "other[400]", "init[1]"], "{sum}");
        let _ = fs::remove_dir_all(&r);
    }

    #[test]
    fn ram_disk_use_only_for_its_own_mount() {
        // the RAM disk as on the radio: tmpfs size=24m, 4 KiB pages, 1897 used; /tmp a 5 MiB tmpfs (another device)
        let wcp = Vfs { dev: 0x13, blocks: 6144, bfree: 6144 - 1897, frsize: 4096 };
        let tmp = Vfs { dev: 0x0e, blocks: 1280, bfree: 1190, frsize: 4096 };
        let root = Vfs { dev: 0x1f00, blocks: 50000, bfree: 7863, frsize: 4096 };
        assert_eq!(own_mount_use(Some(wcp), Some(tmp)), Some((7588, 24576)));
        assert_eq!(own_mount_use(Some(tmp), Some(root)), Some((360, 5120)));
        // not mounted: /tmp/wcp is a plain folder of /tmp (same device), or missing / unreadable
        assert_eq!(own_mount_use(Some(Vfs { dev: 0x0e, ..wcp }), Some(tmp)), None);
        assert_eq!(own_mount_use(None, Some(tmp)), None);
        assert_eq!(own_mount_use(Some(wcp), None), None);
        // empty tmpfs, and a broken one with bfree > blocks: no underflow
        assert_eq!(own_mount_use(Some(Vfs { bfree: 6144, ..wcp }), Some(tmp)), Some((0, 24576)));
        assert_eq!(own_mount_use(Some(Vfs { bfree: 9999, ..wcp }), Some(tmp)), Some((0, 24576)));

        // the line and the summary (most used, with the size at that moment)
        let r = tree("ramdisk");
        let mut sm = Sampler::new(&r);
        let mut s = Sample { wcpram: Some((7588, 24576)), tmp: Some((360, 5120)), ..Sample::default() };
        assert_eq!(format_sample(&s), "load up=- cpu=- procs=- load=- mem=- wcpram=7588k/24576k tmp=360k/5120k top=-\n");
        sm.account(&s);
        s.wcpram = Some((52, 24576));
        s.tmp = Some((400, 5120));
        sm.account(&s);
        s.wcpram = None;
        assert_eq!(format_sample(&s), "load up=- cpu=- procs=- load=- mem=- wcpram=- tmp=400k/5120k top=-\n");
        sm.account(&s);
        let sum = sm.summary();
        assert!(sum.contains("summary wcpram max=7588k of 24576k (our RAM disk /tmp/wcp, most used in any sample)\n"), "{sum}");
        assert!(sum.contains("summary tmp max=400k of 5120k (the radio's /tmp, most used in any sample)\n"), "{sum}");
        let _ = fs::remove_dir_all(&r);
    }

    #[test]
    fn real_folders_are_read() {
        // vfs() on this machine: a folder reads, a missing one does not, and a folder is never its own parent's mount
        let d = std::env::temp_dir();
        let c = std::ffi::CString::new(d.to_string_lossy().as_bytes()).unwrap();
        let v = vfs(&c).expect("temp dir readable");
        assert!(v.frsize > 0);
        assert_eq!(vfs(&std::ffi::CString::new("/no/such/folder/wcp").unwrap()), None);
        assert_eq!(own_mount_use(Some(v), Some(v)), None);
    }

    #[test]
    fn nothing_readable_gives_dashes_not_a_crash() {
        let r = tree("empty");
        let mut sm = Sampler::new(&r);
        let mut head = String::new();
        sm.start_block(&mut head);
        assert!(head.contains("== cpuinfo: unreadable") && head.contains("== processes: 0"), "{head}");
        let s = sm.sample();
        assert_eq!(format_sample(&s), "load up=- cpu=- procs=- load=- mem=- wcpram=- tmp=- top=-\n");
        let sum = sm.summary();
        assert!(sum.contains("summary samples=0 over unknown time") && sum.contains("summary cpu: no complete sample") && sum.contains("summary   none"), "{sum}");
        let _ = fs::remove_dir_all(&r);
    }
}
