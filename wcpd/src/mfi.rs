//! The radio's Apple authentication coprocessor, on /dev/i2c-2 address 0x10 (as libmfi.so is built).
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::thread::sleep;
use std::time::Duration;

const DEVICE: &str = "/dev/i2c-2";
const ADDRESS: libc::c_int = 0x10;
const I2C_SLAVE_FORCE: u32 = 0x0706;
const REG_CONTROL: u8 = 0x10;
const REG_SIGNATURE_LEN: u8 = 0x11;
const REG_SIGNATURE: u8 = 0x12;
const REG_CHALLENGE_LEN: u8 = 0x20;
const REG_CHALLENGE: u8 = 0x21;
const REG_CERT_LEN: u8 = 0x30;
const REG_CERT: u8 = 0x31;

fn open() -> io::Result<File> {
    let f = OpenOptions::new().read(true).write(true).open(DEVICE)?;
    if unsafe { libc::ioctl(f.as_raw_fd(), I2C_SLAVE_FORCE as _, ADDRESS) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(f)
}

/// The chip does not acknowledge while it is busy, so every transfer is retried.
fn retry<T>(mut f: impl FnMut() -> io::Result<T>) -> io::Result<T> {
    let mut last = io::Error::other("no attempt");
    for _ in 0..50 {
        match f() {
            Ok(v) => return Ok(v),
            Err(e) => last = e,
        }
        sleep(Duration::from_millis(5));
    }
    Err(last)
}

fn read(dev: &mut File, reg: u8, out: &mut [u8]) -> io::Result<()> {
    retry(|| dev.write(&[reg]))?;
    sleep(Duration::from_millis(2));
    retry(|| dev.read_exact(out))
}

fn write(dev: &mut File, reg: u8, data: &[u8]) -> io::Result<()> {
    let mut m = vec![reg];
    m.extend_from_slice(data);
    retry(|| dev.write(&m)).map(|_| ())
}

fn read_len(dev: &mut File, reg: u8, max: usize) -> io::Result<usize> {
    let mut b = [0u8; 2];
    read(dev, reg, &mut b)?;
    let n = u16::from_be_bytes(b) as usize;
    if n == 0 || n > max { return Err(io::Error::other(format!("bad length {n} in register {reg:#x}"))); }
    Ok(n)
}

pub fn certificate() -> io::Result<Vec<u8>> {
    let mut dev = open()?;
    let n = read_len(&mut dev, REG_CERT_LEN, 1280)?;
    let mut cert = vec![0u8; n];
    for (i, page) in cert.chunks_mut(128).enumerate() {
        read(&mut dev, REG_CERT + i as u8, page)?;
    }
    Ok(cert)
}

pub fn sign(challenge: &[u8]) -> io::Result<Vec<u8>> {
    let mut dev = open()?;
    write(&mut dev, REG_CHALLENGE_LEN, &(challenge.len() as u16).to_be_bytes())?;
    write(&mut dev, REG_CHALLENGE, challenge)?;
    write(&mut dev, REG_CONTROL, &[1])?; // start signing
    let mut done = false;
    for _ in 0..100 {
        sleep(Duration::from_millis(30));
        let mut s = [0u8; 1];
        read(&mut dev, REG_CONTROL, &mut s)?;
        if s[0] & 0x80 != 0 { return Err(io::Error::other("the chip reports a signing error")); }
        if (s[0] >> 4) & 7 == 1 { done = true; break; }
    }
    if !done { return Err(io::Error::other("signing timed out")); }
    let n = read_len(&mut dev, REG_SIGNATURE_LEN, 128)?;
    let mut sig = vec![0u8; n];
    read(&mut dev, REG_SIGNATURE, &mut sig)?;
    Ok(sig)
}
