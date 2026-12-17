# Dongle trip: the first car test with the Wi-Fi dongle (owner checklist)

One page for the first wireless try with the ALFA AWUS036EACS (RTL8821CU) dongle. Flashing and the basics: [CAR-STEPS.md](CAR-STEPS.md); full details:
[WCPFULL-STEPS.md](WCPFULL-STEPS.md). Nothing here has run with a real dongle yet: this is the first time.

**Which build:** flash **W008** (System information then shows `5614-W008`). It is W007 plus, for this trip:
- the Wi-Fi country (default GB, see `wcp-country.txt` below), so the access point may use 5 GHz channel 36;
- Apple's marker in the access point's Wi-Fi announcements (as mofman's Desay mod sends it);
- a short dongle log at the start, at each wireless session's start and end, whenever the dongle drops off, and at
  the end (see "What to bring back");
- the dongle's driver "CD" ejected also when it shows up during the test;
- the `opus` sound setting also offers Opus 24 kHz (the rate mofman's iPhone picked) and AAC 44.1 kHz, as his mod does.

You still restart the radio with the two knobs (step 4), as since W006: the radio's own restart broke the sound.
Since W005 `usb0` (always there on your radio) counts as a cable only when its link is up.

## At home first (Mac, about 10 minutes)

1. Plug the dongle into the Mac. Docker Desktop must be running.
2. In the project folder, run `scripts/desk-test.sh --dry-run`. It must name the dongle's USB ID.
   - If it says `0bda:1a2b`, the dongle is showing its small driver "CD". Eject that CD in Finder and run it again.
3. Run `scripts/desk-test.sh`. It needs about 2 minutes to start. The check list should go green for:
   - the driver, then `wlan0` and `hci0`;
   - the access point `RCD330-TEST` and its password;
   - the Bluetooth name `RCD330 AIR`.
4. On the iPhone, go to Bluetooth and pair with **RCD330 AIR** (see "iPhone prompts" below).
   - Expected to stop at "certificate failed": the Mac has no Apple chip, and the radio in the car has one.
   - Pairing and the iAP2 start appearing is a pass.
5. Press Ctrl-C. The logs go to `build/desk-test/<date>/`. Check that the dongle is back in macOS.
   - If `wlan0` or `hci0` never appear, bring that folder back and do not go to the car yet.

If desk-test says the state does not match the package, the build helper has to remake `desk-state.tar` for W008 first.

## In the car (plan 10–15 minutes, engine running or parked with the ignition on)

Card (FAT32), with:
- an empty file **`wcp-test`**;
- a file **`wcp-minutes.txt`** whose first line is `10` (10 minutes instead of 5; pairing only opens about 1½
  minutes into the test).

Steps:
1. **No cable.** The car has one USB port: dongle in means wireless, cable out.
2. **Dongle in first**, then the card.
   - The dongle is only looked for once, about a minute after your restart (step 4). A dongle plugged in later is
     not used in that test (since W008 its driver "CD" is still ejected and it is logged).
   - Do not plug the cable in during the test.
3. **Wait a full minute** (it usually takes about 20 seconds; waiting longer costs nothing; do **not** hold the
   knobs sooner, or the test may not be armed and the card ends up `wcp-test.failed`). The radio arms the test: `wcp-test` becomes `wcp-test.armed` and `wcp-status.txt`
   says "armed". The radio itself shows nothing and does **not** restart.
4. **Hold the two knobs until the radio restarts.** Leave the card and the dongle in. The next start is the test
   start; the test runs 5 minutes (10 with the `wcp-minutes.txt` above).
   If nothing of the test happens after the knob restart (no pairing, `wcp-test.armed` still on the card), switch the radio fully off and on once. Bring the card back either way.
   **Why you restart it yourself (since W006):** in W004 and W005 the radio restarted itself, and after that restart its sound was broken (cable CarPlay cut out with crackle; then no sound at all, FM and touch sounds too). Our restart skipped the step the radio's own updater does first (it tells the VIP, the chip that runs the amplifier). The two-knob restart goes through that chip. So the radio no longer restarts itself. The knob restart with our files has never run on the car yet.
5. After the restart, wait about **1½ minutes**. The radio loads the driver, starts Wi-Fi and Bluetooth, and opens
   pairing.
6. iPhone: Bluetooth and Wi-Fi both **on**, then **Settings → Bluetooth → RCD330 AIR**. Accept the prompts below.
7. If the radio shows "New device detected… Connect", press **Connect** within about 30 seconds.
8. If nothing happens for 2 minutes, switch the iPhone's Wi-Fi off and on once.
9. Watch for the CarPlay screen. Take photos and note the times roughly. If CarPlay comes up, also check:
   - sound;
   - the APP key showing the iPhone's name.

   **Don't press Disconnect on App-Connect during a wireless session** (it probably cuts the USB port's power, and the dongle with it). End a session on the iPhone, or
   let the test end.
10. Keep the radio on until the 10 minutes are over (`wcp-status.txt` then says "test ended").

**iPhone prompts (accept each):**
- "Bluetooth Pairing Request… RCD330 AIR". A code is shown: tap **Pair** (the radio confirms by itself).
- "Use CarPlay with RCD330 AIR?" (or "Allow CarPlay?"): tap **Use CarPlay** / **Allow**.
- "Allow CarPlay while locked?": tap **Allow**.
- A request to share contacts/notifications may appear. Either answer is fine.
- The iPhone joins the Wi-Fi `RCD330-TEST` by itself; you do not type a password.

If you tried before, first remove any old **RCD330 AIR** under Bluetooth ("Forget This Device") and any old
**RCD330-TEST** under Wi-Fi.

**To try again in the same visit:**
1. Wait until the test has ended.
2. Take the card out. On a computer, rename `wcp-test.used` to `wcp-test`.
3. Wait 20 seconds, then put the card back in. The radio only notices a card when it goes in.
   In the same start (no switch-off since the test) the test runs again at once, no restart. If the radio was
   off in between, it arms again: then wait a minute and hold the two knobs as in steps 3 and 4.

Optional second try, if the iPhone never offers CarPlay: put `wcp-airplay.txt` on the card with `carplay-hk` in its
first line.

**Wi-Fi country (`wcp-country.txt`, optional):** the radio's Wi-Fi uses country **GB** unless the card has a file
`wcp-country.txt` with another two-letter code in its first line (e.g. `DE`, `AT`, `BA`; anything else means GB). GB is
just a pick: mofman's car used it, and all EU countries have the same rules for channel 36. The country goes to the
Wi-Fi driver (which channels it may send on) and into the access point's announcements. If the access point still
comes up on channel 6 (2.4 GHz), `wcp-result.txt` shows why (see below).

## What to bring back

- **The whole SD card's `wcp-*` files.** The most important ones:
  - `wcp-status.txt`, `wcp-result.txt`: each step; the dongle's USB ID and speed; driver and firmware; the access
    point's channel; the Apple chip's certificate size;
  - `wcp-pairing.txt`: Bluetooth, iAP2, Wi-Fi handover;
  - `wcp-translate.txt`: what the iPhone asked over Wi-Fi; the AirPlay profile used;
  - `wcp-wifi.txt`, `wcp-dhcp.txt`, `wcp-plugin.txt`, `wcp-vmf.txt`, `wcp-load.txt`, `wcp-threads.txt`.
- Photos or notes: what the radio and the iPhone showed, and when.
- These files name your radio and phone: send them to Claude, do not post them.

**New lines in `wcp-result.txt` (W008):**
- `== Wi-Fi country: GB (default)` (or `from wcp-country.txt`), and `result 0 (rtw_country_code=GB)` at the driver load.
- `== Wi-Fi country in the driver (…)`: after the driver load and once the access point is up: the country the driver
  took and its lines for channels 36 and 6 (`scan_type:0` = it may send there, `1` = listen only).
- `access point up: mode a channel 36, country GB + Apple element` (5 GHz, the new settings). If that fails it tries
  2.4 GHz channel 6, then both again with exactly W007's settings (`W007 settings: no country, no Apple element`).
- `== dongle (<when>) up=…: usb: <port>=<ID>/<speed>/<power> …; wlan0 …; hci0 …; usb0 …; last role switch: …; USB disks: …`
  followed by `k:` lines (the kernel's USB lines since the last block). `<when>` is: after loading the drivers, wireless
  session start, wireless session end, dongle LOST, dongle came, end of the test. A "dongle LOST" in the middle of a
  session is the key finding: note what you did just before (Disconnect pressed? session ended on the iPhone?).
- `== … driver CD (…): … is 0bda:1a2b …: eject, try 1 of 3`: the dongle showed up as its driver CD and was ejected
  (at most 3 tries per plug-in). `USB disks mounted by the radio:` shows whether the radio mounted the CD itself.
- In `wcp-vmf.txt`: `HMI asks connect_mgr for a USB device reset` or `… for a USB ROLE SWITCH`, if the radio's screen
  program asks for either during the test (both would cut the dongle off).

**The sound cuts (separate question):** in one drive, listen to cable CarPlay with the card in but **no** `wcp-test`
on it.
- With W005, our script never touches a card that is just sitting there.
- If the cuts still come every ~10 s, they are not ours.
- A test boot adds our own load log and the minute-by-minute card copies, so it is not a clean comparison.

## Wi-Fi join with the real dongle (desk test, 17 Dec 2026)

The first desk test with the real dongle: driver, access point, Bluetooth pairing and iAP2 all worked, but an iPhone
**could not join the Wi-Fi** `RCD330-TEST` by hand (correct password; the iPhone gave up after about 6 seconds, twice).
So W008 cannot do wireless CarPlay: **do not take W008 to the car for a wireless try.**

**Cause (found in the source code; the fix below then worked with the owner's iPhone at the desk, 17 Dec 2026:
WPA2 handshake done, address given, tick on the iPhone):** the Wi-Fi driver lets the
iPhone in on its own, then has to tell `hostapd` (the program that does the password check) about it. On the radio's
old Linux 3.0 that message went out in a form `hostapd` does not use, and `hostapd` was also listening in the wrong
place (a "monitor" interface this driver never feeds). So `hostapd` never started the password exchange, and the
iPhone left. The earlier emulator tests used a simulated Wi-Fi card, which reports the iPhone the standard way, so
they could not show this.

**Fix (in the next build, W009; W008 does not have it):**
- the Wi-Fi driver now reports a joining phone the standard way (`RTW_USE_CFG80211_STA_EVENT`), and refuses the
  monitor interface, so `hostapd` takes the driver's report (`kernel/patches/11-…`);
- our `cfg80211` module passes the phone's join details with that report, as Linux 3.1 and newer do
  (`kernel/patches/04-…`).

**Diagnostic card files (new; without them nothing changes):**
- `wcp-hostapd-debug` (empty file): `hostapd` writes its full debug log (no keys) into `wcp-wifi.txt`.
- `wcp-ap.txt` with the first line `open`: an **open** Wi-Fi without a password, only to check whether a phone can
  join at all. CarPlay cannot work with it. Never put it on the card for a normal test.

Desk test of a build that is not in `flash/`: `scripts/desk-test.sh --package <the WCPFULL tar> --hostapd-debug`
(also `--ap open`). On the iPhone, first **Forget This Network** for `RCD330-TEST`: the password is new every run.

Watch item: in one desk run the dongle dropped off USB 46 s in (Bluetooth part, before Wi-Fi started); unplugging and
plugging it in again fixed it. If `wcp-result.txt` shows "dongle LOST" in the car, note it.
