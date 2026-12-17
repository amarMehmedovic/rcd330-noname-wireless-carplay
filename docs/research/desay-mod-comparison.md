# mofman's Desay mod compared with ours (16 Dec 2026)

**In short:**
- mofman's Desay mod needed five fixes before wireless CarPlay worked in a car. Two of them were "the radio cuts the
  dongle off".
- On the Noname 5614, our message sequence does not trigger the USB role switch. A normal session end does not trigger
  the USB power reset either. One stock button probably can: **Disconnect** on the App-Connect page, during a session.
- The biggest real gaps are about the dongle: plugged in late (driver CD), coming back after a loss, and auto-start.
  They matter for daily use, not for the first car test.

Source: mofman's public repository [vw-rcd330-desay-b-version-air](https://github.com/mofman/vw-rcd330-desay-b-version-air)
(GPL-3.0; read 16 Dec 2026, 3 commits; no issues, discussions or releases). Its docs, start scripts, preload
libraries and Rust sources were read; nothing from it was run or built. Our side: this repository and static analysis
of the 5614 software. No code, binaries or addresses from either radio are in this page.

## Marks and evidence

| Mark | Meaning |
|---|---|
| ✅ | Built on our side (the tag says how far it is proven) |
| ⚠️ | Partly built, or built differently, with an open question |
| ❌ | Missing |
| ➖ | Not needed on the Noname (different software), or an extra we do not want |

Evidence tags (a cell without a tag describes our own source code or package):
- **[car]**: seen on the owner's radio.
- **[emu]**: seen in the whole-radio emulator.
- **[static]**: read from the 5614 programs, not run.
- **[mofman]**: what mofman's docs or code say.

**Nothing wireless has run on the real radio yet** (no dongle there so far). So ✅ never means "works in the car".

## The five fixes mofman lists (his `docs/how-it-works.md`)

| # | What it is | Why the Desay needed it | Ours | Evidence | What to do |
|---|---|---|---|---|---|
| 1 | **USB port mode.** Skip the "start CarPlay" step that flips the USB port to device mode | On the Desay, the CarPlay service switches the port to device mode at every session start. That drops the dongle within about 1.5 s [mofman] | ➖ (one residual risk) | On 5614 only `connect_mgr` switches the port. It does so for an Apple USB device, or when the HMI asks for it. On the CarPlay paths the HMI asks only if the last device message it got said "not in USB device mode". Our "device added" says device mode, so it should not ask [static; one branch, an add that follows a remove, not read]. No request in any emulator run with HMI logging, including R1's second, known-phone session (an add after a remove) [emu]. `carplay_App` has no USB control of its own; it only leaves a marker file when a phone connects [static]. The device plug-in's own role-switch calls do nothing on 5614 [static]. Confidence: medium-high | **Keep the "USB device mode" value in our device-added message as it is** (wired CarPlay does not use our messages, so it is untouched). Residual risk: if `connect_mgr` sends its own "device added" for the dongle, a later CarPlay start could make the HMI ask for a role switch. The target would be the dongle, which would most likely just refuse it. W008 logs it: the VMF log names a role-switch request (130:8), and the dongle log shows the kernel's last role-switch note |
| 2 | **USB power cut.** Skip the "reset the USB chip" step after a session while the dongle is on the port | After every session the Desay's App-Connect service cut the port's power for about 1.2 s. The dongle restarted, its Wi-Fi interface was re-created, and the Desay's mDNS never recovered (AirPlay never seen again) [mofman] | ⚠️ | On 5614 the HMI can ask the VIP for a USB reset (that it cuts the port's power is inferred). This happens at a CarPlay end only if a "switch to media" flag was set first. Only one place sets it: an action on the App-Connect "connected" page, **probably the stock Disconnect button** (inferred). A setting stored on the radio must also be on, and its value on the owner's car is unknown. Our own "device added" message clears the flag [static]. The other callers are Android Auto, CarLife and MirrorLink [static]. No reset request in the emulator runs [emu] | **W008:** the owner sheets say not to press Disconnect during a wireless session (end it on the phone); the dongle log records the dongle, its power state and the kernel's USB lines at each session's start and end and at any loss, and the VMF log names the HMI's USB reset request (130:7). Fix later: bring the dongle back up after any loss (row 24; risk: a loop that keeps restarting a failing dongle, so cap the tries; wired untouched because it acts only on the dongle's ID). Hiding Disconnect during a wireless session, as mofman does, would need the Phones add-on to act during a session, which the owner's rule for that add-on does not allow today: **owner's OK needed**; risk of a crash in the radio's screen program, so only with the add-on's existing safety checks. Confidence of this row: medium (the button and the power cut are both inferred) |
| 3 | **Audio formats.** Offer the iPhone Opus (16, 24, 48 kHz) and AAC-LC (44.1, 48 kHz) instead of plain PCM | The Desay's CarPlay software offered only PCM. Wireless CarPlay wants compressed audio [mofman] | ✅ (W008) | The `opus` audio preset offers Opus 16 and 24 kHz for voice (with the microphone), 48 kHz for alerts and the second stream, and AAC-LC 44.1 and 48 kHz for media: mofman's set (his iPhone picked **24 kHz** [mofman]). Each rate goes to the radio as PCM at the same rate (the radio takes 24 kHz mono both ways and 44.1 kHz stereo), so nothing is resampled. Build-machine end-to-end test for both rate sets; decoders in the emulator only [emu] | Use the `opus` preset first at the car |
| 4 | **Microphone in whole 20 ms packets** | The Desay sent 5 ms pieces. The iPhone answered with a decode error [mofman] | ✅ | The translator encodes the radio's microphone audio into whole 20 ms Opus frames [emu, never with a real microphone] | Check the first car call |
| 5 | **Second session.** Restart the AirPlay server when the phone comes back | The Desay's AirPlay server stayed in its old state after a session, so the next connection failed [mofman] | ✅ | Two sessions back to back work through the radio's own `carplayd`. The translator waits for the radio's "CarPlay closed" before the next one [emu] | Nothing until the car shows otherwise |

## Dongle handling

| # | What it is | Why the Desay needed it | Ours | Evidence | What to do |
|---|---|---|---|---|---|
| 6 | Driver CD ejected at start | Many RTL8821CU dongles first show up as a small CD holding Windows drivers [mofman] | ✅ | `run.sh` ejects it at the test's start, before loading the driver (same small tool as mofman's); since W008 also during the test (row 7) | none |
| 7 | **Driver CD ejected when the dongle is plugged in later** (a device rule runs the eject when the CD appears) | A dongle plugged in while the radio runs stays a CD. mofman also saw the radio cycle through "Loading USB…" [mofman] | ⚠️ (W008) | During a test the loop looks for the CD every 10 s and ejects it (3 tries per plug-in, 12 per test), logging the USB disks the radio has mounted at that moment. The dongle that then comes up is logged but not started (row 24). Outside a test nothing changes | Row 24 for the bring-up. Car: what `media` shows for the CD |
| 8 | Permanent "no CD" fix in the dongle's eFuse (mofman's separate `rtl-nocd` tool) | Removes the CD step for good. mofman recommends it [mofman] | ➖ | Not ours; cited only | The owner's call. It is permanent and can brick the dongle (mofman's own warning) |
| 9 | Wait for the dongle at start (45 s), then keep looking every 3 s | The dongle may come up late or be plugged in later [mofman] | ⚠️ | `run.sh` waits about 30 s at the test's start, then gives up for that test | With row 24 |
| 10 | Dongle pulled out: stop cleanly and wait for it to come back | A pulled or reset dongle must not leave stale processes [mofman] | ⚠️ | The translator ends the session cleanly when the dongle goes [emu]. Nothing brings it back up in the same test | **Row 24** |
| 11 | Wi-Fi interface named `wlan1` | The Desay's CarPlay library reports Wi-Fi only for `wlan1` [mofman] | ➖ | We pass our interface (`wlan0`) to the plug-in ourselves | none |
| 12 | Bluetooth firmware, then interface down/up | Fixes a too-small Bluetooth packet size after the firmware load [mofman] | ✅ | `wcpd` does down/up after the firmware load | none |
| 13 | Only RTL8821CU, one dongle | The kernel driver set [mofman] | ✅ | Same chip, same rule | none |
| 14 | App-Connect showed the dongle as "Realtek" and no CarPlay tile with the dongle in | The Desay's App-Connect treats the dongle as a phone [mofman] | ⚠️ | Our translator sends the iPhone's name to the tile [emu]. Not known yet: does `connect_mgr` treat the dongle (not an Apple device) as an Android phone and show "Device not supported"? | Look at the screen and the VMF log at the first dongle run |

## Wi-Fi access point

| # | What it is | Why the Desay needed it | Ours | Evidence | What to do |
|---|---|---|---|---|---|
| 15 | 5 GHz channel 36, falling back to 2.4 GHz channel 6 | CarPlay streams over 5 GHz [mofman] | ✅ | Same order | none |
| 16 | Country code set (regulatory domain), 802.11d | Not stated (lets the 5 GHz channels be used legally; inferred) [mofman] | ✅ (W008) | Default GB (mofman's value; a pick); `wcp-country.txt` on the card changes it. Given to the RTL8821CU driver as its own country when it loads (the radio has no CRDA and our cfg80211 no built-in database, so a country set later through cfg80211, as mofman's `iw reg set` does, would not reach the driver), and to hostapd (`country_code`, `ieee80211d`). The driver's country and its channel-36 line are logged. If hostapd refuses the new settings, W007's are tried last | Car: which channel came up |
| 17 | Wider channels tried first (80/40 MHz, then 20) | Not stated (more throughput; inferred) [mofman] | ⚠️ | 20 MHz only. That is enough for CarPlay's video bitrate (inferred) | Later, if the throughput log is poor |
| 18 | Apple vendor element in the access point's beacons and answers | Not stated [mofman] | ✅ (W008) | Sent in beacons, probe and association answers (`vendor_elements`, `assocresp_elements`; Apple's OUI, flags 0x20 plus the band, as mofman's). Checked in the rehearsal (the hostapd configuration per band); not seen on air | Car: does the iPhone join |
| 19 | DHCP gives the radio as router; small pool, short lease | Not stated [mofman] | ⚠️ | Our DHCP gives no router | Small; add if the iPhone drops the network as "no internet" |
| 20 | Stable network name and password, stored on the radio | The iPhone remembers the network, so it rejoins by itself [mofman] | ⚠️ | Random password per test (or the first line of `wcp-test`). Needed for auto-reconnect (`auto-reconnect-plan.md`) | With auto-start |

## Start, recovery and logs

| # | What it is | Why the Desay needed it | Ours | Evidence | What to do |
|---|---|---|---|---|---|
| 21 | Starts at every boot (wrapper around the stock CarPlay service) | Daily use [mofman] | ❌ (on purpose) | Card-gated test only, until the car proves the path | `auto-reconnect-plan.md` |
| 22 | Crash counter: 3 starts that die within 90 s → stock only | Never brick the radio's CarPlay [mofman] | ❌ | Not needed while it is card-gated. Needed with auto-start | With auto-start |
| 23 | `wcpd` restarted when it dies (up to 5 times) | A crash would end wireless until the next start [mofman] | ❌ | Logged only ("wcpd ended by itself") | With auto-start |
| 24 | Dongle comes back after a power cut or re-plug: tear down, then bring it up again | Covers rows 2, 9 and 10 [mofman] | ❌ | Not built | **W008 candidate** (medium): in the test loop, notice the dongle's return and redo driver, access point, Bluetooth and translator |
| 25 | Logs kept on the radio, size caps, kernel log of the previous boot | Find out what happened after the drive [mofman] | ⚠️ | Logs to the SD card during a test, plus a short history on the radio. No kernel log of the previous boot | Fine for tests |
| 26 | Card log copies while running; a read-only card remounted for the copy | The card is how the owner brings logs back [mofman] | ✅ | Copies about every 60 s; card remounted for writing only if needed [car] | none |
| 27 | Switch files on the card | Turn things on/off without a rebuild [mofman] | ✅ | `wcp-test`, `wcp-listen`, `wcp-nokey`, `wcp-airplay.txt`, `wcp-audio.txt`, `wcp-minutes.txt`, `wcp-standby.txt`, `wcp-ssh-off` | none |
| 28 | Standby: after a grace time stop Wi-Fi/Bluetooth, keep the dongle powered; back on wake | Ignition-off behaviour [mofman] | ✅ | Same design, 120 s grace [emu] | Car: does the VIP send standby at ignition off? |
| 29 | SSH (Dropbear), keys only | Remote debugging [mofman] | ✅ | During a test only, on the access point's address | none |
| 30 | Bluetooth discoverable for a limited time | Pairing window [mofman] | ✅ | 600 s | none |
| 31 | Installer refuses any firmware but the one it was made for | Safety [mofman] | ✅ | `build_full.py` input check (5614 only) | none |

## Desay-only parts and extras

Evidence for these rows is in the "What to do" cell.

| # | What it is | Why the Desay needed it | Ours | What to do |
|---|---|---|---|---|
| 32 | "Last mode" / "choose technology" calls skipped | The Desay's connection service crashed with no USB device [mofman] | ➖ | none (no such service; our messages stand in for `connect_mgr`) |
| 33 | Audio source status for the CarPlay sources | Desay audio routing [mofman] | ➖ | none |
| 34 | Public key added to the AirPlay mDNS record | Needed for the iPhone's pairing [mofman] | ✅ | We publish our own record with the key [emu] |
| 35 | Frame rate 60 in the display info | Smoother video [mofman] | ✅ | Already 60 [emu] |
| 36 | Phones button on App-Connect | Choose or forget phones [mofman] | ✅ | Our separate WCPPHONES package [emu] |
| 37 | Theme, radio station list, info row | Extras [mofman] | ➖ | none |

## Counts

37 rows (W008): ✅ 18 (built; most proven only in the emulator or the rehearsal, none wireless in the car), ⚠️ 9, ❌ 4
(three of them, rows 21–23, on purpose until auto-start), ➖ 6. Before W008: ✅ 15, ⚠️ 9, ❌ 7, ➖ 6.

## Proposed for W008

In order. Efforts are rough. **W008 (16 Dec 2026) has 1, 2, 3, 5 and 6** (country code included, with W007's access point
settings as the last try); 4 and 7 are not in it, nor the clean automatic restart (tabled by the owner). Item 1 as built
logs at the drivers' load, each wireless session's start and end, any dongle loss or arrival and the test's end (not
every minute); row 14 stays open until the first dongle run.

1. **Logging for the dongle trip** (½ day, `run.sh` + `wcpd` log lines only). At session start and end, and every
   minute:
   - is the dongle still on the port (its USB ID);
   - kernel log lines about role switches and USB disconnects since the last check (the kernel already logs every
     role-switch write; the car's cable run shows one);
   - any "device added/removed" from `connect_mgr` for a device that is not the phone;
   - whether the HMI asked for a USB reset or a role switch (its own log lines, if the radio logs them).
   This settles rows 1, 2 and 14 at the first dongle run.
2. **Eject the driver CD during the test** (½ day): look every 10 s, eject once per appearance, log what `media` does
   (row 7).
3. **Owner sheet line**: do not press Disconnect on the App-Connect page during a wireless session; end it on the
   phone (no code).
4. **Bring the dongle back after a loss** (1–2 days, emulator + rehearsal): covers power cuts, re-plugs and late
   plug-ins (rows 9, 10, 24).
5. **Audio offer**: add Opus 24 kHz and AAC-LC 44.1 kHz to the `opus` preset (½ day + emulator run) (row 3).
6. **Apple vendor element** in the access point (1 hour + emulator check) (row 18). Country code and DHCP router only
   if the first car log asks for them (rows 16, 19).
7. Only if the car shows a power cut at Disconnect, and only with the owner's OK (it changes the add-on's
   "App-Connect with no phone only" rule): hide that button during a wireless session from the Phones add-on (2–3
   days; the add-on is optional, so radios without it keep the risk).

Not proposed: anything for the role switch, as long as our device-added message keeps saying "USB device mode".
