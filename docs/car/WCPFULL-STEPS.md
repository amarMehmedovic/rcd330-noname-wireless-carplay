# WCPFULL: install and test wireless CarPlay (the owner sheet)

**Short version for the car: [CAR-STEPS.md](CAR-STEPS.md) (one page).** This sheet is the full reference.

**What has run on the real radio (16 Dec 2026, builds W004–W006):** the install (version mark `5614-W…`), the card
trigger at any time, the test start with the plug-in loaded before CarPlay starts, cable CarPlay through it with
normal sound (after the two-knob restart, W006), the logs and the boot history. **Not yet:** anything with the
dongle (Wi-Fi, Bluetooth pairing, wireless CarPlay). A test **without** the dongle still measures the radio's load
(see "Load log").

Package: `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar`. It is the **only install package** of this project
(owner's decision, 15 Dec 2026). You build it on your machine from your own 5614 update file (`scripts/build/build-all.sh`
puts it in the git-ignored `flash/` folder, with its line in `SHA256SUMS`). Do not share it.

## Which radios: check this first

> WCPFULL is the **complete VW 5614 update** plus our files. Check System information (or hold **Setup** 5–6 s →
> Software update/versions):
> - **Part number 6RD035187B**, a **Noname** radio (not the Desay, which has the same number);
> - **Software 5614** (or `5614-W…` from an earlier WCPFULL): **tested on a real radio**;
> - **older software:** works like VW's own 5614 update (the radio ends up on 5614); not tried here;
> - **newer software:** it **downgrades** the radio to 5614, like VW's own 5614 file would; not tried here.

Why, in plain words:

- **The radio's updater takes it on any software version.** It only checks brand and platform (VW PQ) and that the
  version is *different* (older and newer both pass), the same as for VW's own file. It checks no part number,
  hardware version or region, and ignores whether the update's scripts succeed.
- **It updates the chip parts whose version differs**: the car-side chip (VIP: bootloader and program), the
  bootloader, the kernel and the Bluetooth firmware. On a radio on 5614 they are equal and **skipped** (kernel,
  bootloader, Bluetooth seen in the emulator; VIP from the updater's code). From older software they are updated
  to 5614, as VW's own 5614 update would do.
- **From newer software** every one of them goes back to 5614 (the updater has no downgrade protection), as with
  VW's own 5614 file. Not tried here.
- **6RD035187B is also the part number of the Desay version.** The Desay uses `.bin` update files and should ignore
  this `.tar` (inferred, not tried). Desay owners want
  [mofman's Desay mod](https://github.com/mofman/vw-rcd330-desay-b-version-air).

## What it is

Your own 5614 update file, unchanged, with three small additions:

- the wireless files (`/opt/wcp`);
- two lines in the radio's start script (`/opt/launch.sh`);
- System information shows **5614-W008** (this build's number; older builds showed W004 to W007). **The number goes up with every new WCPFULL build**,
  so you can always see which build is on the radio. (Builds 1–3 showed `5614-WCPF`.)

Every one of the 3706 files in your update file is still in it, byte for byte and in the same order. Only two
files change:

- `opt/stdplus.ini`: the version 7.4.0.3 becomes 7.4.0.4, so the radio accepts it (see below).
- `script/after_app_update.sh`: a short wrapper. It runs the radio's own after-script first (kept unchanged as
  `after_app_update.stock.sh`). If that script fails, the wrapper stops there. If it succeeds, the wrapper:
  1. checks that the radio has room for our files (below);
  2. copies our files from the USB stick into `/opt/wcp` and checks every one against its checksum
     (`MANIFEST.sha256`). They are small now: two scripts, a tool box (`busybox`), the CarPlay plug-in, and **one
     compressed archive** (`programs.tar.xz`) that holds all our programs;
  3. adds the two `launch.sh` lines (only if every file arrived whole);
  4. sets the version mark and the version to 7.4.0.5 (since W007; before: back to 7.4.0.3).

Our files sit in the package in a folder of their own (`wcp/`) that the radio's updater never copies. So the updater
puts **all of the radio's own files in place first**; our files come only afterwards, from the wrapper.

### If the radio has too little room

The radio's programs and ours share one storage area (about 208 MiB; the radio's own files take most of it).

**What your radio told us (first flash, 15 Dec 2026):** after the whole update it had **31452 KiB (30.7 MiB) free**.
The package of that day needed 32472 KiB (7.9 MiB of files + 24 MiB kept spare), so it was 1 MiB short and, as
designed, installed nothing of ours. The radio stayed a normal 5614.

**What changed:** our programs are now stored **compressed** on the radio. On the radio's storage our files take
**2.7 MiB** instead of 7.9. The wrapper copies them if at least **27304 KiB (26.7 MiB)** are free: our 2.7 MiB plus
the same 24 MiB kept spare (the radio's updater needs roughly 15–18 MiB there for its own safety copy at every
later update: WCPPHONES, a reflash, your plain VW update). Your radio's 30.7 MiB is 4 MiB more than that.

The programs are only unpacked when a card test starts, and **into memory (RAM), never onto the storage**:
- The radio's own small memory disk (`/tmp`, 5 MB, shared with the radio's programs) is left alone. Our test makes
  its **own** memory disk (`/tmp/wcp`, at most 24 MiB) for the unpacked programs and the logs.
- `wcp-boot-trace.txt` (since 16 Dec 2026): what the start-up step that loads our CarPlay part did in each test boot,
  step by step, and why it stopped if it did. It is only ever added to, so boot 1's part is still there after boot 2.
  Bring it back always, also when the test says `wcp-test.failed`.
- Before that it checks the free memory. Below 88 MiB free it does nothing at all (the card's `wcp-test` becomes
  `wcp-test.failed`, `wcp-result.txt` says why). The emulator shows about 650 MiB free; your radio's real number
  will be in the logs.
- It checks the archive's checksum, unpacks it, then checks every unpacked file (1.4 seconds in the emulator;
  expect 4–9 seconds on the radio, which is slower). If anything is
  wrong, nothing of ours runs and `wcp-result.txt` says why.
- At the end of the test the unpacked programs are deleted again. After a restart nothing is left in memory.

**If the radio has too little room, our part simply isn't installed.** Nothing of ours is left behind, the start
script stays the radio's own, and System information then shows **5614**: the radio keeps the stock 5614 software from your
update file, only our part is missing. The same happens if the wrapper cannot find the package on the stick or a file
of ours arrived damaged. What this changes: our files no longer take room while the updater copies the radio's own
files. (Tested in the emulator only.)

The wrapper writes a note, `wcp-install.txt`, onto the USB stick next to the package: how much room the radio
had, how much was needed, and whether our part went on.

New: below that, a part named **"== system"**. It is a look at your radio that answers open questions (how much
memory it has, how its storage is laid out, which versions and tools it has, how long the update took). It is
**read-only**: it only reads status files, lists a few device names without opening them, and has a time limit
(10 seconds in all). It is written whether or not our part was installed, and it cannot change the result.

**Please send `wcp-install.txt` to Claude, and do not post it publicly:** it names your radio (part number, versions).
It is your file and never goes into the repository.

The build refuses any update file that is not a whole 5614 6.5" VW PQ ROW update. It prints the file's checksum and
warns loudly if it is not the file this project was tested with.

### Without the SD card the radio is stock

With no card holding `wcp-test`, none of our programs load and the CarPlay plug-in wrapper is not used. Cable
CarPlay works exactly as before. What does run (since W004):
- **one small script stays running** the whole time the radio is on. Every 10 s it reads the list of mounted drives and
  checks whether an SD card holds `wcp-test` (no programs started for that, nothing written to the card);
- **at every start it writes one line** to its own history on the radio's storage (`/opt/wcp/state/history.txt`, at
  most 8 KiB, oldest lines dropped), and one more line when a card comes or goes. For that it makes the radio's system
  storage **writable for a moment** (normally it is read-only while the radio runs) and read-only again right after.

## What the radio's own scripts do (unchanged, they ran in the emulator)

- **Before the copy:**
  - deletes `/opt/gresfiles` (the update puts it back);
  - writes the boot logo partition from the update's `logo.bin`.
- **After the copy:**
  - empties `/pss2/app_data`;
  - deletes `/race/database`, `/race/inter`, `/race/iPOD_logos`, `/race/mountab` and `/race/mount/base`.
- These scripts never touch `/opt/wcp` or `/pss2/wcp`.

A plain stock install of your file does exactly the same.

## Your settings (coding) and paired phones

Checked in the emulator, line by line, against a plain install of your unchanged file from the same starting state.
After the first normal start, `/pss1/stdplus.ini` was the same as after the stock install, except for the
`5614-W004` mark. Your coding is carried over exactly the way a stock install carries it. The values in the
emulator (BT=1, CODINGS=3, RVC=1, part number, Bluetooth C210) are the emulator's, not read from your radio.

The same happens with a stock install:
- `/pss1/stdplus.ini` is rebuilt from the new one (the updater deletes it);
- the key order in `[VIP]` changes;
- `/pss2/app_data` is emptied: **paired phones and the phonebook are wiped** (the radio recreates empty files).
  Pair your phone again afterwards.

## Why the version change

The radio's menu refuses an update with the same software version (`AP_VER`) as the installed one. In the emulator,
your unchanged file was refused with "Error: Variant conflict". The package's copy says 7.4.0.4 (a one-character
change; the file keeps its size).

**Since W007 the radio ends up on 7.4.0.5** (W006 and older put 7.4.0.3 back). 7.4.0.5 differs from both:
- WCPFULL (7.4.0.4) can be flashed again, also the very same build (to read the history in `wcp-install.txt`);
- **your plain VW 5614 update (7.4.0.3) is accepted: that is the way back to stock** (see "How to undo");
- WCPPHONES and WCPPHONESREMOVE should be accepted too (7.4.9.9; inferred, not tried).

This also holds when our files did not go on (too little room, a damaged file) and when the radio's own after-script
failed. In the 5614 programs only the updater compares this number (checked from the code, not on the car);
`pwr_agent` passes it on in a version message whose readers were not followed. The real radio has never run with
7.4.0.5: if anything looks wrong, your plain VW update takes it back to 7.4.0.3. Note: `wcp-install.txt` still shows
`AP_VER=7.4.0.4`, because its report is written before the version is changed.
Seen in the emulator (16 Dec 2026, the radio's own updater, normal mode from the menu): after W007, `AP_VER` is 7.4.0.5
in both `stdplus.ini` files and System information shows 5614-W007; your plain update and W007 again were both
accepted (`flag.ini` written, past "Are you sure"/"Attention"); a stock radio (7.4.0.3) with your plain update still
showed "Error: Variant conflict", as a control. The real radio's menu has not tried it yet.

A radio still on W006 or older has 7.4.0.3: there your plain VW update is refused. Flash W007 first.

## Risks, in plain words

- **This is a full dealer-style update.** All five update switches are on: kernel, bootloader, VIP, Bluetooth,
  software. On a 5614 radio the chip parts should be skipped (see the top). The emulator has no real VIP, so the
  VIP step, the Bluetooth step and the final restart were **never seen**.
- **Keep the power on.** A power loss during the update is the main risk, above all if the VIP is written. Flash
  only with the engine running or a battery charger on. Do not touch anything until the radio has restarted by
  itself.
- **No menu, no undo.** If the radio does not start its menu afterwards, neither your plain VW update nor another
  update can be run. Then only the UART console inside the radio helps, and a broken VIP may not be fixable even that way.
- **You restart the radio yourself, with the two knobs** (since W006; the radio no longer restarts itself). Wait a
  full minute after the card with `wcp-test` goes in (arming usually takes about 20 seconds; `wcp-status.txt` says so;
  the radio shows nothing; do not hold the knobs sooner). Then hold the two knobs until the radio restarts; the next
  start is the test start. Do the test parked. This knob restart with our files has never run on the car yet. If it
  hangs, switch it off and on. If nothing of the test happens after the knob restart (no pairing, `wcp-test.armed` still on the card), switch the radio fully off and on once. Bring the card back either way.
  **Why you restart it yourself (since W006):** in W004 and W005 the radio restarted itself, and after that restart its sound was broken (cable CarPlay cut out with crackle; then no sound at all, FM and touch sounds too). Our restart skipped the step the radio's own updater does first (it tells the VIP, the chip that runs the amplifier). The two-knob restart goes through that chip. So the radio no longer restarts itself. The knob restart with our files has never run on the car yet.
- **During the test drive** (the start after that restart) the CarPlay plug-in wrapper is active. It should pass
  cable CarPlay through unchanged, but that is untested on the car:
  - **with the dongle: do not use the cable during the test**;
  - **without the dongle** (a load-measuring drive, see "Load log"): cable CarPlay is part of what you measure, and
    it goes through the wrapper. If cable CarPlay does not start or behaves oddly, unplug the cable, note what you
    saw, and switch the radio off and on: the next start is stock again.
- **New, never run on the car: the programs run from memory.** The test unpacks them into its own memory disk
  (see "If the radio has too little room"). If the radio cannot make that disk, has too little free memory, or the
  archive is damaged, the test stops before starting anything, and `wcp-result.txt` says why. Unpacking and
  checking took 1.4 s in the emulator; expect 4–9 s on the radio.
- **Wireless may be refused on your car with nothing broken.** If the radio always has its wired-CarPlay network
  (`usb0`), our parts treat the car as "cable connected" and stay out of the way. The trip then gives logs only,
  and the logs show it.
- Once armed, the next start is the test start, whenever it comes (your knob restart, or the next switch-on days
  later). If the card is not in then, that one start still uses the plug-in wrapper (it then behaves like stock) and
  the radio notes "armed boot but no card"; the start after that is fully stock.
- At the end of the test (5 minutes) the translator ends the wireless session the normal way: it tells the radio
  the phone has gone. If the radio still shows an odd CarPlay state, the next restart clears it.
- If the Phones button (WCPPHONES) was installed, a WCPFULL flash resets `launch.sh`, so the button is off
  afterwards (inferred, not tested). Flash WCPPHONES again if you want it.

## Desk test first (dongle in the Mac, no car, nothing flashed)

**The dongle trip in one page (home check, car steps, iPhone prompts, what to bring back): [DONGLE-TRIP.md](DONGLE-TRIP.md).**

When the dongle arrives, plug it into the Mac (with Docker Desktop running) and run, in the project folder:

    scripts/desk-test.sh --dry-run     # shows which USB device it would use; changes nothing
    scripts/desk-test.sh               # the test: about 2 min to start, ends by itself after 5 min, or Ctrl-C

It passes **only** the dongle (an ID our Wi-Fi driver lists; never your USB stick, nothing else) into the emulated
radio, which runs WCPFULL's wireless files as a card test. The screen shows a check list (driver, `wlan0`/`hci0`, Wi-Fi
access point and its password, Bluetooth name, pairing, iAP2 steps, Wi-Fi join, AirPlay requests) and what to do on the
iPhone. Ctrl-C copies every log to `build/desk-test/<date>/`, stops the emulator and checks that the dongle is back with
macOS (if not: unplug it and plug it in again).
Options: `--airplay appletv` (Screen Mirroring check), `--no-ssh-key`, `--no-dongle` (kit test).

**What it can reach, and what not:**
- It is **built to show** (never tried with the real dongle): the dongle working through the radio's own kernel (driver, firmware, Wi-Fi access point, Bluetooth
  firmware and name), the iPhone pairing with "RCD330 AIR", the iAP2 link starting. Optional: the iPhone joining the
  Wi-Fi by hand and (with `--airplay appletv`) sending AirPlay requests to the stand-in.
- It **cannot** reach wireless CarPlay. The emulator has no Apple authentication chip: when the iPhone asks for the
  car's certificate (first iAP2 step), `wcpd` cannot answer ("certificate failed"), and the iPhone stops before the
  Wi-Fi handover. That is expected; the radio in the car has the chip. Faking Apple's certificate is not done.
- It runs the **listen test**, not the translator (the CarPlay plug-in cannot be put in place in the emulator), and it
  starts at the test boot (the arming step is skipped; a restart of the emulator keeps nothing).
- Bluetooth: the dongle's Bluetooth firmware (`rtl8821c_fw.bin` + config, from Ubuntu's `linux-firmware-realtek`
  package) is in WCPFULL and is loaded by `rtk-btfw` once `hci0` exists; it only loads into an unpatched RTL8821C
  (checks the chip's version and project id) and the chip forgets it at power-off. Expected to work, never run.
- USB, unknowns: whether macOS keeps the Bluetooth part of the dongle (QEMU then cannot take it), whether QEMU can
  claim it without `sudo` (a USB stick needed none), and that no real device has yet gone through the emulated radio's
  USB host (Wi-Fi uses bulk transfers and a firmware download at start; only a USB stick was tried). If the dongle
  does not reach the radio, the view says so; the test does not retry: Ctrl-C, replug, run again. A failure here says
  little about the car; the car test still decides.

If the dongle shows up as `0bda:1a2b` (a small "CD" with drivers), eject that CD in Finder first; the script tells you.

## Before flashing

1. Check System information (top of this sheet): **5614**, **6RD035187B**, **C210**.
2. Engine running or a charger on. Parked.
3. FAT32 USB stick with **only** `…WCPFULL.tar` on it (no other `std_plus_pss-6.5inch*.tar`). Check the copy:
   `shasum -a 256 /Volumes/<STICK>/*.tar` must match its line in `flash/SHA256SUMS`.

## Flash

1. Hold **Setup** 5–6 s → Software update/versions → Update software → pick the file → Continue → Next.
2. Wait. The radio restarts by itself, possibly more than once (VIP). Do not switch off.
3. Take the USB stick out.

## First start WITHOUT the card (check that all is normal)

- Radio plays, menus work, System information shows **5614-W005** (or the build you flashed). Check that your coding works (Bluetooth,
  camera if fitted).
- If it shows plain **5614**, nothing of ours was switched on: either a wireless file arrived damaged, or the
  radio's own after-script failed. Copy the package to the stick again (check its checksum) and flash again. If the
  menu then says "Variant conflict" (the radio kept 7.4.0.4), flash your unchanged stock file first (accepted
  then), then WCPFULL.
- Pair the iPhone again over Bluetooth if you use the radio's phone function (the update wiped the list).
- Plug the iPhone in by cable: **cable CarPlay must work as before**. Unplug it again.

If anything is wrong here: see "How to undo".

## The wireless test

**Sound (solved, 16 Dec 2026):** with W004 and W005, cable CarPlay sound in the test start cut out every ~10 s with
a crackle, or was gone completely (FM and touch sounds too). The cause was the radio restarting itself (our restart
skipped the VIP, the chip that runs the amplifier). Since W006 you restart it with the two knobs, and the sound is
normal (car-tested). Since W005 our script also looks at the card only when it goes in, and during a test writes to
it about once a minute.

1. Make a small SD card (FAT32). On it, an empty file named `wcp-test`.
   - Wi-Fi password: with an empty `wcp-test`, the test makes a new random one (12 letters and digits) each run.
     It writes it on the card, in `wcp-wifi-password.txt` and in `wcp-result.txt` (line "Wi-Fi RCD330-TEST
     password: …"). To choose your own, write it (8–63 characters) in the first line of `wcp-test`. You normally
     never type it: the iPhone gets it over Bluetooth. It only matters if you join `RCD330-TEST` by hand.
   - Optional: `wcp-airplay.txt` with one word in the first line: `carplay` (default), `carplay-hk`,
     `carplay-old` or `appletv`.
   - Optional: an empty file `wcp-listen` runs the listen test (logs what the iPhone asks) instead of wireless
     CarPlay.
   - Optional: `wcp-ssh-key.pub` and `wcp-ssh-off` (see "SSH"), `wcp-standby.txt` (see "Standby").
   - Optional: `wcp-country.txt` with a two-letter Wi-Fi country in the first line (default GB; see "Wi-Fi country
     and the dongle log").
2. Car parked, **no cable** in the USB port. Plug the **dongle** into the USB port **first**, then put the card in
   (the dongle must be in when the test starts after your restart; a dongle plugged in later is not used).
3. **The card can go in at any time** (since W004), before or after switching on, also after a long
   drive. The radio looks at the card when it goes in (since W005; W004 looked every 10 s). **Wait a full minute**
   (it usually takes about 20 seconds; do not hold the knobs sooner): the card's `wcp-test` becomes `wcp-test.armed`, and `wcp-status.txt` on the card says "found wcp-test
   …", then "armed: restart the radio now by holding the two knobs". The radio itself shows nothing and does **not**
   restart.
   **Then hold the two knobs until the radio restarts.** Leave the card (and the dongle) in. The next start is the test
   start. If nothing of the test happens after the knob restart (no pairing, `wcp-test.armed` still on the card), switch the radio fully off and on once. Bring the card back either way.
   **Why you restart it yourself (since W006):** in W004 and W005 the radio restarted itself, and after that restart its sound was broken (cable CarPlay cut out with crackle; then no sound at all, FM and touch sounds too). Our restart skipped the step the radio's own updater does first (it tells the VIP, the chip that runs the amplifier). The two-knob restart goes through that chip. So the radio no longer restarts itself. The knob restart with our files has never run on the car yet.
4. **The test takes 5 minutes after that restart; keep the radio on until then** (`wcp-test.armed` becomes
   `wcp-test.used`). The first logs are on the card about 30 s after the restart, then every minute, and the summary at
   the 5-minute end. Longer: a file `wcp-minutes.txt` on the card with a number 1–60 in its first line (minutes);
   anything else means 5.
5. On the iPhone: Bluetooth → pair with **RCD330 AIR**. Accept CarPlay if asked.
6. If the radio asks "Apple CarPlay: New device detected… Connect", press **Connect** quickly (within about 30
   seconds).
7. If nothing happens for 2 minutes, switch the iPhone's Wi-Fi off and on once.
8. Watch: does the CarPlay screen appear? Note what you see (photos help), and roughly when.
   - During CarPlay, press the **APP** key once. The App-Connect screen with **Disconnect** should show your
     iPhone's name in the middle ("Connecting through Apple CarPlay" shows it too). A photo helps. If the name is
     missing or garbled, note how it looks; the session itself does not depend on it.
   - **Don't press Disconnect on App-Connect during a wireless session** (it probably cuts the USB port's power, and the dongle with it). End a session on the
     iPhone, or let the test end.
9. Try it, then wait until the 5 minutes are over (`wcp-status.txt` then says "test ended"). If you must switch off
   earlier, the logs up to the last minute are on the card (the load summary is then missing).

If the plug-in could not be put in place, the test runs the listen test instead (the logs say why).

To run again: rename `wcp-test.used` back to `wcp-test` on the card. Do it **after the test has ended** (5 minutes;
`wcp-status.txt` then ends with "test ended"), on a computer. Then put the card back while the radio runs: **the radio
only notices a card when it goes in**, so it must have been out (take it out, wait 20 seconds, put it in; a card that
stays in is never looked at again). The test starts again at once if the radio is still in its test start (no
restart needed), otherwise it is armed again: hold the two knobs, as above. A card that went back in *during* a test is not looked at; take it out
and in again after the test ended. Switching the radio off and on also works.

Writes to the card are fewer now: the logs are kept in the radio's memory and copied to the card at the start, about
30 s in, then every 60 s and at the end (before: after every line). Switching off mid-test loses at most the last minute.

### Wi-Fi country and the dongle log (since W008)

**Country.** The Wi-Fi uses country **GB** (a pick: mofman's working car setup; the EU countries have the same rules
for 5 GHz channel 36). A file `wcp-country.txt` on the card with another two-letter code in its first line (`DE`, `AT`,
`BA` …; spaces and small letters are fine; anything else means GB) changes it. The country goes to the Wi-Fi driver
when it loads (the radio has no other way to tell it: no regulatory helper on the radio) and into the access point's
announcements (802.11d), which also carry Apple's marker, as mofman's Desay mod sends it. If the access point does not
come up with these, it tries again with exactly W007's settings, so W008 is never worse than W007.

**Lines in `wcp-result.txt`:**
- `== Wi-Fi country: GB (default)` or `(from wcp-country.txt)`; the driver load shows `result 0 (rtw_country_code=GB)`.
- `== Wi-Fi country in the driver (after loading the driver)` and `(access point up)`: the country the driver took
  (`"GB", 0x26 ac`) and its lines for channels 36 and 6 (`scan_type:0` = it may send there; `1` = listen only).
- `access point up: mode a channel 36, country GB + Apple element`; a failed try says `access point failed: …`; the
  fallback says `W007 settings: no country, no Apple element`.
- `== dongle (<when>) up=<seconds>: usb: <port>=<ID>/<Mb/s>/<power state> …; wlan0 yes (up) …; hci0 …; usb0 …; last
  role switch: …; USB disks: …`, then `k:` lines (the kernel's new USB lines). `<when>`: after loading the drivers,
  wireless session start / end, dongle LOST, dongle came, end of the test. `usb1` is the radio's own port (its root
  hub); `usb0` is up only in cable CarPlay (the port in device mode). The port's power switch itself cannot be read on
  this radio: a power cut shows as the dongle disappearing plus `USB disconnect` lines.
- `driver CD (test start)` / `(during the test)`: the dongle showed up as its small driver CD (`0bda:1a2b`) and was
  ejected (up to 3 tries per plug-in, 12 per test), with the USB disks the radio had mounted at that moment. A dongle
  that comes up only during the test is logged ("dongle came"), but Wi-Fi and Bluetooth are started only at the
  test's start: rerun the test (fresh `wcp-test`) to use it.
- `wcp-vmf.txt` names the radio's own requests for a USB device reset or a USB role switch, if any (both would cut
  the dongle off).

### Sound: `wcp-audio.txt`

CarPlay sound may be missing: the radio only takes plain (PCM) audio, and over Wi-Fi the iPhone may send compressed
audio. This package's translator has the sound decoders built in (FFmpeg's AAC decoder and Opus; about 1.6 MB).
**Since W009 `opus` is the default:** without `wcp-audio.txt` on the card the translator offers compressed sound
and decodes it (no file needed). A `wcp-audio.txt` on the card, one word in the first line, picks another setting:

1. **`opus`, try this first.** The iPhone sends compressed sound; the translator turns it into plain sound for the
   radio, and turns the car's microphone into compressed sound for the iPhone. Since W008 it offers Opus at 16 and
   24 kHz for voice (mofman's iPhone picked 24 kHz) and AAC at 44.1 and 48 kHz for music; the radio takes each of these
   rates as plain sound, so nothing is resampled. The same setup played music and
   carried calls with the car's microphone on the Desay 187B wireless mod (mofman's Desay mod docs, public). There,
   the plain-sound-only list made the iPhone refuse sound.
2. **`pcm-typed`**: plain sound only, but listed the way a wireless head unit lists it. Try this if `opus` gives no
   sound or the session ends right after it starts.
3. **`pcm`** (also what you get with no file, or with a word it does not know): the radio's own list.

What to check each time:
- music (Apple Music or Spotify);
- a navigation prompt;
- Siri;
- a phone call, in both directions: can the other side hear you?

Siri and calls are the least certain part. In the emulator the radio's sound part logged "Audio Type & Format not
Supported" around Siri sound, with every setting (also the plain one). Seen in the emulator only, cause unknown
(probably its missing microphone).

What to look for in the logs:
- `wcp-translate.txt`, near the start of a session: `audio preset opus (from file …/wcp-audio.txt): …` names the
  decoders. If it says `pcm`, the file was not read (name, or first word misspelled).
- In the `stat` lines (every 2 s): `aud_in` = sound packets per second from the iPhone (0 all the time while music
  plays = the iPhone sends no sound: try the next word); `aud_out` = microphone packets to the iPhone (only during
  calls and Siri); `aud_bad` = sound packets that could not be used (should stay 0).
- CPU: `wcpd=` and `carplayd=` in the `stat` lines, and `procs=` in `wcp-load.txt` (see "Load log"; the `cpu=` totals
  can read low, explained there). Decoding should cost a few %
  of the processor; a call (decoding plus the microphone encoder) about 10 % (estimate, never measured on the radio).

With `opus`, the `stat` lines also carry:
- `dec=decoded/failed` and `dec_us=average/max`: sound packets turned into plain sound, and the microseconds each
  one took.
- `enc=` and `enc_us=`: the same for the microphone.
- `plc=`: lost packets that were filled in.
- `under=`: times the music ran dry.
- `rtcp=`: the iPhone's music control packets.

Further optional lines, each in the form `name=value` (only if asked):
- `pcm_order=little`: if the sound plays as loud noise. It flips the byte order.
- `prebuffer_ms=400`: if music stutters. It holds more music back. Allowed values: 40–1000; default 200.
- `mic_bitrate=32000`: microphone quality. Allowed values: 8000–64000; default 24000.

## Load log: how busy the radio is (`wcp-load.txt`)

Every card test now also measures the radio itself, **with or without the dongle**: every 10 seconds one line with
how busy the processor is, how much memory is free, and the 5 busiest programs. The measuring program reads the
kernel's counters directly and sleeps in between; it costs far less than 1 % and writes only to the radio's memory
(copied to the card about every minute and at the end).

**A drive without the dongle** (to measure the stock radio):
1. SD card with an empty `wcp-test`, as for the wireless test. **No dongle.**
2. Put the card in (any time), wait a full minute (armed; the radio shows nothing), then hold the two knobs until
   the radio restarts (as above).
3. After that restart the test runs **5 minutes** (longer with `wcp-minutes.txt`, see above), even without the dongle.
   Use the radio as usual and note roughly when you did what, for example: 1 minute FM, 2 minutes cable CarPlay with
   Maps and music (the SD card stays in its slot), the rest idle. Cable CarPlay during this test: see "Risks".
4. Bring back `wcp-load.txt` and `wcp-result.txt`.

What is in `wcp-load.txt`:
- At the top, once: the processor (`cpuinfo`: model, BogoMIPS), memory (`meminfo`), the mounted file systems, free
  space of `/`, `/opt`, `/pss1`, `/pss2`, `/tmp`, `/tmp/wcp` (in kB: size, used, free), and every running program
  with its memory (RSS).
- Then one `load` line every 10 s, for example
  `load up=612.3 cpu=37.2% usr=20.1 sys=12.0 io=1.0 irq=0.1 sirq=4.0 procs=41.5% load=1.20,0.95,0.80 tasks=2/98 mem_kB total=… free=… buf=… cached=… wcpram=7588k/24576k tmp=360k/5120k top=carplayd[812]:20.1%:14204k,hmi[600]:8.0%:30100k,…`
  - `cpu=`: how busy the processor was in those 10 s (100 % = completely busy); `usr`/`sys`/`io`/`irq`/`sirq` are
    its parts (programs, kernel, waiting for the flash, interrupts). This number comes from the kernel's timer
    tick, and on this old kernel it can read too low: in the emulator it showed 4.6 % while one program alone used
    7.3 %.
  - `procs=`: the same 10 s counted from every program's own running time, added up. **Use this one** to judge how
    busy the radio is. If `cpu=` and `procs=` differ a lot on the car, that is the tick effect (worth reporting).
  - `load=`: the usual Linux load numbers (1, 5, 15 minutes).
  - `mem_kB`: total, free, and what the kernel uses as buffers and cache (the 3.0 kernel has no "available").
  - `wcpram=`: how full our own RAM disk is (`/tmp/wcp`, where the test unpacks its programs and keeps its logs):
    used/size in kB. About 7.5 MiB of the 24 MiB while the programs are unpacked (emulator).
    `-` means our RAM disk is not mounted (then nothing of ours runs).
  - `tmp=`: how full the radio's own `/tmp` is (on the radio a small 5 MiB RAM disk the radio's programs need):
    used/size in kB. It should stay where it was before the test: our files never go there. `-` means `/tmp` is not
    a RAM disk of its own (the numbers would be the main storage's).
  - `top=`: the 5 busiest programs: name[process number]:share of the processor:memory.
- At the end (only if the test ended normally): `summary` lines with the lowest, average and highest `cpu` and `procs`, the
  least free memory, the highest load, the most our RAM disk and the radio's `/tmp` were ever filled
  (`summary wcpram max=…k of …k`, `summary tmp max=…k of …k`), and the 10 programs that used the processor most over the whole test.
  If the radio was switched off before the test's end, the summary is missing; the `load` lines up to the
  last copy are still there.

The numbers only mean something on the real radio (emulator numbers say nothing about it).

## SSH: log in to the radio during the test (optional)

For the debugging rounds you can log in to the radio from your Mac over the test's Wi-Fi, instead of reading logs
afterwards. It only runs while the card test runs (5 minutes, or `wcp-minutes.txt`), only with a key, never with a password. The
idea of SSH over the dongle's Wi-Fi comes from mofman's Desay mod; ours is written separately.

1. **Make a key on the Mac, once** (Terminal): `ssh-keygen -t ed25519 -f ~/.ssh/rcd330`. Press Enter twice (or pick
   a passphrase). This makes `~/.ssh/rcd330` (secret: never copy it anywhere) and `~/.ssh/rcd330.pub` (public,
   safe to put on the card).
2. **Card file**: copy the public key onto the SD card as `wcp-ssh-key.pub`
   (`cp ~/.ssh/rcd330.pub /Volumes/<card>/wcp-ssh-key.pub`).
   - Up to 8 keys, one per line.
   - Accepted: lines that start with `ssh-ed25519`, `ecdsa-sha2-nistp256/384/521` or `ssh-rsa` (2048–8192 bit),
     exactly as `ssh-keygen` writes them.
   - Refused: lines with options in front (`from=…`, `command=…`) and anything else.
   - `wcp-result.txt` says which line was taken or refused and why.
3. **Choose your own Wi-Fi password** (first line of `wcp-test`, 8–63 characters): the random one is only on the
   card, which is in the radio.
4. **During the test**, join the Mac to the Wi-Fi `RCD330-TEST` with that password, then:
   `ssh -i ~/.ssh/rcd330 root@192.168.43.1`. The first time, `ssh` shows the radio's key fingerprint. It must match
   the line "SSH: host key … SHA256:…" in `wcp-result.txt` of a previous run (on the first run you cannot check it;
   accept it). The radio keeps its key in `/pss2/wcp/ssh/`, so it stays the same between runs.
5. **Copying files**: there is no `scp`/`sftp`. Use
   `ssh -i ~/.ssh/rcd330 root@192.168.43.1 'cat /tmp/wcp/wcpd.log' > wcpd.log`.

**Turning it off**: delete `wcp-ssh-key.pub` from the card, or put an empty file `wcp-ssh-off` on the card. That
also works mid-test: SSH stops within 30 s and open logins are closed.

**Security notes**:
- It listens only on the test Wi-Fi's address (192.168.43.1, port 22), only during the test, only for the keys on
  the card. Anyone who can change the card can add a key: treat the card like a car key.
- Logged in, you are **root**: you can break the radio's software. Do not delete or edit files outside `/tmp`,
  `/opt/wcp` and `/pss2/wcp` unless we agreed on it. Never run `reboot` while driving.
- No password login, no port forwarding (`ssh -L`/`-R` are refused), no agent or X11 forwarding, no `scp`/`sftp`.
- At the end of the test (5 minutes, or the standby grace time below) SSH stops with everything else.
- Logs: `wcp-ssh.txt` on the card (logins, refusals).
- Tested only off the radio so far:
  - in the emulator (the radio's own kernel and shell): key login as root with a terminal, login without the key
    refused, nothing on other addresses;
  - from a Mac's own `ssh` against the same Dropbear in the build container: a key from `ssh-keygen -t ed25519`
    accepted by the card check, password refused, `ssh -L` refused, an open login closed when SSH stops.
- The radio's kernel has only two terminals for logins (old-style ptys): at most two interactive `ssh` sessions at
  once. `ssh … 'command'` always works.

## Standby (when the car is switched off)

When the radio goes to standby (ignition off, or the power button), the translator ends any wireless CarPlay
session the normal way. The Wi-Fi access point, SSH and Bluetooth stay on for **120 seconds** (the grace time):
- if the radio wakes up within that time, nothing changes;
- after 120 s in standby they are switched off;
- if the radio wakes up later and the test time is not over, they come back.

Every change is written to `wcp-result.txt` (lines with `standby:`) and `wcp-power.txt`.

- Other grace time: a file `wcp-standby.txt` on the card, first line a number of seconds (0–3600). `0` switches off
  at once in standby.
- **Not known yet (car only):**
  - whether the radio's Linux keeps running in standby at all, or the radio's power chip cuts it off soon after
    (then the test simply ends, and the logs stop there);
  - whether the USB port keeps the dongle powered in standby.

  The logs will tell. Tested only in the emulator, by sending the radio's own power manager the standby message.

## What to bring back (all from the SD card)

- `wcp-install.txt` from the **USB stick** (after flashing; see "If the radio has too little room"). A reflash
  now also puts the radio's own record of every test step since the last install into it (section
  `-- /opt/wcp/state`): each start (with its uptime and whether `/pss2/wcp` was there), when the card was seen, armed, the bind, the test start and end, errors. So
  **if a card test went wrong, a reflash of the same WCPFULL is the way to get the radio's side of the story**;
- `wcp-status.txt` (new: a few lines per step, written first thing when the radio finds `wcp-test`), `wcp-result.txt`,
  `wcp-boot-trace.txt`, `wcp-load.txt`, `wcp-boot.txt`, `wcp-bind.txt`, `wcp-plugin.txt`,
  `wcp-pairing.txt`, `wcp-translate.txt`;
- `wcp-vmf.txt` (and `wcp-vmf.txt.1` if there), `wcp-wifi.txt`, `wcp-power.txt`;
- `wcp-ssh.txt` if you used SSH; `wcp-listen.txt` with `wcp-listen`;
- since W005: `wcp-dhcp.txt` (the iPhone getting its Wi-Fi address), `wcp-threads.txt` (how the radio's own programs
  are scheduled: for the sound cuts).

Plus your notes: what the screen showed, and whether the iPhone said anything.

**Optional, same car run (Alps Phase 0):** with `wcp-listen` on the card and SSH working, `tools/alps-phase0.sh` on the
laptop listens to the radio's own Bluetooth program while you switch Bluetooth off/on on the iPhone. Steps:
`docs/car/alps-phase0-steps.md`.

### Speed numbers in `wcp-translate.txt` (lines with `stat`)

While a wireless session runs, the translator writes one `stat` line every 2 seconds, and one `stat end` line when
the session ends. That last one is missing if the radio was switched off or the test time ran out mid-session; the
last `stat` line then has the totals in `tot=`. What to look at:

- `fps_in`: pictures per second coming from the iPhone. `fps_out`: pictures per second passed to the radio. The
  radio asks for 60. They are almost always equal (one picture goes out before the next is read), so equal does
  not mean "no problem": the next two numbers say where the time goes.
- `wait=`: share of the time spent waiting for the iPhone (Wi-Fi). `block=`: share of the time spent waiting for the
  radio's CarPlay program to take a picture.
  - Low fps with `block` high: the radio is too slow.
  - Low fps with `wait` high: the Wi-Fi (or the iPhone) is too slow.
- `now=phone:…s` / `now=radio:…s` appears only when pictures have stopped for over half a second. It says who is
  being waited for right now (the iPhone/Wi-Fi, or the radio). During such a freeze `wait` and `block` show 0.
- `rewrap_us=avg/max`: the translator's own work per picture, in microseconds (1000 = 1 ms). At 60 pictures per
  second there are about 16,000 µs per picture; the average should stay far below that.
- `write_us=avg/max`: how long one hand-over to the radio took. `gap_ms`: the longest pause between two pictures
  arriving (a stutter shows here).
- `drop`: pictures that could not be decrypted (should be 0).
- `cpu=`: how busy the radio's processor is in total (from the kernel's timer tick: can read too low, see "Load
  log"). `wcpd=` (the translator) and `carplayd=` (the radio's CarPlay program, both counted exactly): 100 % means
  one full processor core. `load=`: the usual Linux load number.
- `wifi=`: every 10 s, from the Wi-Fi driver: signal in % / the radio's send rate / the iPhone's send rate.
- A still CarPlay screen can show low fps on its own; judge while scrolling or with Maps moving.
- `aud_in`/`aud_out`: sound packets per second from the iPhone / microphone packets to it. `hid`: touches sent to
  the iPhone. `fb`: the iPhone's keep-alive messages.

## The Phones button (separate add-on)

WCPPHONES adds a Phones button to the App-Connect screen. It goes on **after** WCPFULL, as its own update, and only
after a WCPFULL card test went well. Steps: [WCPPHONES-STEPS.md](WCPPHONES-STEPS.md). Flashing WCPFULL again later
turns the button off (the full update resets `launch.sh`); flash WCPPHONES again to get it back. WCPPHONESREMOVE
takes off only the button.

## How to undo

- Take the card out (or delete `wcp-test*`): the radio is stock from the next start (our files stay, idle).
- **Back to stock: flash your plain VW 5614 update** (accepted since W007; there is no WCPREMOVE any more).Put it on the stick
  alone, **renamed** to `std_plus_pss-6.5inch_5614_VW_PQ_ROW_CarPlayCallSoundFixed.tar` (a dot in `6.5inch`: the
  updater only looks for `std_plus_pss-6.5inch*.tar`; your download is named `…6_5inch…`).
  It is a whole update like WCPFULL: keep the power on, paired phones are wiped. Afterwards VW's own start script is
  back (our two lines gone, the Phones button off too), System information shows **5614**, the version is 7.4.0.3
  again. Our folders stay on the radio, unused (nothing starts them): `/opt/wcp` (2.7 MiB, with the history) and
  `/opt/wcpui`, and in `/pss2` the remembered phones and SSH keys. A later WCPFULL replaces `/opt/wcp`.
  Emulator (16 Dec 2026): accepted from the menu after W007; after the flash `launch.sh` was VW's byte for byte,
  `CUSTM` 5614, `AP_VER` 7.4.0.3, `/opt/wcp` still there (unused). Not yet done on the car.
- Only the Phones button: WCPPHONESREMOVE (unchanged).
- Last resort: the UART console inside the radio.

## Checksums (SHA-256)

- WCPFULL **W008**: `d591b7b8bd29c35cb2c996096499caefa23440ff6f5dc91b1f9b0179469ba36b` (16 Dec 2026: Wi-Fi country (default GB,
  `wcp-country.txt`) for the driver and the access point, Apple's element in the access point's announcements, the dongle
  log, the driver CD ejected also during the test, Opus 24 kHz and AAC 44.1 kHz in the `opus` sound setting; see "Wi-Fi
  country and the dongle log". W007 is kept as `build/packages/old/WCPFULL-W007-63282c91-was-in-flash.tar`).
- WCPFULL **W007**: `63282c9150209696b50fba800a56f08f1e3a4c451ca2e15fac14484a9e9e1a76` (16 Dec 2026: the radio is left on
  version 7.4.0.5, so your plain VW update is accepted for the way back to stock, and WCPFULL again too; WCPREMOVE
  deleted; a card the radio cannot write to (e.g. write-locked) now leaves a history line saying why. W006 is kept as
  `build/packages/old/WCPFULL-W006-c9435dbd-was-in-flash.tar`).
- WCPFULL **W006**: `c9435dbdcfad8b454dea2d487a47a40246bb316811aa30232ccf022ea8ee59f0` (16 Dec 2026: no restart of its own;
  arming tells you to restart with the two knobs, because our restart broke the radio's sound in W004/W005; each start's
  history line says whether `/pss2/wcp` is there. W005 is kept as `build/packages/old/WCPFULL-W005-65a6710c-was-in-flash.tar`).
- WCPFULL **W004**: `840d5fcec53f4d3710aba8135c18be1136f3c940c64a07106e8aa17e2528ddc2` (16 Dec 2026, "watch" build: the card can go in at any time;
  the one-boot marker moved to `/opt/wcp/state`; the radio keeps a history of every test step there, shown in
  `wcp-install.txt` at the next flash; `wcp-status.txt` on the card; the test takes 5 minutes (`wcp-minutes.txt`), logs
  on the card about 30 s in and then every minute; build number in the version mark.
  The one before is kept as `build/packages/old/WCPFULL-before-watch.tar`).
- `1d26e758090408b2893253071efed1bceedd64ac6b62ef623b7f1abf2c2f99ab` (16 Dec 2026, diagnostic build after the first card test: `wcp-boot-trace.txt`, the card remounted only when read-only, fewer writes to it on the failure path; otherwise as `526716b1…`, kept as `build/packages/old/WCPFULL-before-diag.tar`). `526716b1…` (15 Dec 2026: the load log also shows how full our RAM disk and the radio's `/tmp` are,
  `wcpram=`/`tmp=`; otherwise the same as `68824558…`, kept as `build/packages/old/WCPFULL-before-wcpram.tar`). `68824558…` (15 Dec 2026, after the first flash on the car: our
  programs compressed on the radio's storage (2.7 MiB instead of 7.9) and unpacked into memory for a card test; the
  system report in `wcp-install.txt`. The one before, `39fbc58e…` (too big for the radio by 1 MiB, installed nothing
  of ours), is kept as `build/packages/old/WCPFULL-before-compressed.tar`) (from the owner's update file
  `…_CarPlayCallSoundFixed.tar`, sha256 `f4e029d18bcd63211ccd0ee2c507e50cfecbb3b63622abe32057f59c1ac074a7`)
- WCPPHONES / WCPPHONESREMOVE: see [WCPPHONES-STEPS.md](WCPPHONES-STEPS.md).

Built from another 5614 update file, the hashes differ; `flash/SHA256SUMS` always lists the ones you built.
