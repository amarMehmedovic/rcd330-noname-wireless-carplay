//! The radio's power state (standby when the car is switched off), for the standby grace period of the card test
//! (docs/design/translator-design.md "Standby", docs/WCPTEST8-STEPS.md). NOT RUN ON THE REAL RADIO YET.
//!
//! Where it comes from: the radio's power manager `pwr_agent` tells its clients every change of the power mode on
//! VMF group 12 (PA_OUT), message 1 (PA_OUT_MODE_CHG), payload `[mode, reason, acc, ...]`. `mode` is the VIP's power
//! state: 2 STANDBY, 3 RUN, 6 TEMP_ON, 7 OFF_USER (power button), 8 PARTIALRUN, 9 TRANSPORT, 10 DEV_ACTIVE,
//! 11 ONE_MINUTE (1 OFF, 4 SLEEP, 5 ABNORMAL). pwr_agent treats 2, 8 and 9 as its own "system standby" (the screen
//! goes dark and every service group but the VMF gateway is told to idle); 7, 10, 11 as "user off" (everything keeps
//! running); 3 and 6 as "full run". Static: 5614 `pwr_agent` and `hmi`. Emulator (14 Dec 2026): the VIP's standby
//! message given to the real pwr_agent made it send 12:1 `[2,0,0,0]`, the HMI blanked the screen, no process ended;
//! the RUN message made it send `[3,0,1,0]`. The emulated VIP itself never sent a mode change (IGN 0 and the power
//! key did nothing there), so that the car's VIP sends STANDBY at ignition off is from the docs, not seen. [I]
//!
//! The message is only sent on a change (no replay), so a watcher that starts after boot assumes "awake".
//!
//! Two parts:
//! - `watch` (`wcpd --power-watch <state file> [helper]`, started by run.sh for the whole test): runs its own
//!   `wcp-vmf 12`, logs every 12:1 with its raw bytes, and keeps the state file (`state=awake|standby`, `mode=`,
//!   `up=` uptime of the change, `raw=`), written to a temporary name and renamed. If the helper ends, it is started
//!   again after 5 s (the state stays as it was).
//! - `follow` (in the translator, when WCP_POWER_FILE is set): reads that file every 0.5 s and calls
//!   `translate::standby` on a change (end the session cleanly and start none while in standby).
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

/// VMF group and message id of pwr_agent's mode change.
pub const GROUP: u8 = 12;
pub const MODE_CHG: u8 = 1;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum State {
    Awake,
    Standby,
}

impl State {
    pub fn word(self) -> &'static str {
        match self {
            State::Awake => "awake",
            State::Standby => "standby",
        }
    }
}

pub fn mode_name(m: u8) -> &'static str {
    match m {
        0 => "NONE",
        1 => "OFF",
        2 => "STANDBY",
        3 => "RUN",
        4 => "SLEEP",
        5 => "ABNORMAL",
        6 => "TEMP_ON",
        7 => "OFF_USER",
        8 => "PARTIALRUN",
        9 => "TRANSPORT",
        10 => "DEV_ACTIVE",
        11 => "ONE_MINUTE",
        _ => "unknown",
    }
}

/// What a 12:1 mode means for us. Standby: pwr_agent's own "system standby" (2, 8, 9). Awake: run (3, 6) and the
/// power button's "user off" (7, 10, 11: the radio keeps every program running, the car is still on). Anything
/// else (1 OFF, 4 SLEEP: pwr_agent itself makes no change for them; 5 ABNORMAL = voltage trouble; unknown values):
/// no change, only logged.
pub fn classify(mode: u8) -> Option<State> {
    match mode {
        2 | 8 | 9 => Some(State::Standby),
        3 | 6 | 7 | 10 | 11 => Some(State::Awake),
        _ => None,
    }
}

/// The mode byte of a helper line `msg 12 1 LEN HH ...`, with the raw payload.
pub fn parse(line: &str) -> Option<(u8, Vec<u8>)> {
    let m = crate::translate::vmf::Msg::parse(line)?;
    if m.grp != GROUP || m.sub != MODE_CHG {
        return None;
    }
    Some((*m.data.first()?, m.data))
}

fn uptime() -> String {
    std::fs::read_to_string("/proc/uptime").unwrap_or_default().split_whitespace().next().unwrap_or("0").to_string()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect::<Vec<_>>().join(" ")
}

pub fn state_text(s: State, mode: Option<u8>, up: &str, raw: &[u8]) -> String {
    format!("state={}\nmode={}\nup={up}\nraw={}\n", s.word(), mode.map(|m| m.to_string()).unwrap_or_else(|| "-".into()), hex(raw))
}

/// Write the state file: a temporary file in the same folder, then rename (readers never see half a file).
pub fn write_state(path: &Path, text: &str) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, text)?;
    std::fs::rename(&tmp, path)
}

/// The state in a state file (`state=` line); None if missing or not understood.
pub fn read_state(path: &Path) -> Option<State> {
    let t = std::fs::read_to_string(path).ok()?;
    match t.lines().find_map(|l| l.strip_prefix("state="))?.trim() {
        "standby" => Some(State::Standby),
        "awake" => Some(State::Awake),
        _ => None,
    }
}

fn say(m: &str) {
    println!("[power] {m}");
}

/// Follow the helper's lines: every 12:1 is logged with its raw bytes; a change of state rewrites the file.
/// Returns the state after the last line.
pub fn follow_lines(lines: impl Iterator<Item = String>, file: &Path, mut cur: State) -> State {
    for l in lines {
        if l.starts_with("ready") {
            say(&format!("helper: {l}"));
            continue;
        }
        if let Some(rest) = l.strip_prefix("err") {
            say(&format!("helper error:{rest}"));
            continue;
        }
        let Some((mode, raw)) = parse(&l) else { continue };
        let new = classify(mode);
        match new {
            Some(s) if s != cur => {
                say(&format!("12:1 mode {mode} ({}) raw [{}]: {} -> {}", mode_name(mode), hex(&raw), cur.word(), s.word()));
                match write_state(file, &state_text(s, Some(mode), &uptime(), &raw)) {
                    Ok(()) => cur = s,
                    Err(e) => say(&format!("cannot write {}: {e}", file.display())),
                }
            }
            Some(s) => say(&format!("12:1 mode {mode} ({}) raw [{}]: still {}", mode_name(mode), hex(&raw), s.word())),
            None => say(&format!("12:1 mode {mode} ({}) raw [{}]: no change for us (still {})", mode_name(mode), hex(&raw), cur.word())),
        }
    }
    cur
}

/// `wcpd --power-watch <state file> [helper]`: never returns. The helper (default /opt/wcp/wcp-vmf, or
/// WCP_VMF_HELPER) is started with group 12 only and kept fed (its stdin stays open: it ends when it closes).
pub fn watch(file: PathBuf, helper: String) -> ! {
    let mut cur = State::Awake;
    say(&format!("watching VMF 12:1 (pwr_agent's power mode) with {helper}; state file {}", file.display()));
    say("pwr_agent sends the mode only when it changes: assuming awake until one comes");
    if let Err(e) = write_state(&file, &state_text(cur, None, &uptime(), &[])) {
        say(&format!("cannot write {}: {e}", file.display()));
    }
    let mut starts = 0u32;
    loop {
        starts += 1;
        match Command::new(&helper).arg(GROUP.to_string()).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit()).spawn() {
            Ok(mut c) => {
                let _keep = c.stdin.take();
                say(&format!("helper started (pid {}, start {starts})", c.id()));
                if let Some(out) = c.stdout.take() {
                    cur = follow_lines(BufReader::new(out).lines().map_while(Result::ok), &file, cur);
                }
                let st = c.wait().map(|s| s.to_string()).unwrap_or_default();
                say(&format!("helper ended ({st}); state stays {}; starting it again in 5 s", cur.word()));
            }
            Err(e) => say(&format!("cannot start {helper}: {e}; trying again in 5 s")),
        }
        std::thread::sleep(Duration::from_secs(5));
    }
}

/// In the translator: read the state file every 0.5 s; on a change call `translate::standby`.
pub fn follow(file: PathBuf) {
    std::thread::spawn(move || {
        let mut cur = State::Awake;
        crate::translate::log(&format!("power: following {} (standby ends the wireless session, none starts until awake)", file.display()));
        loop {
            if let Some(s) = read_state(&file) {
                if s != cur {
                    cur = s;
                    crate::translate::standby(s == State::Standby, Duration::from_secs(8));
                }
            }
            std::thread::sleep(Duration::from_millis(500));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modes() {
        for m in [2, 8, 9] {
            assert_eq!(classify(m), Some(State::Standby), "{m}");
        }
        for m in [3, 6, 7, 10, 11] {
            assert_eq!(classify(m), Some(State::Awake), "{m}");
        }
        for m in [0, 1, 4, 5, 12, 255] {
            assert_eq!(classify(m), None, "{m}");
        }
        assert_eq!(mode_name(2), "STANDBY");
        assert_eq!(mode_name(7), "OFF_USER");
    }

    #[test]
    fn parse_lines() {
        // as seen in the emulator (vmftool) and as wcp-vmf prints it
        assert_eq!(parse("msg 12 1 4 02 00 00 00"), Some((2, vec![2, 0, 0, 0])));
        assert_eq!(parse("msg 12 1 3 03 00 01"), Some((3, vec![3, 0, 1])));
        assert_eq!(parse("msg 12 4 4 05 00 00 00"), None);
        assert_eq!(parse("msg 16 1 4 03 02 00 00"), None);
        assert_eq!(parse("msg 12 1 0"), None);
        assert_eq!(parse("sent 12 1 4 0"), None);
        assert_eq!(parse("msg 12 1 4 zz"), None);
    }

    #[test]
    fn file_follows_changes() {
        let d = std::env::temp_dir().join(format!("wcp-power-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("power");
        let lines = ["ready rx=1 tx=2 groups=1 register=0", "msg 12 4 4 05 00 00 00", "msg 12 1 4 02 00 00 00"];
        let s = follow_lines(lines.iter().map(|l| l.to_string()), &f, State::Awake);
        assert_eq!(s, State::Standby);
        assert_eq!(read_state(&f), Some(State::Standby));
        let t = std::fs::read_to_string(&f).unwrap();
        assert!(t.contains("mode=2\n") && t.contains("raw=02 00 00 00\n"), "{t}");
        // a mode that means nothing for us: no change; user off counts as awake
        let s = follow_lines(["msg 12 1 4 04 00 00 00".to_string()].into_iter(), &f, s);
        assert_eq!((s, read_state(&f)), (State::Standby, Some(State::Standby)));
        let s = follow_lines(["msg 12 1 4 07 00 00 00".to_string()].into_iter(), &f, s);
        assert_eq!((s, read_state(&f)), (State::Awake, Some(State::Awake)));
        assert!(!f.with_extension("tmp").exists());
        std::fs::write(&f, "state=odd\n").unwrap();
        assert_eq!(read_state(&f), None);
        let _ = std::fs::remove_dir_all(&d);
    }
}
