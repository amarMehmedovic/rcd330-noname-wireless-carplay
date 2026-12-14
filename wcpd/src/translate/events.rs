//! Event channel bridge. The radio (carplayd) and the wireless receiver role are both the HTTP *client* on
//! their event connection: the iPhone connects to our eventPort, we connect to the radio's. The radio's
//! `POST /command` requests (changeModes, requestUI, ...) go to the iPhone encrypted with the Events keys;
//! the iPhone's responses come back to the radio plain. Requests the iPhone might send on this channel are
//! answered here with 200 (never seen; logged).
use super::keys::Framed;
use super::media::{is_timeout, Stats};
use super::plist;
use super::rtsp::Msg;
use super::log;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn command(m: &Msg) -> Option<String> {
    plist::decode(&m.body).and_then(|v| v.get("type").and_then(|t| t.str().map(String::from)))
}

fn describe(m: &Msg) -> String {
    match command(m) {
        Some(t) => format!("{} type {t}", m.start),
        None => m.summary(),
    }
}

/// Touch/button reports (`hidSendReport`, one per finger movement) logged in full before only a count is kept
/// (`hid=` in the stat lines), with the iPhone's 200 answers to them.
const HID_LOGGED: u64 = 5;

/// Accept the iPhone's event connection, then bridge it to `radio` until the session ends.
/// `connected` goes true once the iPhone is in (RECORD waits for it).
pub fn spawn(listener: TcpListener, radio: TcpStream, ikm: Vec<u8>, connected: Arc<AtomicBool>, stats: Arc<Stats>, alive: Arc<AtomicBool>) {
    std::thread::spawn(move || {
        let _ = listener.set_nonblocking(true);
        let start = Instant::now();
        let phone = loop {
            match listener.accept() {
                Ok((s, peer)) => {
                    log(&format!("events: iPhone connected from {peer}"));
                    break s;
                }
                Err(e) if is_timeout(&e) => {
                    if !alive.load(Ordering::Relaxed) || start.elapsed() > Duration::from_secs(60) {
                        log("events: the iPhone never connected to the event port");
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(20));
                }
                Err(e) => return log(&format!("events: accept failed: {e}")),
            }
        };
        let _ = phone.set_nonblocking(false);
        let _ = phone.set_read_timeout(Some(Duration::from_millis(500)));
        let _ = radio.set_read_timeout(Some(Duration::from_millis(500)));
        connected.store(true, Ordering::Relaxed);
        let chan = Arc::new(Mutex::new(Framed::events_car(&ikm)));
        let (Ok(pw), Ok(radio_r)) = (phone.try_clone(), radio.try_clone()) else {
            return log("events: cannot duplicate the event sockets");
        };
        let phone_w = Arc::new(Mutex::new(pw));
        // HID requests not logged whose answers are still to come (their 200 answers are not logged either)
        let quiet = Arc::new(AtomicU64::new(0));

        // radio -> iPhone (the radio's requests)
        {
            let (mut radio_r, chan, phone_w, alive, quiet) = (radio_r, chan.clone(), phone_w.clone(), alive.clone(), quiet.clone());
            std::thread::spawn(move || {
                let mut buf = Vec::new();
                let mut tmp = [0u8; 8192];
                while alive.load(Ordering::Relaxed) {
                    match radio_r.read(&mut tmp) {
                        Ok(0) => {
                            log("events: the radio closed its event connection");
                            break;
                        }
                        Ok(n) => buf.extend_from_slice(&tmp[..n]),
                        Err(e) if is_timeout(&e) => continue,
                        Err(_) => break,
                    }
                    loop {
                        match Msg::take(&mut buf) {
                            Ok(Some(m)) => {
                                let ty = command(&m);
                                let n = if ty.as_deref() == Some("hidSendReport") { stats.hid.fetch_add(1, Ordering::Relaxed) + 1 } else { 0 };
                                if n > HID_LOGGED {
                                    quiet.fetch_add(1, Ordering::Relaxed);
                                } else {
                                    log(&format!("events: radio -> iPhone: {}{}", describe(&m), if n == HID_LOGGED { " (further hidSendReport only counted: hid= in the stat lines)" } else { "" }));
                                }
                                let wire = chan.lock().unwrap().encrypt(&m.to_bytes());
                                if phone_w.lock().unwrap().write_all(&wire).is_err() {
                                    log("events: cannot write to the iPhone");
                                    return;
                                }
                            }
                            Ok(None) => break,
                            Err(e) => {
                                log(&format!("events: radio sent garbage ({e}); stopping the bridge"));
                                return;
                            }
                        }
                    }
                }
            });
        }

        // iPhone -> radio (its responses)
        let mut phone_r = phone;
        let mut radio_w = radio;
        let mut raw = Vec::new();
        let mut plain = Vec::new();
        let mut tmp = [0u8; 8192];
        while alive.load(Ordering::Relaxed) {
            match phone_r.read(&mut tmp) {
                Ok(0) => {
                    log("events: the iPhone closed the event connection");
                    break;
                }
                Ok(n) => raw.extend_from_slice(&tmp[..n]),
                Err(e) if is_timeout(&e) => continue,
                Err(_) => break,
            }
            match chan.lock().unwrap().decrypt(&mut raw) {
                Ok(p) => plain.extend_from_slice(&p),
                Err(()) => {
                    log("events: iPhone data does NOT decrypt with the Events keys; stopping the bridge");
                    break;
                }
            }
            loop {
                match Msg::take(&mut plain) {
                    Ok(Some(m)) if m.is_response() => {
                        let skip = m.status() == 200 && quiet.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |q| q.checked_sub(1)).is_ok();
                        if !skip {
                            log(&format!("events: iPhone -> radio: {}", m.summary()));
                        }
                        if radio_w.write_all(&m.to_bytes()).is_err() {
                            log("events: cannot write to the radio");
                        }
                    }
                    Ok(Some(m)) => {
                        log(&format!("events: iPhone sent a request on the event channel (answered here): {}", describe(&m)));
                        let r = m.reply(200, "OK", None, Vec::new());
                        let wire = chan.lock().unwrap().encrypt(&r.to_bytes());
                        let _ = phone_w.lock().unwrap().write_all(&wire);
                    }
                    Ok(None) => break,
                    Err(e) => {
                        log(&format!("events: iPhone sent garbage ({e})"));
                        plain.clear();
                        break;
                    }
                }
            }
        }
        let _ = radio_w.shutdown(std::net::Shutdown::Both);
        let _ = phone_w.lock().unwrap().shutdown(std::net::Shutdown::Both);
    });
}
