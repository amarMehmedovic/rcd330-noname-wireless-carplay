//! Adapter bring-up without BlueZ tools: the radio has no hciconfig.
use std::fs::File;
use std::io::{self, Write};
use std::os::fd::{AsRawFd, FromRawFd};

const AF_BLUETOOTH: i32 = 31;
const BTPROTO_HCI: i32 = 1;
const HCIDEVUP: u32 = 0x400448c9; // _IOW('H', 201, int)
const HCIDEVDOWN: u32 = 0x400448ca; // _IOW('H', 202, int)
/// Audio/Video hands-free: the class a CarPlay accessory presents.
const CLASS_OF_DEVICE: u32 = 0x200408;

#[repr(C)]
struct SockaddrHci { family: u16, dev: u16, channel: u16 }

fn socket() -> io::Result<File> {
    let fd = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_RAW, BTPROTO_HCI) };
    if fd < 0 { return Err(io::Error::last_os_error()); }
    Ok(unsafe { File::from_raw_fd(fd) })
}

/// Send one HCI command on the raw channel.
fn command(index: u16, opcode: u16, params: &[u8]) -> io::Result<()> {
    let mut s = socket()?;
    let a = SockaddrHci { family: AF_BLUETOOTH as u16, dev: index, channel: 0 };
    let r = unsafe { libc::bind(s.as_raw_fd(), &a as *const _ as *const libc::sockaddr, std::mem::size_of::<SockaddrHci>() as u32) };
    if r < 0 { return Err(io::Error::last_os_error()); }
    s.write_all(&frame(opcode, params))?;
    std::thread::sleep(std::time::Duration::from_millis(100));
    Ok(())
}

pub fn frame(opcode: u16, params: &[u8]) -> Vec<u8> {
    let mut p = vec![0x01, opcode as u8, (opcode >> 8) as u8, params.len() as u8];
    p.extend_from_slice(params);
    p
}

/// Down, then up: after a firmware download the kernel has to configure the adapter again.
pub fn up(index: u16) -> io::Result<()> {
    let s = socket()?;
    unsafe { libc::ioctl(s.as_raw_fd(), HCIDEVDOWN as _, index as libc::c_int) };
    let r = unsafe { libc::ioctl(s.as_raw_fd(), HCIDEVUP as _, index as libc::c_int) };
    let e = io::Error::last_os_error();
    if r < 0 && e.raw_os_error() != Some(libc::EALREADY) { return Err(e); }
    Ok(())
}

/// Switch the adapter off (no scans, no links) until the next `up`.
pub fn down(index: u16) -> io::Result<()> {
    let s = socket()?;
    let r = unsafe { libc::ioctl(s.as_raw_fd(), HCIDEVDOWN as _, index as libc::c_int) };
    if r < 0 { return Err(io::Error::last_os_error()); }
    Ok(())
}

/// Page scan always (known phones can connect), inquiry scan only while pairing.
pub fn scan(index: u16, discoverable: bool) -> io::Result<()> {
    command(index, 0x0c1a, &[if discoverable { 3 } else { 2 }])
}

/// Name, class of device and the inquiry response with the two UUIDs an iPhone looks for.
pub fn advertise(index: u16, name: &str, eir: &[u8]) -> io::Result<()> {
    let mut n = [0u8; 248];
    let len = name.len().min(247);
    n[..len].copy_from_slice(&name.as_bytes()[..len]);
    command(index, 0x0c13, &n)?;
    command(index, 0x0c24, &CLASS_OF_DEVICE.to_le_bytes()[..3])?;
    let mut e = [0u8; 241]; // FEC byte, then 240 bytes of data
    let len = eir.len().min(240);
    e[1..1 + len].copy_from_slice(&eir[..len]);
    command(index, 0x0c52, &e)
}
