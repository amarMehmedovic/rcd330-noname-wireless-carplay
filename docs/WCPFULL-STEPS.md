# WCPFULL: install and test wireless CarPlay (the owner sheet)

**Nothing in this package has run on a real radio yet. Tested only in the emulator (14–15 Dec 2026).** The wireless
test needs the RTL8821CU Wi-Fi/Bluetooth dongle. A test **without** the dongle still measures the radio's load
(see "Load log").

Package: `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar`. It is the **only install package** of this project
(owner's decision, 15 Dec 2026). You build it on your machine from your own 5614 update file (`scripts/build-all.sh`
puts it in the git-ignored `flash/` folder, with its line in `SHA256SUMS`). Do not share it.

## Only for radios already on 5614: check this first

> **Flash WCPFULL only if your radio's System information shows all three:**
> - **Software: 5614** (or `5614-WCPF` from an earlier WCPFULL)
> - **Part number: 6RD035187B**
> - **Bluetooth: C210**
>
> To see them: System information, or hold **Setup** 5–6 s → Software update/versions.
> **If any of the three is different, do not flash it.**

Why this matters, in plain words:

- **The package cannot check this itself.** The radio's updater looks at very little:
  - the brand and platform only: any VW PQ radio whose updater looks for `std_plus_pss-6.5inch*.tar` takes it;
  - no part number, hardware version or region check;
  - the software version only has to be *different* from the radio's: older and newer are both accepted.
  - It also ignores whether the update's scripts succeed or fail, so a script of ours cannot stop the update
    either.
- **On any other software version it rewrites the radio's chips with the 5614 versions.** That means the car-side
  chip (VIP: its bootloader and its program), the bootloader, the kernel and the Bluetooth firmware. On a newer
  radio that is a **downgrade** to parts never tried on that hardware. It **could brick the radio**, possibly beyond
  what the UART console can fix (a broken VIP bootloader may not be fixable at all).
- **6RD035187B is also the part number of the Desay version** of this radio. The Desay uses `.bin` update files
  and should ignore this `.tar` (inferred, not tried). WCPFULL is for the **Noname** radio only; Desay owners want
  [mofman's Desay mod](https://github.com/mofman/vw-rcd330-desay-b-version-air).

On a radio that really is on 5614, the chip parts are **skipped**, because the updater compares version numbers and
only flashes a part whose number differs:
- kernel, bootloader and Bluetooth: equal versions, skipped (seen in the emulator);
- VIP: skipped if your radio's VIP already has the 5614 file's versions. That follows from the updater's code, but
  your radio's VIP versions have never been read. If they differ, the VIP is flashed to the 5614 file's version,
  exactly as a plain reinstall of your stock file would do.

## What it is

Your own 5614 update file, unchanged, with three small additions:

- the wireless files (`/opt/wcp`);
- two lines in the radio's start script (`/opt/launch.sh`);
- System information shows **5614-WCPF**.

Every one of the 3706 files in your update file is still in it, byte for byte and in the same order. Only two
files change:

- `opt/stdplus.ini`: the version 7.4.0.3 becomes 7.4.0.4, so the radio accepts it (see below).
- `script/after_app_update.sh`: a short wrapper. It runs the radio's own after-script first (kept unchanged as
  `after_app_update.stock.sh`). If that script fails, the wrapper stops there. If it succeeds, the wrapper:
  1. checks that the radio has room for our files (below);
  2. copies our files from the USB stick into `/opt/wcp` and checks every one against its checksum
     (`MANIFEST.sha256`);
  3. adds the two `launch.sh` lines (only if every file arrived whole);
  4. sets the version mark and changes the version back to 7.4.0.3.

Our files sit in the package in a folder of their own (`wcp/`) that the radio's updater never copies. So the updater
puts **all of the radio's own files in place first**; our files come only afterwards, from the wrapper.

### If the radio has too little room

The radio's programs and ours share one storage area (about 208 MiB, the radio's own files take most of it; how much
is free on your radio is not known). Our files need about 8 MiB. The wrapper only copies them if at least
**32 MiB** are free after the radio's own files are in place: our 8 MiB plus 24 MiB kept spare, because the radio's
updater needs roughly 15–18 MiB there for its own safety copy at every later update (WCPREMOVE, WCPPHONES, a
reflash), and the radio's real numbers are not known.

**If the radio has too little room, our part simply isn't installed.** Nothing of ours is left behind, the start
script stays the radio's own, and System information then shows **5614**: the radio keeps the stock 5614 software from your
update file, only our part is missing. The same happens if the wrapper cannot find the package on the stick or a file
of ours arrived damaged. What this changes: our files no longer take room while the updater copies the radio's own
files. (Tested in the emulator only.)

The wrapper writes a short note, `wcp-install.txt`, onto the USB stick next to the package: how much room the radio
had, how much was needed, and whether our part went on. Please keep that file and send it along.

The build refuses any update file that is not a whole 5614 6.5" VW PQ ROW update. It prints the file's checksum and
warns loudly if it is not the file this project was tested with.

### Without the SD card the radio is stock

With no card holding `wcp-test`, none of our programs load and the CarPlay plug-in wrapper is not used. Cable
CarPlay works exactly as before. One small script looks for the card for 5 minutes after each start, then exits.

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
`5614-WCPF` mark. Your coding is carried over exactly the way a stock install carries it. The values in the
emulator (BT=1, CODINGS=3, RVC=1, part number, Bluetooth C210) are the emulator's, not read from your radio.

The same happens with a stock install:
- `/pss1/stdplus.ini` is rebuilt from the new one (the updater deletes it);
- the key order in `[VIP]` changes;
- `/pss2/app_data` is emptied: **paired phones and the phonebook are wiped** (the radio recreates empty files).
  Pair your phone again afterwards.

## Why the version change

The radio's menu refuses an update with the same version as the installed one. In the emulator, your unchanged file
was refused with "Error: Variant conflict". Only the package's copy changes, to 7.4.0.4. The radio ends up on
7.4.0.3 as before.

7.4.0.4 is a one-character change (the file keeps its size). If the radio's own after-script fails, our steps are
skipped and the radio stays on 7.4.0.4. Its menu then refuses WCPFULL itself (same version), but takes your
unchanged stock file (7.4.0.3) and WCPREMOVE.

After WCPFULL (inferred from the version check; not tried from the menu):
- WCPFULL itself can be flashed again;
- WCPREMOVE and WCPPHONES are accepted;
- your unchanged stock file is refused, as it is today.

## Risks, in plain words

- **This is a full dealer-style update.** All five update switches are on: kernel, bootloader, VIP, Bluetooth,
  software. On a 5614 radio the chip parts should be skipped (see the top). The emulator has no real VIP, so the
  VIP step, the Bluetooth step and the final restart were **never seen**.
- **Keep the power on.** A power loss during the update is the main risk, above all if the VIP is written. Flash
  only with the engine running or a battery charger on. Do not touch anything until the radio has restarted by
  itself.
- **No menu, no undo.** If the radio does not start its menu afterwards, neither WCPREMOVE nor another update can
  be run. Then only the UART console inside the radio helps, and a broken VIP may not be fixable even that way.
- **The test restarts the radio once by itself** (about a minute after a start with the card). Do the test
  parked. The radio has never been restarted this way before (normally only the updater does it). If it hangs,
  switch it off and on.
- **During the test drive** (the start after that restart) the CarPlay plug-in wrapper is active. It should pass
  cable CarPlay through unchanged, but that is untested on the car:
  - **with the dongle: do not use the cable during the test**;
  - **without the dongle** (a load-measuring drive, see "Load log"): cable CarPlay is part of what you measure, and
    it goes through the wrapper. If cable CarPlay does not start or behaves oddly, unplug the cable, note what you
    saw, and switch the radio off and on: the next start is stock again.
- **Wireless may be refused on your car with nothing broken.** If the radio always has its wired-CarPlay network
  (`usb0`), our parts treat the car as "cable connected" and stay out of the way. The trip then gives logs only,
  and the logs show it.
- If the restart fails and you take the card out before the next start, that one start still uses the plug-in
  wrapper (it then behaves like stock). The start after that is fully stock.
- At the end of the test (20 minutes) the translator ends the wireless session the normal way: it tells the radio
  the phone has gone. If the radio still shows an odd CarPlay state, the next restart clears it.
- If the Phones button (WCPPHONES) was installed, a WCPFULL flash resets `launch.sh`, so the button is off
  afterwards (inferred, not tested). Flash WCPPHONES again if you want it.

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

- Radio plays, menus work, System information shows **5614-WCPF**. Check that your coding works (Bluetooth,
  camera if fitted).
- If it shows plain **5614**, nothing of ours was switched on: either a wireless file arrived damaged, or the
  radio's own after-script failed. Copy the package to the stick again (check its checksum) and flash again. If the
  menu then says "Variant conflict" (the radio kept 7.4.0.4), flash your unchanged stock file first (accepted
  then), then WCPFULL.
- Pair the iPhone again over Bluetooth if you use the radio's phone function (the update wiped the list).
- Plug the iPhone in by cable: **cable CarPlay must work as before**. Unplug it again.

If anything is wrong here: flash WCPREMOVE (see "How to undo").

## The wireless test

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
2. Car parked, **no cable** in the USB port. Plug the **dongle** into the USB port. Put the card in.
3. Switch the radio on and wait. After about 1 minute it **restarts by itself** (the card's `wcp-test` becomes
   `wcp-test.armed`). If it does not restart within 5 minutes, switch it off and on yourself.
4. After the restart the test runs for **20 minutes** (`wcp-test.armed` becomes `wcp-test.used`).
5. On the iPhone: Bluetooth → pair with **RCD330 AIR**. Accept CarPlay if asked.
6. If the radio asks "Apple CarPlay: New device detected… Connect", press **Connect** quickly (within about 30
   seconds).
7. If nothing happens for 2 minutes, switch the iPhone's Wi-Fi off and on once.
8. Watch: does the CarPlay screen appear? Note what you see (photos help), and roughly when.
   - During CarPlay, press the **APP** key once. The App-Connect screen with **Disconnect** should show your
     iPhone's name in the middle ("Connecting through Apple CarPlay" shows it too). A photo helps. If the name is
     missing or garbled, note how it looks; the session itself does not depend on it.
9. Try a few minutes, then wait until the 20 minutes are over (or switch off; logs are saved every 30 s).

If the plug-in could not be put in place, the test runs the listen test instead (the logs say why).

To run again: rename `wcp-test.used` back to `wcp-test` on the card.

### Sound: `wcp-audio.txt`

CarPlay sound may be missing: the radio only takes plain (PCM) audio, and over Wi-Fi the iPhone may send compressed
audio. This package's translator has the sound decoders built in (FFmpeg's AAC decoder and Opus; about 1.6 MB).
They only run when you ask for them: **without `wcp-audio.txt` on the card the translator behaves exactly as
before** (same offer to the iPhone, same session; checked on the build machine and in the emulator).

When to use it: if wireless CarPlay works but there is **no sound** (or the iPhone drops the session as soon as
sound starts) with no file, put `wcp-audio.txt` on the card, one word in the first line, and run the test again:

1. **`opus`, try this first.** The iPhone sends compressed sound; the translator turns it into plain sound for the
   radio, and turns the car's microphone into compressed sound for the iPhone. The same setup played music and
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
(copied to the card every 30 s and at the end).

**A drive without the dongle** (to measure the stock radio):
1. SD card with an empty `wcp-test`, as for the wireless test. **No dongle.**
2. Switch on: the radio restarts by itself after about a minute (as above).
3. After the restart the test runs **20 minutes**, even without the dongle (it used to stop at once). Use the radio
   as usual and note roughly when you did what, for example: 5 minutes FM, 5 minutes music from a USB stick, 5
   minutes cable CarPlay with Maps and music (stick and cable share the one USB port; the SD card stays in its
   slot), 5 minutes idle. Cable CarPlay during this test: see "Risks".
4. Bring back `wcp-load.txt` and `wcp-result.txt`.

What is in `wcp-load.txt`:
- At the top, once: the processor (`cpuinfo`: model, BogoMIPS), memory (`meminfo`), the mounted file systems, free
  space of `/`, `/opt`, `/pss1`, `/pss2`, `/tmp` (in kB: size, used, free), and every running program with its
  memory (RSS).
- Then one `load` line every 10 s, for example
  `load up=612.3 cpu=37.2% usr=20.1 sys=12.0 io=1.0 irq=0.1 sirq=4.0 procs=41.5% load=1.20,0.95,0.80 tasks=2/98 mem_kB total=… free=… buf=… cached=… top=carplayd[812]:20.1%:14204k,hmi[600]:8.0%:30100k,…`
  - `cpu=`: how busy the processor was in those 10 s (100 % = completely busy); `usr`/`sys`/`io`/`irq`/`sirq` are
    its parts (programs, kernel, waiting for the flash, interrupts). This number comes from the kernel's timer
    tick, and on this old kernel it can read too low: in the emulator it showed 4.6 % while one program alone used
    7.3 %.
  - `procs=`: the same 10 s counted from every program's own running time, added up. **Use this one** to judge how
    busy the radio is. If `cpu=` and `procs=` differ a lot on the car, that is the tick effect (worth reporting).
  - `load=`: the usual Linux load numbers (1, 5, 15 minutes).
  - `mem_kB`: total, free, and what the kernel uses as buffers and cache (the 3.0 kernel has no "available").
  - `top=`: the 5 busiest programs: name[process number]:share of the processor:memory.
- At the end (only if the test ended normally): `summary` lines with the lowest, average and highest `cpu` and `procs`, the
  least free memory, the highest load, and the 10 programs that used the processor most over the whole test.
  If the radio was switched off before the 20 minutes were over, the summary is missing; the `load` lines up to the
  last copy are still there.

The numbers only mean something on the real radio (emulator numbers say nothing about it).

## SSH: log in to the radio during the test (optional)

For the debugging rounds you can log in to the radio from your Mac over the test's Wi-Fi, instead of reading logs
afterwards. It only runs while the card test runs (the 20 minutes), only with a key, never with a password. The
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
- At the end of the test (20 minutes, or the standby grace time below) SSH stops with everything else.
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
- if the radio wakes up later and the 20 minutes are not over, they come back.

Every change is written to `wcp-result.txt` (lines with `standby:`) and `wcp-power.txt`.

- Other grace time: a file `wcp-standby.txt` on the card, first line a number of seconds (0–3600). `0` switches off
  at once in standby.
- **Not known yet (car only):**
  - whether the radio's Linux keeps running in standby at all, or the radio's power chip cuts it off soon after
    (then the test simply ends, and the logs stop there);
  - whether the USB port keeps the dongle powered in standby.

  The logs will tell. Tested only in the emulator, by sending the radio's own power manager the standby message.

## What to bring back (all from the SD card)

- `wcp-result.txt`, `wcp-load.txt`, `wcp-boot.txt`, `wcp-bind.txt`, `wcp-plugin.txt`, `wcp-pairing.txt`,
  `wcp-translate.txt`;
- `wcp-vmf.txt` (and `wcp-vmf.txt.1` if there), `wcp-wifi.txt`, `wcp-power.txt`;
- `wcp-ssh.txt` if you used SSH; `wcp-listen.txt` with `wcp-listen`.

Plus your notes: what the screen showed, and whether the iPhone said anything.

### Speed numbers in `wcp-translate.txt` (lines with `stat`)

While a wireless session runs, the translator writes one `stat` line every 2 seconds, and one `stat end` line when
the session ends. That last one is missing if the radio was switched off or the 20 minutes ran out mid-session; the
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
- Flash `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPREMOVE.tar`. It removes our lines from `launch.sh` (back to your
  update file's, byte for byte), puts the version mark back to **5614**, and deletes `/opt/wcp` and `/pss2/wcp`
  (with the SSH keys). It also takes off the Phones button. Everything else of the full update stays: the radio keeps
  the stock 5614 software. Tested in the emulator after WCPFULL (`launch.sh` back, `/opt/wcp` gone); the 5614-WCPF
  → 5614 mark only on the build machine.
- Last resort: the UART console inside the radio.

## Checksums (SHA-256)

- WCPFULL: `39fbc58e854f588637438e423818dc203900fde41ba6f7f60c67607c5775c39f` (15 Dec 2026, space check: our files
  only after the radio's own, and only if there is room; the files themselves are unchanged. The one before,
  `fab84c02…`, is kept as `build/packages/old/WCPFULL-before-space-guard.tar`) (from the owner's update file
  `…_CarPlayCallSoundFixed.tar`, sha256 `f4e029d18bcd63211ccd0ee2c507e50cfecbb3b63622abe32057f59c1ac074a7`)
- WCPREMOVE: `3d2aee6916caa92d8aac00101f81088da04af14270a7b8bc635d037c2eec5427`
- WCPPHONES / WCPPHONESREMOVE: see [WCPPHONES-STEPS.md](WCPPHONES-STEPS.md).

Built from another 5614 update file, the hashes differ; `flash/SHA256SUMS` always lists the ones you built.
