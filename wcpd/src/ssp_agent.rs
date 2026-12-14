//! Bluetooth Secure Simple Pairing auto-accept agent -- a port of `carlink_linux`'s proven
//! `ssp_agent.c` (live-verified against a real iPhone by that project). Talks directly to BlueZ's
//! kernel mgmt control channel over a raw `AF_BLUETOOTH`/`BTPROTO_HCI` socket, hand-rolling the
//! wire structs exactly as the C reference does specifically to avoid a `libbluetooth`/`bluer`
//! dependency for this phase (`bluer` is deferred per the reference project's own docs).
//!
//! Origin: lvalen91/carplayd's ssp_agent.rs (public domain), then mofman's wcp (https://github.com/mofman/vw-rcd330-desay-b-version-air, GPL-3.0), changed there after testing with a
//! current iPhone and the W69 RTL8821CU dongle (found on the radio's own kernel in vw-rcd330-desay-b-version-qemu, 20 November 2026):
//! - IO capability DisplayYesNo instead of NoInputNoOutput. iOS stalled on Just Works and paired with
//!   numeric comparison: the iPhone shows a code and the user taps Pair; every confirmation here is
//!   answered yes, as before.
//! - The iAP2 and CarPlay marker UUIDs are registered with the kernel (mgmt Add UUID). With the mgmt
//!   interface in use the kernel rebuilds the inquiry response (EIR) itself and dropped the ones written
//!   with `hciconfig inqdata`; registered UUIDs are part of every EIR it builds. Without the marker UUID
//!   the iPhone does not offer the radio as a CarPlay car.
//! - Discoverable is also set through mgmt, which keeps the dongle visible on newer kernels.
//! - Setup commands are sent one at a time and their answers checked: on the radio's 3.14 kernel the
//!   second Add UUID got Busy while the first was still being applied, and the CarPlay UUID was lost.
//!
//! ⚠️ Exact mgmt event/command parameter byte layouts below follow the standard documented BlueZ
//! mgmt API and the reference's own confirmed opcodes, but (like all of this phase's raw HCI work)
//! this is inherently live-hardware integration -- see docs/testing.md in mofman's upstream repository. Byte offsets
//! here should be treated as the best-effort starting point to test against real hardware, not as
//! independently re-derived/verified in this pass. Modified here for the radio's 3.0 kernel (older mgmt API).

use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::FromRawFd;
use std::sync::atomic::{AtomicBool, Ordering};

const AF_BLUETOOTH: libc::sa_family_t = 31;
const BTPROTO_HCI: libc::c_int = 1;
const HCI_DEV_NONE: u16 = 0xffff;
const HCI_CHANNEL_CONTROL: u16 = 1;

#[repr(C)]
struct SockaddrHci {
    hci_family: libc::sa_family_t,
    hci_dev: u16,
    hci_channel: u16,
}

// mgmt opcodes and events of the radio's 3.0 kernel (include/net/bluetooth/mgmt.h).
/// Reading the adapter is what makes a 3.0 kernel hand pairing to the management socket.
const OP_READ_INFO: u16 = 0x0004;
const OP_SET_POWERED: u16 = 0x0005;
const OP_SET_DISCOVERABLE: u16 = 0x0006;
const OP_SET_CONNECTABLE: u16 = 0x0007;
const OP_SET_PAIRABLE: u16 = 0x0008;
const OP_PIN_CODE_REPLY: u16 = 0x0011;
const OP_SET_IO_CAPABILITY: u16 = 0x0013;
const OP_USER_CONFIRM_REPLY: u16 = 0x0015;
const EV_PIN_CODE_REQUEST: u16 = 0x000E;
const EV_USER_CONFIRM_REQUEST: u16 = 0x000F;

const IO_CAP_DISPLAY_YES_NO: u8 = 0x01;

fn log(m: &str) {
    println!("[ssp-agent] {m}");
}

const EV_CMD_COMPLETE: u16 = 0x0001;
const EV_CMD_STATUS: u16 = 0x0002;
const STATUS_BUSY: u8 = 16; // EBUSY
const STATUS_ALREADY: u8 = 114; // EALREADY: the setting is already on

/// The status in a mgmt Command Complete/Status event for `opcode`, if `frame` is one.
fn reply_status(frame: &[u8], opcode: u16) -> Option<u8> {
    // 3.0 layout: Command Complete = opcode, data; Command Status = status (a positive errno), opcode.
    if frame.len() < 8 {
        return None;
    }
    let event = u16::from_le_bytes([frame[0], frame[1]]);
    let op = |i: usize| frame.get(i..i + 2).map(|b| u16::from_le_bytes([b[0], b[1]]));
    match event {
        EV_CMD_COMPLETE if op(6) == Some(opcode) => Some(0),
        EV_CMD_STATUS if op(7) == Some(opcode) => Some(frame[6]),
        _ => None,
    }
}

/// Send one setup command and wait for the kernel's answer. The radio's 3.14 kernel answers Busy to a
/// second Add UUID while the first is still updating the EIR, so commands go one at a time and Busy is
/// retried. Failures are logged with the mgmt status code.
fn setup(sock: &mut File, index: u16, name: &str, opcode: u16, params: &[u8]) {
    for attempt in 0..20 {
        if let Err(e) = sock.write_all(&build_cmd(opcode, index, params)) {
            log(&format!("{name} failed (non-fatal): {e}"));
            return;
        }
        let mut buf = [0u8; 512];
        let mut status = None;
        for _ in 0..20 {
            match sock.read(&mut buf) {
                Ok(n) => {
                    status = reply_status(&buf[..n], opcode);
                    if status.is_some() {
                        break;
                    }
                }
                Err(_) => break, // read timeout (1 s): no answer
            }
        }
        match status {
            Some(0) | Some(STATUS_ALREADY) => return,
            Some(STATUS_BUSY) if attempt < 19 => std::thread::sleep(std::time::Duration::from_millis(200)),
            Some(st) => {
                log(&format!("{name} failed (non-fatal): mgmt status 0x{st:02x}"));
                return;
            }
            None => {
                log(&format!("{name}: no answer from the kernel"));
                return;
            }
        }
    }
}

/// Build one mgmt command frame: `[opcode LE16][controller index LE16][param len LE16][params]`.
fn build_cmd(opcode: u16, index: u16, params: &[u8]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(6 + params.len());
    buf.extend_from_slice(&opcode.to_le_bytes());
    buf.extend_from_slice(&index.to_le_bytes());
    buf.extend_from_slice(&(params.len() as u16).to_le_bytes());
    buf.extend_from_slice(params);
    buf
}

fn open_mgmt_socket() -> std::io::Result<File> {
    let fd = unsafe { libc::socket(AF_BLUETOOTH as libc::c_int, libc::SOCK_RAW, BTPROTO_HCI) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let addr =
        SockaddrHci { hci_family: AF_BLUETOOTH, hci_dev: HCI_DEV_NONE, hci_channel: HCI_CHANNEL_CONTROL };
    let ret = unsafe {
        libc::bind(
            fd,
            &addr as *const SockaddrHci as *const libc::sockaddr,
            std::mem::size_of::<SockaddrHci>() as libc::socklen_t,
        )
    };
    if ret < 0 {
        let e = std::io::Error::last_os_error();
        unsafe { libc::close(fd) };
        return Err(e);
    }
    // A receive timeout (rather than a blocking read with no way to interrupt it) so `run`'s
    // shutdown check actually gets a chance to fire promptly -- mirrors this project's established
    // discipline around not trusting a single blocking syscall to eventually return (see
    // rust/carplayd/src/iap2/driver.rs's `write_interruptible` doc for the exact incident that
    // discipline comes from).
    let timeout = libc::timeval { tv_sec: 1, tv_usec: 0 };
    let ret = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            &timeout as *const libc::timeval as *const libc::c_void,
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        )
    };
    if ret < 0 {
        let e = std::io::Error::last_os_error();
        unsafe { libc::close(fd) };
        return Err(e);
    }
    // SAFETY: fd is a freshly opened, bound, exclusively-owned raw socket descriptor -- File takes
    // ownership and will close it on drop.
    Ok(unsafe { File::from_raw_fd(fd) })
}

/// Make the adapter pairable and confirm every pairing until `shutdown` is set.
/// `ready` runs after setup: writing the name and inquiry response last keeps the kernel from replacing them.
pub fn run(controller_index: u16, shutdown: &AtomicBool, ready: impl FnOnce()) -> std::io::Result<()> {
    let mut sock = open_mgmt_socket()?;
    for (name, opcode, params) in [
        ("READ_INFO", OP_READ_INFO, &[][..]),
        ("SET_POWERED", OP_SET_POWERED, &[1u8][..]),
        ("SET_PAIRABLE", OP_SET_PAIRABLE, &[1u8][..]),
        ("SET_IO_CAPABILITY", OP_SET_IO_CAPABILITY, &[IO_CAP_DISPLAY_YES_NO][..]),
        ("SET_CONNECTABLE", OP_SET_CONNECTABLE, &[1u8][..]),
        ("SET_DISCOVERABLE", OP_SET_DISCOVERABLE, &[1u8][..]),
    ] {
        setup(&mut sock, controller_index, name, opcode, params);
    }
    ready();
    log("pairing agent running (auto-confirm)");
    let mut buf = [0u8; 512];
    loop {
        if shutdown.load(Ordering::Relaxed) {
            return Ok(());
        }
        let n = match sock.read(&mut buf) {
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
            Err(e) => return Err(e),
        };
        if n < 12 {
            continue;
        }
        let event = u16::from_le_bytes([buf[0], buf[1]]);
        let index = u16::from_le_bytes([buf[2], buf[3]]);
        let bdaddr = &buf[6..12];
        match event {
            EV_USER_CONFIRM_REQUEST => {
                log("auto-confirming pairing request");
                let _ = sock.write_all(&build_cmd(OP_USER_CONFIRM_REPLY, index, bdaddr));
            }
            EV_PIN_CODE_REQUEST => {
                log("auto-replying PIN 0000");
                let mut reply = bdaddr.to_vec();
                reply.push(4);
                reply.extend_from_slice(b"0000");
                reply.resize(6 + 1 + 16, 0);
                let _ = sock.write_all(&build_cmd(OP_PIN_CODE_REPLY, index, &reply));
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
}
