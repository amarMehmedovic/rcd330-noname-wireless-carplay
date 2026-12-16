//! The `/info` the iPhone gets (docs/design/translator-design.md §5): the radio's own `/info` (or the values the
//! emulator showed, if the radio cannot be asked), with the translator's identity and the keys a wireless
//! iPhone needs that 210.81 does not send (`displays`, `hidDevices`, `modes`).
use super::plist::Value;
use crate::airplay::Profile;

pub struct Identity {
    pub device_id: String,
    pub name: String,
    pub pk: Option<[u8; 32]>,
    pub pi: String,
    pub txt: Vec<String>,
}

#[derive(Clone, Debug)]
pub struct Display {
    pub width: i64,
    pub height: i64,
    pub fps: i64,
}

impl Default for Display {
    /// The radio's screen as carplayd registers it in the emulator ("800x480, 60 FPS", phase3 §10).
    fn default() -> Display {
        Display { width: 800, height: 480, fps: 60 }
    }
}

pub const DISPLAY_UUID: &str = "e5f7a68d-0000-4000-8000-00000000c330";

/// What the radio's `/info` held in the emulator (docs/design/phase3-airplay-server.md §10), for when the radio
/// cannot be asked before the iPhone wants `/info`.
pub fn radio_fallback() -> Value {
    Value::dict(vec![
        ("audioFormats", Value::Array(vec![
            Value::dict(vec![("type", Value::Int(100)), ("audioInputFormats", Value::Int(0x54)), ("audioOutputFormats", Value::Int(0x8854))]),
            Value::dict(vec![("type", Value::Int(101)), ("audioOutputFormats", Value::Int(0x8800))]),
        ])),
        ("audioLatencies", Value::Array(vec![Value::dict(vec![("inputLatencyMicros", Value::Int(0)), ("outputLatencyMicros", Value::Int(0))])])),
        ("keepAliveSendStatsAsBody", Value::Bool(true)),
        ("protocolVersion", Value::String("1.0".into())),
    ])
}

/// HID touchscreen descriptor in the layout of lvalen91/carplayd receiver_core `info.rs`
/// (`touchscreen_descriptor`, a 5-byte report [touch][x u16][y u16]) with our geometry. A PLACEHOLDER:
/// the radio's own HID descriptor and report layout are not known yet (design §10 step 7).
fn touchscreen_descriptor(w: u16, h: u16) -> Vec<u8> {
    let mut d = vec![
        0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01, 0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, 0x05, 0x0D, 0x09, 0x33, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01,
        0x81, 0x02, 0x75, 0x07, 0x95, 0x01, 0x81, 0x01, 0x05, 0x01, 0x09, 0x30, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, 0x81, 0x02, 0x09,
        0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, 0x81, 0x02, 0xC0, 0xC0,
    ];
    d[39..41].copy_from_slice(&w.to_le_bytes());
    d[52..54].copy_from_slice(&h.to_le_bytes());
    d
}

fn mode(rid: i64) -> Value {
    Value::dict(vec![
        ("resourceID", Value::Int(rid)),
        ("transferType", Value::Int(1)),
        ("transferPriority", Value::Int(100)),
        ("takeConstraint", Value::Int(100)),
        ("borrowConstraint", Value::Int(100)),
    ])
}

pub fn build(radio: &Value, profile: &Profile, id: &Identity, display: &Display) -> Value {
    let mut v = match radio {
        Value::Dict(_) => radio.clone(),
        _ => radio_fallback(),
    };
    let s = |x: &str| Value::String(x.to_string());
    v.set("deviceID", s(&id.device_id));
    v.set("macAddress", s(&id.device_id));
    v.set("features", Value::Int(profile.features64() as i64));
    v.set("statusFlags", Value::Int(profile.flags as i64));
    v.set("model", s(&profile.model));
    v.set("sourceVersion", s(&profile.srcvers));
    v.set("name", s(&id.name));
    v.set("keepAliveLowPower", Value::Bool(true));
    v.set("txtAirPlay", Value::Data(crate::airplay::txt_bytes(&id.txt)));
    v.remove("pk");
    v.remove("pi");
    if let Some(pk) = id.pk {
        v.set("pk", Value::Data(pk.to_vec()));
        if !id.pi.is_empty() {
            v.set("pi", s(&id.pi));
        }
    }
    if v.get("displays").is_none() {
        v.set(
            "displays",
            Value::Array(vec![Value::dict(vec![
                ("uuid", s(DISPLAY_UUID)),
                ("widthPixels", Value::Int(display.width)),
                ("heightPixels", Value::Int(display.height)),
                ("widthPhysical", Value::Int(142)),
                ("heightPhysical", Value::Int(85)),
                ("maxFPS", Value::Int(display.fps)),
                ("features", Value::Int(0x0A)),
                ("primaryInputDevice", Value::Int(0)),
                ("type", Value::Int(110)),
            ])]),
        );
    }
    if v.get("hidDevices").is_none() {
        v.set(
            "hidDevices",
            Value::Array(vec![Value::dict(vec![
                ("uuid", s("1")),
                ("name", s("RCD330 Touchscreen")),
                ("displayUUID", s(DISPLAY_UUID)),
                ("hidProductID", Value::Int(1)),
                ("hidVendorID", Value::Int(0x05AC)),
                ("hidCountryCode", Value::Int(0)),
                ("hidDescriptor", Value::Data(touchscreen_descriptor(display.width as u16, display.height as u16))),
            ])]),
        );
    }
    if v.get("modes").is_none() {
        v.set("modes", Value::dict(vec![("resources", Value::Array(vec![mode(1), mode(2)]))]));
    }
    v
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::translate::plist::{decode, encode};

    #[test]
    fn info_carries_identity_and_radio_formats() {
        let profile = crate::airplay::preset("carplay").unwrap();
        let id = Identity { device_id: "02:AA:BB:CC:DD:EE".into(), name: "RCD330 AIR".into(), pk: Some([7; 32]), pi: "PI".into(), txt: vec!["a=b".into()] };
        let mut radio = radio_fallback();
        radio.set("deviceID", Value::String("00:00:00:00:00:00".into()));
        radio.set("features", Value::Int(0x1_4444_0B80));
        let v = decode(&encode(&build(&radio, &profile, &id, &Display::default()))).unwrap();
        assert_eq!(v.get("deviceID").unwrap().str(), Some("02:AA:BB:CC:DD:EE"));
        assert_eq!(v.get("features").unwrap().int(), Some(0x61_4444_0B80));
        assert_eq!(v.get("pk"), Some(&Value::Data(vec![7; 32])));
        assert_eq!(v.get("audioFormats").unwrap().array().unwrap().len(), 2, "the radio's formats pass through");
        let disp = &v.get("displays").unwrap().array().unwrap()[0];
        let hid = &v.get("hidDevices").unwrap().array().unwrap()[0];
        assert_eq!(disp.get("uuid"), hid.get("displayUUID"));
        let desc = match hid.get("hidDescriptor") { Some(Value::Data(d)) => d.clone(), _ => panic!() };
        assert_eq!((u16::from_le_bytes([desc[39], desc[40]]), u16::from_le_bytes([desc[52], desc[53]])), (800, 480));
        assert!(v.get("modes").is_some());
    }

    #[test]
    fn radio_displays_are_kept_if_present() {
        let profile = crate::airplay::preset("carplay").unwrap();
        let id = Identity { device_id: "x".into(), name: "n".into(), pk: None, pi: String::new(), txt: vec![] };
        let mut radio = radio_fallback();
        radio.set("displays", Value::Array(vec![]));
        let v = build(&radio, &profile, &id, &Display::default());
        assert_eq!(v.get("displays").unwrap().array().unwrap().len(), 0);
        assert!(v.get("pk").is_none());
    }
}
