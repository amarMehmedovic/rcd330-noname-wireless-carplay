# WCPPHONES: the "Phones" button on the App-Connect screen

**Nothing in this package has run on the real radio yet.** It was built and tested in the emulator only.
It is an add-on to the wireless install: **flash it only after WCPFULL has been installed and has done one
card test on your car without trouble** (see "Before flashing"). Flashing WCPFULL again later turns the button off
(the full update resets the start script); flash WCPPHONES again to get it back.

Packages (built from your own update file; do not share them):

- `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONES.tar`: installs the button
- `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONESREMOVE.tar`: removes only the button
- `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPREMOVE.tar`: removes the button **and** the wireless part

## What you get

- On the App-Connect screen (no phone connected), a **Phones** button next to Info, and the name of the phone
  in use to the right of it.
- Tap Phones: a list of up to 5 known phones and "+ Add phone". Tap a phone to switch to it, ✕ then
  "Forget this phone?" to remove it, anywhere else to close.
- **The button only shows while our wireless program (`wcpd`) is running.** With WCPFULL that is only during
  a card test, and `wcpd` needs the dongle plugged in. On a normal start without the card you will see the stock screen, and that is correct.

## What it changes

- Copies three files to its own folder `/opt/wcpui` (two small libraries, one check script).
- Changes **one line** of the radio's start script (`/opt/launch.sh`): the line that starts the radio's
  programs. The new line starts them exactly as before, plus our small library in front, and only if all its
  checks hold; otherwise it starts them exactly as stock.
- Adds one background line at the end of the start script (a check script that counts bad starts).
- Keeps a copy of the start script as it was.
- **The version in System information does not change** (it stays `5614-WCPF`, or `5614` without the wireless
  part). The way to see that the button is installed is the button itself.
- Nothing else: no kernel, bootloader, VIP or Bluetooth update, no stock file replaced, no settings wiped.
  The radio's `hmi` program is only changed in memory while it runs.

## How it differs from the wireless part (read this)

The wireless part of WCPFULL does nothing unless the SD card asks for it. **This package is active at every start**, with no card:
our library is loaded into the radio's screen program each time. That is why it has more risk.

## Risks, in plain words

- **The changed start line.** If the radio's own shell cannot read our line, the radio's programs might not
  start: no menu, so no remover, and only the UART console inside the radio helps. What was done against this:
  the line uses only shell features that the wireless part's scripts already use; the installer asks the radio's own
  shell to check the new start script (without running it) and leaves everything untouched if it objects (this
  catches a line the shell cannot read at all, not one it reads differently); if
  anything on the line fails while running, the radio starts as stock. The radio's real shell has never read
  this line; the emulator uses a different shell program.
- **A crash of the screen program** freezes the screen until you switch the radio off and on. The add-on then
  switches itself off for good (a crash writes a "disabled" note; three bad starts or two bad first drawings do
  the same), so the next start is stock.
- **The real graphics chip was never tested.** The button may look wrong or not appear. If it cannot draw, it
  draws nothing.
- **It only works on exactly your 5614 `hmi`.** It checks the file first; on anything else it does nothing.
- The update itself: a small package (only `/opt/wcpui` is written; no chip parts, no stock scripts). Installed and removed by
  the radio's own updater in the emulator (14 Dec 2026), not on the real radio.

## Before flashing

1. WCPFULL is installed and one card test went through (result files on the card). That shows the radio's
   shell runs our kind of script.
2. Stick: FAT32, **only** `…_WCPPHONES.tar` on it. Check it: `shasum -a 256` must match the list below.
   On the radio's "Select release" screen all our packages look the same (the name is cut off after "WCP"), so
   never have two on the stick.
3. Car parked, engine off, ignition on.

## Flash

Hold **Setup 5–6 s** → Software update/versions → Update software → select the release → Continue → Next.
The radio restarts by itself when done.

## What to look for

1. **After the restart: does everything work as before?** Radio, media, menus, cable CarPlay. If yes, the
   risky part is over.
2. A normal start without the card: App-Connect looks stock (no button). Correct.
3. During a wireless card test (`wcp-test` on the SD card, as in [WCPFULL-STEPS.md](WCPFULL-STEPS.md)): press APP with no phone
   connected. About 40 s after the radio started, the Phones button and the phone name should be there.
4. Tap Phones: the list opens. Take a photo of the screen with the list open, and one with it closed.
5. Start a wireless session, end it: the button should be back on App-Connect right away.
6. The button must **never** show on radio, media, CarPlay, the camera, or over the "Connect?" pop-ups. If it
   ever does, tell me where.

## Known quirks (not faults)

- While the volume bar or the mute sign shows over App-Connect, the button hides; a tap there opens Info.
- A tap on the phone's name opens Info (the stock Info area covers the whole bar).
- During a CarPlay session the APP key shows the stock screen with "Disconnect"; our button is not there.
- Only the first 5 phones are listed (no scrolling).
- The button appears about 30–40 s after the radio starts, not at once.
- The restart that a wireless card test does by itself does not count as a bad start: the start line sees the
  test's own restart note and starts the radio as stock during that shutdown, and the check script clears our
  marker (tested in the emulator with the real test script and a stand-in card; not on the radio).
- If the ignition goes off within the first ~40 s of a start, the next start is without the button (the add-on
  could not confirm the start was good). Three such starts in a row switch it off for good.
- If the button is switched off (by this or by a crash): **flash WCPPHONES again** to switch it back on.
- Why it switched off is written to a note inside the radio (`/pss2/wcpui/`), which cannot be read without the
  UART console. Copying that note to the SD card could be added to a later package if you want it.

## How to undo

- Only the button: flash `…_WCPPHONESREMOVE.tar`. The start script gets its original line back, `/opt/wcpui`
  and its notes are deleted. The wireless package stays.
- Everything: flash the new `…_WCPREMOVE.tar`. It removes the button first, then the wireless package, and puts
  the version back to 5614. Rehearsed in every order: the start script and `/pss1/stdplus.ini` come out
  byte-identical to the radio's own.
- The old WCPREMOVE (from before this package) does not know the button. If it was used, flash WCPPHONESREMOVE
  afterwards.
- Last resort: the UART console inside the radio.

## Checksums (SHA-256, 14 Dec 2026)

- WCPPHONES: `b84fe32b17bd8f320f22150c8f266c8972cca9aab08aa236482c658fa45f38f2`
- WCPPHONESREMOVE: `23a039c431eb8953f52e129cf5c81627b7c143d9f8e7334d40aca8640e51b058`
- WCPREMOVE (also removes the button): `3d2aee6916caa92d8aac00101f81088da04af14270a7b8bc635d037c2eec5427`
- WCPFULL: `526716b18829482bfaa1a0e89d3c1b50031f9ed95a008c4251fa276068b012ac` (the install package it goes on top of)
- Rebuilt 14 Dec 2026 after a review: the install and remove scripts now `sync` before each file swap; nothing else in
  these packages changed (`opt/wcpui` is byte-identical; the earlier `18f02e48…`, `fb0eb213…`, `aac608a8…` are in
  `build/packages/old/`).
