//! The radio side: the plain RTSP connection to the radio's own AirPlay server (carplayd, TCP 5000), the
//! interface that gets carplayd ready for a cable-less session (kept abstract: whether the translator
//! replaces `carplay_App` towards carplayd or works beside it is still being decided, step 3c), and the
//! guard that keeps the translator out of the way of wired CarPlay (docs/design/translator-design.md §7).
use super::rtsp::Msg;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::time::Duration;

// ---------- the AirPlay connection to carplayd ----------

pub struct RadioLink {
    s: TcpStream,
    buf: Vec<u8>,
    cseq: u32,
    pub addr: SocketAddr,
}

impl RadioLink {
    pub fn connect(addr: SocketAddr) -> std::io::Result<RadioLink> {
        let s = TcpStream::connect_timeout(&addr, Duration::from_secs(3))?;
        let _ = s.set_nodelay(true);
        s.set_read_timeout(Some(Duration::from_secs(15)))?;
        Ok(RadioLink { s, buf: Vec::new(), cseq: 0, addr })
    }

    pub fn set_timeout(&self, d: Duration) {
        let _ = self.s.set_read_timeout(Some(d));
    }

    pub fn local_port(&self) -> u16 {
        self.s.local_addr().map(|a| a.port()).unwrap_or(0)
    }

    /// Send a request (our own CSeq) and wait for its response.
    pub fn call(&mut self, mut req: Msg) -> std::io::Result<Msg> {
        self.cseq += 1;
        req.set_header("CSeq", &self.cseq.to_string());
        self.s.write_all(&req.to_bytes())?;
        let mut tmp = [0u8; 16384];
        loop {
            match Msg::take(&mut self.buf) {
                Ok(Some(m)) if m.is_response() => return Ok(m),
                Ok(Some(m)) => return Err(std::io::Error::other(format!("radio sent a request on the control connection: {}", m.start))),
                Ok(None) => {}
                Err(e) => return Err(std::io::Error::other(e)),
            }
            let n = self.s.read(&mut tmp)?;
            if n == 0 {
                return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "radio closed the connection"));
            }
            self.buf.extend_from_slice(&tmp[..n]);
        }
    }

    pub fn shutdown(&self) {
        let _ = self.s.shutdown(std::net::Shutdown::Both);
    }
}

// ---------- getting carplayd ready, and letting go of it ----------

/// What prepares carplayd for a cable-less session and undoes it. Deliberately small: step 3c decides
/// what goes behind it (our libCarPlayClient client in place of `carplay_App`, or nothing because the
/// stock `carplay_App` keeps that role).
pub trait RadioControl: Send {
    fn name(&self) -> String;
    /// Before the first request to TCP 5000 of a wireless session: make the AirPlay server listen.
    fn begin(&mut self) -> Result<(), String>;
    /// After the wireless session (or when wired CarPlay or a missing dongle stops it): release
    /// everything `begin` took, leaving carplayd as the stock software expects it.
    fn end(&mut self);
    /// The session is ending because someone else holds carplayd's AirPlay session (`Block::Foreign`): the next
    /// `end` must not touch the radio's state for that session (vmf.rs sends nothing then). Default: nothing.
    fn yield_to_wired(&mut self) {}
    /// Every 0.5 s during a running session, from the translator's guard thread, after the guard found nothing in
    /// the way (vmf.rs: puts the phone's name back in the App-Connect tile if a foreign one replaced it). Default:
    /// nothing.
    fn tick(&mut self) {}
    /// wcpd is about to exit (after the last `end`): let anything still on its way to the radio arrive (vmf.rs waits
    /// for its helper). Default: nothing.
    fn finish(&mut self) {}
}

/// Nothing to do: something else (the stock software, or a helper started by run.sh) keeps carplayd's
/// AirPlay server listening.
pub struct Passive;
impl RadioControl for Passive {
    fn name(&self) -> String {
        "passive".into()
    }
    fn begin(&mut self) -> Result<(), String> {
        Ok(())
    }
    fn end(&mut self) {}
}

/// An external program: `<program> begin` must exit 0 once TCP 5000 listens; `<program> end` releases.
/// (For example a wrapper around test/full-emulator/phase3/cpclient, or whatever step 3c settles on.)
pub struct Hook {
    pub program: String,
    pub timeout: Duration,
}

impl Hook {
    fn run(&self, arg: &str) -> Result<(), String> {
        let mut c = std::process::Command::new(&self.program).arg(arg).spawn().map_err(|e| format!("{}: {e}", self.program))?;
        let start = std::time::Instant::now();
        loop {
            match c.try_wait() {
                Ok(Some(st)) if st.success() => return Ok(()),
                Ok(Some(st)) => return Err(format!("{} {arg}: {st}", self.program)),
                Ok(None) if start.elapsed() > self.timeout => {
                    let _ = c.kill();
                    let _ = c.wait();
                    return Err(format!("{} {arg}: timed out", self.program));
                }
                Ok(None) => std::thread::sleep(Duration::from_millis(50)),
                Err(e) => return Err(e.to_string()),
            }
        }
    }
}

impl RadioControl for Hook {
    fn name(&self) -> String {
        format!("hook {}", self.program)
    }
    fn begin(&mut self) -> Result<(), String> {
        self.run("begin")
    }
    fn end(&mut self) {
        let _ = self.run("end");
    }
}

// ---------- wired CarPlay and the dongle ----------

/// Why the translator must stay out of the way right now, if it must.
#[derive(Debug, Clone, PartialEq)]
pub enum Block {
    /// An Apple device on USB or a `usb0` interface (wired CarPlay's network):
    /// wired CarPlay has or may soon have the radio.
    Wired(String),
    /// Another client holds an AirPlay session with carplayd (a wired iPhone that got there first). Our
    /// own TEARDOWN could land on that session, so the translator only closes its sockets then.
    Foreign(String),
    /// The Wi-Fi dongle is not plugged in (its interface is gone).
    NoDongle(String),
}

impl std::fmt::Display for Block {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Block::Wired(s) | Block::Foreign(s) => write!(f, "wired CarPlay: {s}"),
            Block::NoDongle(s) => write!(f, "no Wi-Fi dongle: {s}"),
        }
    }
}

/// Reads only sysfs and /proc. `root` is "/" on the radio and a scratch folder in tests.
pub struct Guard {
    pub root: PathBuf,
    pub iface: String,
    pub airplay_port: u16,
}

const APPLE_VENDOR: &str = "05ac";

impl Guard {
    fn p(&self, rel: &str) -> PathBuf {
        self.root.join(rel.trim_start_matches('/'))
    }

    /// An Apple USB device (any iPhone, cable CarPlay or not), from /sys/bus/usb/devices/*/idVendor.
    fn apple_usb(&self) -> Option<String> {
        let dir = std::fs::read_dir(self.p("/sys/bus/usb/devices")).ok()?;
        for e in dir.flatten() {
            let v = std::fs::read_to_string(e.path().join("idVendor")).unwrap_or_default();
            if v.trim().eq_ignore_ascii_case(APPLE_VENDOR) {
                let prod = std::fs::read_to_string(e.path().join("product")).unwrap_or_default();
                return Some(format!("Apple USB device {} ({})", e.file_name().to_string_lossy(), prod.trim()));
            }
        }
        None
    }

    /// Wired CarPlay's network interface (`usb0`, the device plug-in's fallback name) is in use: it exists and its
    /// operstate is not one without a link (unknown, down, lowerlayerdown, notpresent). The car (16 Dec 2026) has
    /// usb0 from boot with operstate "unknown" and no cable, and "up" during a cable session. Unreadable or any
    /// other state counts as in use (the same rule as plugin/wcpdev.c `usb0_in_use`).
    fn usb_net(&self) -> Option<String> {
        let d = self.p("/sys/class/net/usb0");
        if !d.exists() {
            return None;
        }
        let st = read_trim(&d.join("operstate"));
        (!matches!(st.as_str(), "unknown" | "down" | "lowerlayerdown" | "notpresent")).then(|| format!("usb0 in use (operstate {st})"))
    }

    /// An ESTABLISHED connection to the AirPlay port whose other end is not one of `ours` (our own local
    /// ports towards the radio). Same idea as lvalen91/carplayd rx_connect.rs `rtsp_session_active`.
    fn foreign_session(&self, ours: &[u16]) -> Option<String> {
        for t in ["/proc/net/tcp", "/proc/net/tcp6"] {
            let table = std::fs::read_to_string(self.p(t)).unwrap_or_default();
            for l in table.lines().skip(1) {
                let f: Vec<&str> = l.split_whitespace().collect();
                if f.len() < 4 || f[3] != "01" {
                    continue;
                }
                let port = |a: &str| a.rsplit(':').next().and_then(|p| u16::from_str_radix(p, 16).ok());
                let (lp, rp) = (port(f[1]), port(f[2]));
                // The server side of someone's connection to carplayd: local port = 5000, remote port not ours.
                if lp == Some(self.airplay_port) && !rp.is_some_and(|p| ours.contains(&p)) {
                    return Some(format!("another client is connected to TCP {} ({} -> {})", self.airplay_port, f[2], f[1]));
                }
            }
        }
        None
    }

    pub fn dongle(&self) -> Option<Block> {
        let d = self.p(&format!("/sys/class/net/{}", self.iface));
        (!d.exists()).then(|| Block::NoDongle(format!("{} is gone", self.iface)))
    }

    /// Wired CarPlay signs in sysfs only: an Apple USB device or `usb0`.
    pub fn wired(&self) -> Option<String> {
        self.apple_usb().or_else(|| self.usb_net())
    }

    /// None = the translator may work. `ours` = our local ports of connections to carplayd.
    /// With WCP_RADIO_HOOK=vmf, connect_mgr's own "USB device added" (iOS/Android) also counts as wired (vmf.rs).
    pub fn check(&self, ours: &[u16]) -> Option<Block> {
        if let Some(w) = self.wired().or_else(super::vmf::cable_now) {
            return Some(Block::Wired(w));
        }
        if let Some(w) = self.foreign_session(ours) {
            return Some(Block::Foreign(w));
        }
        self.dongle()
    }
}

fn read_trim(p: &Path) -> String {
    std::fs::read_to_string(p).map(|s| s.trim().to_string()).unwrap_or_else(|_| "?".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn scratch(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("wcpd-guard-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("sys/bus/usb/devices")).unwrap();
        fs::create_dir_all(d.join("sys/class/net/wlan0")).unwrap();
        fs::create_dir_all(d.join("proc/net")).unwrap();
        d
    }

    fn guard(root: &Path) -> Guard {
        Guard { root: root.into(), iface: "wlan0".into(), airplay_port: 5000 }
    }

    #[test]
    fn clear_with_only_the_dongle() {
        let d = scratch("clear");
        // the RTL8821CU dongle itself is on USB too (Realtek 0bda)
        fs::create_dir_all(d.join("sys/bus/usb/devices/1-1")).unwrap();
        fs::write(d.join("sys/bus/usb/devices/1-1/idVendor"), "0bda\n").unwrap();
        assert_eq!(guard(&d).check(&[]), None);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn apple_device_or_usb0_means_wired() {
        let d = scratch("apple");
        fs::create_dir_all(d.join("sys/bus/usb/devices/1-1")).unwrap();
        fs::write(d.join("sys/bus/usb/devices/1-1/idVendor"), "05ac\n").unwrap();
        fs::write(d.join("sys/bus/usb/devices/1-1/product"), "iPhone\n").unwrap();
        assert!(matches!(guard(&d).check(&[]), Some(Block::Wired(s)) if s.contains("iPhone")));
        fs::remove_dir_all(d.join("sys/bus/usb/devices/1-1")).unwrap();
        fs::create_dir_all(d.join("sys/class/net/usb0")).unwrap();
        fs::write(d.join("sys/class/net/usb0/operstate"), "up\n").unwrap();
        assert!(matches!(guard(&d).check(&[]), Some(Block::Wired(s)) if s.contains("usb0")));
        fs::write(d.join("sys/class/net/usb0/operstate"), "dormant\n").unwrap();
        assert!(matches!(guard(&d).check(&[]), Some(Block::Wired(s)) if s.contains("usb0")));
        fs::remove_file(d.join("sys/class/net/usb0/operstate")).unwrap();
        assert!(matches!(guard(&d).check(&[]), Some(Block::Wired(s)) if s.contains("usb0")), "unreadable operstate counts as wired");
    }

    #[test]
    fn usb0_without_a_link_is_not_wired() {
        // the car (16 Dec 2026): usb0 from boot, operstate "unknown", no cable; after a cable session down/lowerlayerdown
        let d = scratch("usb0idle");
        fs::create_dir_all(d.join("sys/class/net/usb0")).unwrap();
        for st in ["unknown", "down", "lowerlayerdown", "notpresent"] {
            fs::write(d.join("sys/class/net/usb0/operstate"), format!("{st}\n")).unwrap();
            assert_eq!(guard(&d).wired(), None, "operstate {st}");
        }
        let _ = fs::remove_dir_all(&d);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn foreign_connection_to_5000_but_not_our_own() {
        let d = scratch("tcp");
        let head = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n";
        // 127.0.0.1:5000 <- 127.0.0.1:40000 established, plus our client end and a listener
        let rows = "   0: 0100007F:1388 0100007F:9C40 01 00000000:00000000 00:00000000 00000000     0        0 1\n   1: 0100007F:9C40 0100007F:1388 01 00000000:00000000 00:00000000 00000000     0        0 2\n   2: 00000000:1388 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 3\n";
        fs::write(d.join("proc/net/tcp"), format!("{head}{rows}")).unwrap();
        assert_eq!(guard(&d).check(&[0x9C40]), None, "our own connection does not count");
        assert!(matches!(guard(&d).check(&[]), Some(Block::Foreign(_))));
        // a wired iPhone over usb0/IPv6
        fs::write(d.join("proc/net/tcp"), head).unwrap();
        fs::write(d.join("proc/net/tcp6"), format!("{head}   0: 000080FE00000000FF56341201000000:1388 000080FE00000000AA0000BB02000000:C001 01 00000000:00000000 00:00000000 00000000 0 0 4\n")).unwrap();
        assert!(matches!(guard(&d).check(&[0x9C40]), Some(Block::Foreign(_))));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn dongle_unplugged() {
        let d = scratch("dongle");
        fs::remove_dir_all(d.join("sys/class/net/wlan0")).unwrap();
        assert!(matches!(guard(&d).check(&[]), Some(Block::NoDongle(_))));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn hook_reports_exit_status() {
        let mut ok = Hook { program: "true".into(), timeout: Duration::from_secs(5) };
        assert!(ok.begin().is_ok());
        let mut bad = Hook { program: "false".into(), timeout: Duration::from_secs(5) };
        assert!(bad.begin().is_err());
    }
}
