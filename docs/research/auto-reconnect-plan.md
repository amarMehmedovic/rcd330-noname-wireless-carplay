# Auto-reconnect: plan (16 Dec 2026)

Goal: get in the car, the radio starts, and wireless CarPlay comes back by itself. Nobody touches the phone.

**Short answer.** Most of the reconnect logic already exists in `wcpd`: it remembers the phone and calls it over
Bluetooth from the car. None of it has run with a dongle yet. Two things are missing. (1) A mode that runs on every
start. Today wireless runs only in a 5-minute card test. (2) Proof that the pairing data survives a restart on the
radio. The first step costs no code: run the same card test twice on the dongle trip (see "Next step").

Tags: **[car]** seen on the real radio, **[emu]** seen in the emulator, **[code]** read in our source only,
**[mofman docs]** from mofman's public docs (his Rust code was not opened), **[est]** estimate.

## 1. How a session starts today

1. `run.sh` starts only after a card trigger: `wcp-test` → arm → restart → test boot, 5 minutes [car, W004].
   Order in the test boot: unpack the programs to RAM, load the modules, start the AP (`RCD330-TEST`), Bluetooth
   (`RCD330 AIR`), then `wcpd` with the translator.
2. Bluetooth pairing happens on the phone the first time. Each new link key is saved to `/pss2/wcp/bt-keys` (up to
   8 phones), and the phone list to `/pss2/wcp/phones` [code].
3. iAP2 over RFCOMM. The Apple chip authenticates. The radio sends the Wi-Fi details (0x5703) and **CarPlayStartSession
   0x4301**: SSID, password, channel, IP, port, `deviceid` (the dongle's Wi-Fi MAC), and the car's public key [code].
4. The iPhone joins the AP and connects to the translator: pair-verify, auth-setup, SETUP, and so on
   (`docs/design/translator-design.md` §3) [emu with the fake iPhone].

**Second start with a phone that is already paired** [code]:
- `wcpd` reloads the saved link keys into the kernel (mgmt Load Link Keys).
- Page scan is always on, so a known phone can connect to the radio.
- `wcpd` also **calls the phone itself** (`main.rs`, known-phones loop → `bt::connect_phone`): SDP lookup of the
  phone's iAP2 service, then an outgoing RFCOMM connection. Most recently used phone first; the first try is at once,
  then waits of 2 / 4 / 8 / 15 s.
- It stays discoverable for 600 s, then hides if it knows a phone.
- It keeps the car's pairing key (`car-key`) and `pi` in `/pss2/wcp`, so the phone sees the same receiver every time.
- The Wi-Fi password is new for each test unless the first line of `wcp-test` sets it. 0x4301 carries the password
  every time, so a new password should not stop the reconnect [code; iOS behaviour unproven].
- The HMI remembers the phone by its serial (`WCP-` + Bluetooth address). For a known phone it goes straight to
  "Connecting through Apple CarPlay" without the Connect button [emu, run R1].

## 2. What real head units do, and what each project has

| Way to reconnect | Real units | mofman's wcp | Ours |
|---|---|---|---|
| Car calls the known iPhone over Bluetooth, then iAP2 → 0x4301 | yes (usual) | yes: "reconnects to the phones it knows, most recently used first" [mofman docs]; our `bt.rs` is ported from his | **yes, in code** (never run with a dongle) |
| iPhone opens Bluetooth to the car itself | yes | yes (page scan) | yes (page scan always on) [code] |
| iPhone rejoins a known Wi-Fi network and finds the car by mDNS | yes, for some units | password made once and stored (`ap.secret`) [mofman docs]; mDNS discovery not confirmed | mDNS `_airplay._tcp` announced [emu]; Wi-Fi password **not** stable |
| Car dials the iPhone's `_carplay-ctrl._tcp` with `GET /ctrl-int/1/connect` | the CCPA dongle does this | not in his docs or start script | **no** |

The `rx_connect.rs` in this repo (`carplayd/vendor/.../rx_connect.rs`) is from **lvalen91's carplayd**, not mofman's.
It is a wired (USB NCM) program: it browses `_carplay-ctrl._tcp` and sends the GET with
`AirPlay-Receiver-Device-ID` (MAC as a decimal number). It is useful as a reference for the dial-out, nothing more.

mofman's Desay mod starts on every boot with no trigger, and his docs say CarPlay "opens by itself about 20 seconds
after the car is switched on" [mofman docs].

## 3. Gaps

| # | Gap | State | Effort [est] | Risk |
|---|---|---|---|---|
| G1 | **Does the outgoing Bluetooth call work** with the RTL8821CU, the 3.0 kernel and a real iPhone? Our radio never had a dongle. The `bt.rs` comments about "the radio" come from mofman's Desay: there an iPhone answered the SDP search for the accessory UUID with an empty list, and the radio "needed a manual Bluetooth connect each start". That is a known way this can fail. We now ask for the phone-side UUID first. | in code, never run | 0 code: one car test (§5) | none (test only) |
| G2 | **Pairing data on `/pss2/wcp` must survive restarts.** `/pss2` is rw (sync) in normal mode [car], but our old marker in `/pss2/wcp` disappeared on the car, and the whole folder was gone at the next install [car]. Cause unknown (the stock update, or the recovery step at start that can reformat pss2, are suspects). If it happens again, the phone must pair again. | unknown, blocking | find out: 0.5 day + a car check; moving to `/opt/wcp/state` (read-only root, needs a rw window per new pairing, wiped by each WCPFULL flash): 1 day | medium |
| G3 | **A permanent ("auto") mode.** Today: card-gated, 5 minutes, and a restart before the test. Needed: run on every start with no time limit, no restart, no card. See §4. **Owner decision.** | not started | 3–5 days incl. rehearsal + native runs | medium–high (runs every start) |
| G4 | **Stable Wi-Fi password**, made once and stored (as mofman does), card file can override. Probably not required (0x4301 resends it). iOS may keep the network it joined; whether a changed password then costs time is unproven. A stable one avoids the question. | not started | 0.5 day | low |
| G5 | **Pairing prompt on reconnect.** In the listen test (`hk-pin` profile) a real iPhone redid pair-setup with the PIN on the 2nd try [real iPhone, desk test on Windows]. A PIN on every start would defeat the goal. With Bluetooth-provisioned keys it should be pair-verify only. | unknown, car only | depends on what the car shows | — |
| G6 | **Start-up time.** Car numbers: watcher at ~4 s, plug-in bound at ~5 s, unpack 6.6 s [car]. The rest is estimated: modules + 2 firmware loads 3–8 s, AP up 2–4 s, Bluetooth call + SDP + RFCOMM 2–5 s, iAP2 + chip 1–2 s, iPhone joins Wi-Fi + DHCP 3–8 s, AirPlay setup to the first frame 2–4 s. **About 25–45 s from power-on** (mofman: ~20 s). Auto mode skips the ~24 s card wait and the restart. | measure first | 1–2 days of tuning after the first numbers (e.g. unpack while the modules load) | low |
| G7 | **`_carplay-ctrl` dial-out** (as a fallback): if the iPhone joins Wi-Fi but does not connect, browse mDNS (IPv6 only on this kernel) and send the GET. Only worth doing if the car test shows the iPhone announcing `_carplay-ctrl._tcp` and then waiting. | not started | 1–2 days | low (one outgoing request) |
| G8 | **Two Bluetooth radios in the car.** The stock C210 module stays connected for calls; the dongle is a second car device. How iOS handles both (and `disableBluetooth`) is unknown. | car only | — | — |
| G9 | **Cold start or wake from standby?** Whether "getting in the car" is a fresh boot or a wake (Linux may keep running in standby) changes G3 and G6. | car only | — | — |
| G10 | **iPhone setting:** CarPlay must be allowed while the phone is locked [mofman docs]. | owner sets it once | — | — |

## 4. Auto mode: proposed design (for the owner to decide)

- **Switch:** a card file (e.g. `wcp-auto`) writes a flag once. Ways off: a card file (`wcp-auto-off`), a fail-safe
  counter, or reflashing WCPFULL (it wipes `/opt/wcp`).
- **Where the flag, counter and password live:** depends on G2. If `/pss2` proves reliable, there (rw, no root writes). If not, `/opt/wcp/state` with one rw window when the flag changes; the counter then needs another home (it changes each start).
- **Only with the dongle in:** at ~4 s the watcher looks for the dongle's exact USB ID in `/sys/bus/usb/devices`. No
  dongle means no bind and nothing of ours runs: a fully stock start, so cable CarPlay works as it does today. With
  the dongle in, the one USB port is taken anyway, so the cable path cannot be in use. This limits the risk to starts
  where the owner chose wireless.
  **Open risk:** the check must be done before `carplayd` starts (~5 s), and how soon the dongle shows up on USB on
  the car is not measured. The dongle may also first appear as a CD drive with a different ID; `wcp-eject` sits in
  the archive that takes 6.6 s to unpack. W005's dongle logging should answer this. Fallback: bind on every start
  while the flag is set (wider risk: cable starts go through the plug-in too, as in the W004 test boot).
- **With the dongle:** bind the plug-in at once (as the test boot does; the plug-in's stock mode carried cable CarPlay
  on the car [car]), unpack, start AP + Bluetooth + `wcpd`, with no time limit. The standby handling that exists
  today stays (end the session, grace period, start again on wake) [emu].
- **Fail-safe:** write an attempt marker on `/pss2` before the bind, clear it after ~2 minutes of normal running.
  After 3 attempts in a row that were never cleared, auto mode turns itself off (same idea as WCPPHONES).
- **Writes:** logs stay in RAM; at most one short history line per start; card logs only if a card holds `wcp-logs`.
  No root-fs writes per start.
- **Dongle pulled while driving:** this already ends the session and yields [emu]. A dongle plugged in later does
  nothing until the next start (keeps it simple).

## 5. What can be tested without the dongle

- **Native emulator + `fake-iphone-rs`:** a session with the stored car key and pair-verify only (already works:
  "second session remembered" [emu]); auto mode's start logic, fail-safe counter, dongle-present check (stand-in
  `/sys`), standby, cable yield; the `_carplay-ctrl` dial-out if the fake iPhone gets a small `_carplay-ctrl`
  responder.
- **`rehearse.sh`:** the auto flag, counter, password file, and no-dongle = stock start.
- **Not testable without the dongle:** the outgoing Bluetooth call (G1). `test/sim/fake_bt_controller.c` (57 lines) only
  answers an incoming connection and pairing; it has no HCI Create Connection and carries no ACL data (no SDP, no RFCOMM). Extending it would take days and still
  prove nothing about iOS. Also car-only: G2's cause, G5, G6, G8.

## 6. Next step (no code change)

On the dongle trip (`docs/car/DONGLE-TRIP.md`), across two car visits:

1. Visit 1: `wcp-test` with a fixed password as its first line (8–63 characters; the arm rename keeps the line).
   Pair the iPhone, get a session.
2. Visit 2: radio off and on, the same `wcp-test` again, and **do not touch the phone**. Read `wcp-pairing.txt` for
   "restored N paired phone(s)", "opened iAP2 to known phone", or "not reachable" (with the phone's SDP replies),
   and check whether the CarPlay page comes up and when.

This answers G1, G2 (do the keys survive a full off/on?), G5, and a first G6 number. Build auto mode (G3) only after
it passes and the owner agrees. If the keys are lost, fix G2 first.

Optional tiny logging addition (needs the owner's OK, it changes `run.sh`): at the watcher's start, one history line
saying whether `/pss2/wcp` and its files exist. That would track G2 on every start, with or without the card.
