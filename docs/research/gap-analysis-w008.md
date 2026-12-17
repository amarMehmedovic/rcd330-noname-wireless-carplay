# Gap analysis after W008: what is still missing for wireless CarPlay (16 Dec 2026)

**In short:**
- The whole wireless chain exists in code and passed in the emulator with a fake iPhone. **No link of it has run on the
  car with the dongle**, so every "built" below means "built, not proven".
- Three cheap things before the dongle trip raise its chances most, none of them code: **run the desk test with the
  real dongle**, put **`wcp-audio.txt` = `opus`** on the card, and plan **a second visit** to check reconnecting.
- The rest waits for the trip's logs.

Tags: **[car]** seen on the owner's radio; **[emu]** seen in the emulator; **[code]** read in our source; **[static]** read
in the 5614 programs; **[mofman]** mofman's public Desay mod docs; **[qemu]** instructions counted for a Cortex-A9 under
QEMU on the build machine; **[est]** estimate.

## Priorities

### (A) Before the first dongle trip

| # | What | Effort | Why |
|---|---|---|---|
| A1 | **Desk test with the real dongle** (`scripts/desk-test.sh`, `DONGLE-TRIP.md` "At home first"). Built, never run with a real dongle | owner 10 min; fixes if it fails: 1–3 days | Settles at home: the RTL8821CU driver and Wi-Fi firmware on the radio's own 3.0 kernel, `wlan0` + `hci0`, the access point and its channel (country GB), Bluetooth firmware, pairing, iAP2 up to the certificate request. It cannot show the Apple chip, the Wi-Fi handover, a session, or the car's real USB port |
| A2 | **Sound setting for the trip:** add `wcp-audio.txt` with `opus` to the trip sheet's card list (a sheet change, no code). **Owner's call** | 10 min | The default is `pcm` [code], and the trip sheet does not mention `wcp-audio.txt`. PCM-only is the layout that gave no sound on the Desay [mofman]. Fallback in the same visit: if `opus` gives no picture at all, rerun with `pcm` |
| A3 | **Reconnect check on the trip:** a fixed Wi-Fi password as the first line of `wcp-test`, and a second visit with radio off/on and the phone untouched (`auto-reconnect-plan.md` §6). A sheet change, no code | 15 min | The trip sheet says "empty `wcp-test`". The second visit answers whether the Bluetooth keys on `/pss2/wcp` survive, whether the car can call the phone, and whether iOS asks for a PIN again |
| A4 | Optional: CPU temperature in the load log | 1–2 h | Nothing logs heat today (see the table) |
| A5 | Optional: count the instructions of the video re-key (ChaCha20 + AES) on the build machine, as was done for the decoders | ½ day | Only the decoders have a Cortex-A9 number (call ≈ 8–12 % of the core). The re-key runs on every video byte. Knowing early lets us speed it up before the car shows stutter |

### (B) Needs the trip's results first

| # | What | Effort | Trigger in the logs |
|---|---|---|---|
| B1 | Fix whatever link breaks first (driver, access point, pairing, iAP2, handover, pair-verify, `/info`, streams) | 1–5 days per break [est] | the first missing step in `wcp-result.txt` / `wcp-pairing.txt` / `wcp-translate.txt` |
| B2 | `_carplay-ctrl` dial-out (`GET /ctrl-int/1/connect`) | 1–2 days | the iPhone joins the Wi-Fi but never connects, and the packet log shows it announcing `_carplay-ctrl._tcp` |
| B3 | Bring the dongle back after a loss (comparison row 24) | 1–2 days | a `dongle LOST` block in `wcp-result.txt` |
| B4 | Hide Disconnect during a wireless session (Phones add-on; owner's OK) | 2–3 days | a dongle loss right after Disconnect, or 130:7 in `wcp-vmf.txt` |
| B5 | Audio: switch preset or fix the stream mapping | ½–3 days | no sound, or the session ends when sound starts (`wcp-translate.txt` stream lines) |
| B6 | Speed up the re-key or the audio | 1–3 days | `rewrap_us`, `cpu=`, `wcpd=` in the `stat` lines; `wcp-load.txt` |
| B7 | DHCP router option, wider channels (40/80 MHz) | ½ h; ½ day | iPhone drops the network; `wifi=` throughput low |
| B8 | Pairing data kept somewhere safer than `/pss2/wcp` | ½–1 day | A3's second visit pairs from scratch |
| B9 | Dongle shown as a phone on App-Connect (comparison row 14) | ½–2 days | photo + `connect_mgr`'s device messages in `wcp-vmf.txt` |
| B10 | Touch, knob or phone keys not working | ½–2 days | touch does nothing although `hid=` counts rise; log the first report's device ID then |

### (C) Later or optional

| # | What | Effort | Why later |
|---|---|---|---|
| C1 | **"Every start" mode** (no card, no restart, only with the dongle in), with its safety net: fail-safe counter, `wcpd` restart, stable Wi-Fi password (comparison rows 20–23; `auto-reconnect-plan.md` §4). Owner decides | 4–7 days | Daily use; pointless until one session works, and it runs at every start, so it needs the car's numbers |
| C2 | Clean automatic restart through the VIP (`clean-restart.md`; tabled by the owner) | ½–1 day + a car check | The knob restart works [car]; C1 makes the restart unnecessary anyway |
| C3 | Logs kept on the radio or fetched over SSH instead of card writes; kernel log of the previous start | 1 day | Card logs work for tests [car]; needed once there is no card (C1) |
| C4 | Start-up time tuning (target ~20–30 s from power-on) | 1–2 days | Needs the trip's timings |
| C5 | Long-drive checks: heat, Wi-Fi in traffic, two iPhones in the car | car time | Only meaningful once sessions are stable |
| C6 | Alps route (the radio's own Bluetooth instead of the dongle's) | weeks | Only if the dongle's Bluetooth proves a dead end |

## All areas at a glance

| Area | State | Evidence | Missing / what the trip shows |
|---|---|---|---|
| Dongle driver + Wi-Fi firmware on the 3.0 kernel | built; loads in the emulator, never with a dongle | `kernel/`, `run.sh` | A1 at home; car: `loading 8821cu result …`, `== network` in `wcp-result.txt` |
| Driver CD eject | at start and every 10 s during a test | `run.sh` `cdscan` | `driver CD (…)` lines |
| Bluetooth firmware, name, pairing agent | built; simulated phone paired [emu] | `wcpd` `hci.rs`, `ssp_agent.rs` | A1; car: `wcp-pairing.txt` |
| Apple chip | certificate (about 900 bytes, CP 2.0) and a test signature read on the car [car]; never checked by an iPhone | `mfi.rs` | `authentication accepted` in `wcp-pairing.txt` |
| iAP2 + Wi-Fi handover (0x4301) | ported from mofman's working code; fake phone only [emu] | `session.rs`, `proto.rs` | `identification accepted`, `tx 0x4301` |
| Access point (ch 36, GB, Apple element) | built; only the simulated radio ran hostapd [emu] | `run.sh` `start_ap` | `access point up: mode a channel 36 …` |
| iPhone joins Wi-Fi + DHCP | simulated phone only; no router given | `run.sh` `ap_addr` | `wcp-dhcp.txt`, `wcp-wifi.txt` |
| mDNS `_airplay._tcp` | own responder; radio's own responder may also announce on Wi-Fi [static] | `probe.rs`, `phase3-airplay-server.md` §2 | packet log in `wcp-translate.txt` (one record or two?) |
| `_carplay-ctrl` dial-out | not built | `auto-reconnect-plan.md` G7 | B2 |
| pair-setup / pair-verify | real iPhone passed over Wi-Fi from a PC (13 Dec) | `hap.rs` | `wcp-translate.txt` |
| `/info`, feature flags | radio's `/info` + our additions; 4 profiles on the card | `info.rs`, `airplay.rs` | `radio /info: …` line; whether iOS goes on to SETUP |
| `/auth-setup` through the radio's chip | relayed [emu, dummy chip] | `translate/mod.rs` | car only |
| Video: re-key, VPU, pacing, latency | 200/200 frames, 0 dropped [emu, ~5 fps]; VPU runs for cable CarPlay [car]; latency never measured | `stats.rs` | `stat` lines: `fps_in/out`, `drop`, `gap_ms`, `rewrap_us`; photos; latency only by feel (touch to screen) |
| Audio: media, Siri, calls, alerts, nav prompts | PCM default; `opus` preset decodes to PCM and encodes the mic [emu]; ducking forwarded | `audio.rs`, `transcode.rs` | A2; stream and preset lines in `wcp-translate.txt`; does sound play, does a call carry both ways |
| Touch, knob, phone keys (HID) | the radio's own `/info` lists its touchscreen, buttons, telephone keys and a generic device with IDs; we pass that list and the reports through; IDs stayed the same for the radio's whole start, across sessions [emu]. Our own placeholder is used only if the radio lists none | `info.rs`, `events.rs` | `radio /info: …` line, `hid=` counts; does touch work (B10) |
| Siri button | an event for it exists [static]; whether the voice key uses it or the button device: not seen | `events.rs` | press it on the trip |
| Calls with the radio's own Bluetooth | HMI drops hands-free on all phones when CarPlay starts [static], our sessions trigger it [emu] | `alps-route-plan.md` §3 | does the phone leave the radio's hands-free; a test call |
| Two Bluetooth cars on the iPhone | unknown | `auto-reconnect-plan.md` G8 | owner notes; `wcp-pairing.txt` |
| Session end, second session | clean end and a second session [emu] | `vmf.rs` (waits for "CarPlay closed") | end the session on the phone, start again |
| Reconnect after a restart | in code (car calls the known phone) | `main.rs`, `bt.rs` | A3 |
| Second iPhone | phone list (8), most recent first; Phones add-on | `phones.rs`, WCPPHONES | later (C5) |
| Standby / ignition | built [emu, injected]; VIP behaviour unknown | `run.sh` `power_tick`, `power.rs` | standby lines in `wcp-result.txt` (only if the ignition goes off during a test) |
| Cable priority | plug-in stock unless the flag + no live `usb0` + no Apple device; cable CarPlay through the plug-in [car] | `wcpdev.c`, `radio.rs` | cable after a wireless session in the same start: not seen |
| USB role switch / power cut | not triggered by our messages [static, emu]; Disconnect probably cuts power [static] | comparison rows 1–2 | `dongle (…)` blocks, 130:7/130:8 in `wcp-vmf.txt` |
| CPU headroom | cable CarPlay about 40 % on average [car]; decoders 2–12 % [qemu]; re-key unmeasured | `wcp-load.txt` on the car | `cpu=`, `procs=`, `wcpd=`, `carplayd=` |
| Heat | nothing logs it | — | A4 |
| 5 GHz throughput | 802.11n, 20 MHz only | `run.sh` | `wifi=` in `stat` lines (driver's station table, every 10 s) |
| "Every start" mode | not built (on purpose) | comparison rows 21–23 | C1 |
| Clean automatic restart | found, emulator only; tabled | `clean-restart.md` | C2 |
| Logs | card copies every ~60 s + SSH during a test [car] | `run.sh` | C3 |

## The comparison table re-checked against the W008 code

Rows of `desay-mod-comparison.md`:
- **✅ confirmed in the code:** 5 (waits for "CarPlay closed"), 6, 12 (Bluetooth down/up after the firmware), 15, 16,
  18, 26, 27, 28, 29, 30, 31, 34, 35. Row 1's ➖ rests on our "device added" message saying "USB device mode": it does.
- **✅ with a caveat:** 3 and 4 work only with `wcp-audio.txt` = `opus`; the default is `pcm` and the trip sheet does
  not mention it (A2).
- **Not re-checked here:** 13 (one dongle type) and 36 (Phones add-on, a separate package).
- **Each ⚠️ / ❌, and what closes it:** row 2 → B4; rows 7, 9, 10, 24 → B3; row 14 → B9; rows 17, 19 → B7;
  rows 20–23 → C1; row 25 → C3.

## Corrections to older pages (proposed, not edited here)

- `desay-mod-comparison.md`: row 24 still calls itself a W008 candidate (W008 did not build it); row 27's list lacks
  `wcp-country.txt`, `wcp-audio.txt`, `wcp-listen`, `wcp-ssh-key.pub`.
- `translator-design.md`: §2 row 12 says stream SETUP after RECORD is untested; run V2 (iPhone order) passed it [emu].
  §5 and §12 call the touch list a placeholder; in-session runs show the radio's own list is used (see the HID row).
- `DONGLE-TRIP.md`: A2 and A3 are proposed sheet changes; the sheet is unchanged.

## What only the car with the dongle can answer

Do not guess these; the trip's logs decide them: the driver with the real dongle on the car's port, the access point's
channel, the Apple chip's signature accepted by the iPhone, whether iOS starts wireless CarPlay against this `/info`,
the audio formats it picks, how the radio's touch reports arrive, real CPU and Wi-Fi numbers, whether the radio's own
App-Connect or USB handling cuts the dongle, and standby at ignition off.
