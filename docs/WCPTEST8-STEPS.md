# WCPTEST8: first wireless CarPlay test

**Nothing in this package has run on the real radio yet.** It needs the RTL8821CU Wi-Fi/Bluetooth dongle.
Package: `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar` (built from your own update file; do not share it).

## What it changes

- Copies our files to `/opt/wcp` (drivers, Wi-Fi access point, `wcpd` with the translator, `wcp-vmf`, the
  CarPlay plug-in wrapper, and Dropbear for SSH during the test).
- First checks every copied file against a list of checksums in the package (`MANIFEST.sha256`). Only if all
  of them arrived whole does it go on. If one is damaged or missing (for example `/opt` was full), it adds no
  lines, and System information keeps showing **5614**: copy the package to the stick again and flash again.
- Adds two lines at the end of the radio's start script (`/opt/launch.sh`). Both run in the background and do
  nothing unless our files and a test trigger are there. A copy of the original start script is kept.
- System information shows the version **5614-WCP8**.
- Nothing else: no kernel, no bootloader, no VIP, no Bluetooth firmware update, no settings wiped.
- If WCPTEST7 is installed, WCPTEST8 replaces it (no need to remove it first).

## Without the SD card the radio is stock

No card with `wcp-test` → none of our programs load, and the CarPlay plug-in wrapper is not used. Cable CarPlay
works exactly as before.

## Risks, in plain words

- **The update itself**: same kind of package as WCPTEST7 (only `/opt/wcp` is written). If the radio cannot
  start its menu afterwards, `WCPREMOVE` cannot be run either; then only the UART console inside the radio helps.
  This was rehearsed on the build machine and installed/removed by the radio's own updater in the emulator
  (14 Dec 2026), not yet on the real radio.
- **The test restarts the radio once by itself** (about a minute after start with the card). Do the test parked.
  The radio has never been restarted this way before (normally only the updater does it). If it hangs, switch
  it off and on.
- **During the test drive (the boot after that restart)** the CarPlay plug-in wrapper is active. It should pass
  cable CarPlay through unchanged, but that is untested: **do not use the cable during the test**. The next
  restart is stock again.
- **Wireless may be refused on your car without any fault**: the radio may always have its wired-CarPlay network
  (`usb0`) present, and our parts then treat the car as "cable connected" and stay out of the way. The trip then
  gives logs only; the logs will show it.
- If the restart fails and you remove the card before the next start, that one next start still uses the plug-in
  wrapper (it then behaves like stock). The start after that is fully stock.
- At the end of the test (20 minutes) the translator ends the wireless session the normal way (it tells the radio
  the phone has gone). If the radio still shows an odd CarPlay state, the next restart clears it.

## Before flashing

1. Engine running, or a well-charged battery. Parked.
2. USB stick: **only** the WCPTEST8 `.tar` file on it (no other `std_plus_pss-6.5inch*.tar`).

## Flash

1. Setup (hold) → service menu, or System information → Update software. Pick the stick.
2. Wait. Do not switch off. The radio restarts by itself.
3. Remove the USB stick.

## First start WITHOUT the card (check that all is normal)

- Radio plays, menus work, System information shows **5614-WCP8**. If it shows plain **5614**, the file check
  failed and nothing was switched on: copy the package to the stick again (check its checksum below) and flash
  again.
- Plug in the iPhone by cable: **cable CarPlay must work as before**. Unplug it again.

If anything is wrong here: flash `WCPREMOVE` (below).

## The wireless test

1. Make a small SD card (FAT32). On it, an empty file named `wcp-test`.
   - Wi-Fi password: with an empty `wcp-test`, the test makes a new random one (12 letters and digits) each run
     and writes it on the card, in `wcp-wifi-password.txt` and in `wcp-result.txt` (line "Wi-Fi RCD330-TEST
     password: …"). To choose your own, write it (8–63 characters) in the first line of `wcp-test`. You normally
     never type it: the iPhone gets it over Bluetooth. It only matters if you join `RCD330-TEST` by hand.
   - Optional: `wcp-airplay.txt` with one word in the first line: `carplay` (default), `carplay-hk`,
     `carplay-old` or `appletv`.
   - Optional: an empty file `wcp-listen` runs the old WCPTEST7 listen test instead of wireless CarPlay.
   - Optional: `wcp-ssh-key.pub` (SSH, below), `wcp-ssh-off`, `wcp-standby.txt` (standby, below).
2. Car parked, **no cable** in the USB port. Plug the **dongle** into the USB port. Insert the card.
3. Switch the radio on and wait. After about 1 minute it **restarts by itself** (the card's `wcp-test` becomes
   `wcp-test.armed`). If it does not restart within 5 minutes, switch it off and on yourself.
4. After the restart the test runs for **20 minutes** (`wcp-test.armed` becomes `wcp-test.used`).
5. On the iPhone: Bluetooth → pair with **RCD330 AIR**. Accept CarPlay if asked.
6. On the radio, if it asks "Apple CarPlay: New device detected… Connect", press **Connect** quickly (within
   about 30 seconds).
7. If nothing happens for 2 minutes, switch the iPhone's Wi-Fi off and on once.
8. Watch: does the CarPlay screen appear? Note what you see (screenshots/photos help), and roughly when.
   - During CarPlay, press the **APP** key once: the App-Connect screen with **Disconnect** should show your
     iPhone's name in the middle (and "Connecting through Apple CarPlay" shows it too). A photo helps. If the name is
     missing or garbled, note how it looks; the session itself does not depend on it.
9. Try a few minutes, then wait until the 20 minutes are over (or switch off; logs are saved every 30 s).

If the plug-in could not be put in place, the test runs the WCPTEST7 listen test instead (logs say why).
CarPlay sound may be missing: the radio only takes plain (PCM) audio, and over Wi-Fi the iPhone may send
compressed audio. There is no switch for this in this test yet.

To run again: rename `wcp-test.used` back to `wcp-test` on the card.

### Sound: `wcp-audio.txt` (needs a package with the decoders; NOT in WCPTEST8)

WCPTEST8 (rebuilt 14 Dec 2026 with the review fixes) reads `wcp-audio.txt`, but has no decoders: `pcm` and
`pcm-typed` can be picked (tried in the emulator only), `opus` falls back to `pcm` (the log says so). Without the file it offers the radio's own
plain-sound list (`pcm`), as before. The next test
package will carry the translator with the sound decoders (`wcpd-audio`, about 1.7 MB bigger). With it, a file
`wcp-audio.txt` on the card picks what sound the iPhone is offered. One word in the first line:

1. **`opus`, try this first.** The iPhone sends compressed sound; the translator turns it into plain
   sound for the radio, and turns the car's microphone into compressed sound for the iPhone. The same setup
   played music and carried calls with the car's microphone on the Desay 187B wireless mod (mofman's Desay mod
   docs, public). There, the plain-sound-only list made the iPhone refuse sound.
2. **`pcm-typed`**: plain sound only, but listed the way a wireless head unit lists it. Try this if `opus`
   gives no sound or the session ends right after it starts.
3. **`pcm`** (also what you get with no file, or with a word it does not know): the radio's own list, exactly
   as WCPTEST8.

What to check each time:
- music (Apple Music or Spotify);
- a navigation prompt;
- Siri;
- a phone call, in both directions: can the other side hear you?

Siri and calls are the least certain part. In the emulator the radio's sound part logged "Audio Type & Format not
Supported" around Siri sound, with every setting (also the plain one). Seen in the emulator only, cause unknown
(probably its missing microphone).

In `wcp-translate.txt`, the `stat` lines then carry extra fields:
- `dec=decoded/failed` and `dec_us=average/max`: sound packets turned into plain sound, and the microseconds
  each one took.
- `enc=` and `enc_us=`: the same for the microphone.
- `plc=`: lost packets that were filled in.
- `under=`: times the music ran dry.
- `rtcp=`: the iPhone's music control packets.

Further optional lines, each in the form `name=value` (only if asked):
- `pcm_order=little`: if the sound plays as loud noise. It flips the byte order.
- `prebuffer_ms=400`: if music stutters. It holds more music back. Allowed values: 40–1000; default 200.
- `mic_bitrate=32000`: microphone quality. Allowed values: 8000–64000; default 24000.

## SSH: log in to the radio during the test (optional)

For the debugging rounds you can log in to the radio from your Mac over the test's Wi-Fi, instead of
reading logs afterwards. It only runs while the card test runs (the 20 minutes), only with a key, never with a
password. The idea of SSH over the dongle's Wi-Fi comes from mofman's Desay mod; ours is written separately.

1. **Make a key on the Mac, once** (Terminal): `ssh-keygen -t ed25519 -f ~/.ssh/rcd330`. Press Enter twice (or
   pick a passphrase). This makes `~/.ssh/rcd330` (secret: never copy it anywhere) and `~/.ssh/rcd330.pub`
   (public, safe to put on the card).
2. **Card file**: copy the public key onto the SD card as `wcp-ssh-key.pub`
   (`cp ~/.ssh/rcd330.pub /Volumes/<card>/wcp-ssh-key.pub`). Up to 8 keys, one per line. Accepted: lines that
   start with `ssh-ed25519`, `ecdsa-sha2-nistp256/384/521` or `ssh-rsa` (2048–8192 bit), exactly as
   `ssh-keygen` writes them. Lines with options in front (`from=…`, `command=…`) and anything else are refused;
   `wcp-result.txt` says which line was taken or refused and why.
3. **Choose your own Wi-Fi password** (first line of `wcp-test`, 8–63 characters): the random one is only on
   the card, which is in the radio.
4. **During the test**, join the Mac to the Wi-Fi `RCD330-TEST` with that password, then:
   `ssh -i ~/.ssh/rcd330 root@192.168.43.1`. The first time, `ssh` shows the radio's key fingerprint: it must
   match the line "SSH: host key … SHA256:…" in `wcp-result.txt` of a previous run (on the first run you cannot
   check it; accept it). The radio keeps its key in `/pss2/wcp/ssh/`, so it stays the same between runs.
5. **Copying files**: there is no `scp`/`sftp`. Use `ssh -i ~/.ssh/rcd330 root@192.168.43.1 'cat /tmp/wcp/wcpd.log' > wcpd.log`.

**Turning it off**: delete `wcp-ssh-key.pub` from the card, or put an empty file `wcp-ssh-off` on the card
(also works mid-test: SSH stops within 30 s and open logins are closed).

**Security notes**:
- It listens only on the test Wi-Fi's address (192.168.43.1, port 22), only during the test, only for the keys on
  the card. Anyone who can change the card can add a key: treat the card like a car key.
- Logged in, you are **root**: you can break the radio's software. Do not delete or edit files outside
  `/tmp`, `/opt/wcp` and `/pss2/wcp` unless we agreed on it. Never run `reboot` while driving.
- No password login, no port forwarding (`ssh -L`/`-R` are refused), no agent or X11 forwarding, no `scp`/`sftp`.
- At the end of the test (20 minutes, or the standby grace time below) SSH stops with everything else.
- Logs: `wcp-ssh.txt` on the card (logins, refusals).
- Tested only off the radio so far: in the emulator (radio's own kernel and shell: key login as root, a terminal,
  login without the key refused, nothing on other addresses) and from a Mac's own `ssh` against the same Dropbear in
  the build container (key from `ssh-keygen -t ed25519` accepted by the card check, password refused, `ssh -L`
  refused, an open login closed when SSH stops). Never on the real radio.
- The radio's kernel has only two terminals for logins (old-style ptys): at most two interactive `ssh` sessions at
  once; `ssh … 'command'` always works.

## When the car is switched off (standby)

When the radio goes to standby (ignition off, or the power button), the translator ends any wireless CarPlay
session the normal way. The Wi-Fi access point, SSH and Bluetooth stay on for **120 seconds** (the grace time):
if the radio wakes up within that time, nothing changes. After 120 s in standby they are switched off; if the
radio wakes up later and the 20 minutes are not over, they come back. Every change is written to
`wcp-result.txt` (lines with `standby:`) and `wcp-power.txt`.

- Other grace time: a file `wcp-standby.txt` on the card, first line a number of seconds (0–3600). `0` switches
  off at once in standby.
- **Not known yet (car only)**: whether the radio's Linux keeps running in standby at all, or the radio's power
  chip cuts it off soon after (then the test simply ends, and the logs stop there); whether the USB port keeps
  the dongle powered in standby. The logs will tell. Tested only in the emulator, by sending the radio's own
  power manager the standby message.

## What to bring back (all from the SD card)

`wcp-result.txt`, `wcp-boot.txt`, `wcp-bind.txt`, `wcp-plugin.txt`, `wcp-pairing.txt`, `wcp-translate.txt`,
`wcp-vmf.txt` (and `wcp-vmf.txt.1` if there), `wcp-wifi.txt`, `wcp-power.txt`, and `wcp-ssh.txt` if you used
SSH. With `wcp-listen`: also `wcp-listen.txt`.
Plus your notes: what the screen showed, and whether the iPhone said anything.

### Speed numbers in `wcp-translate.txt` (lines with `stat`)

While a wireless session runs, the translator writes one `stat` line every 2 seconds, and one `stat end`
line when the session ends (that one is missing if the radio was switched off or the 20 minutes ran out
mid-session; the last `stat` line then has the totals in `tot=`). What to look at:

- `fps_in`: pictures per second coming from the iPhone. `fps_out`: pictures per second passed to the radio.
  The radio asks for 60. They are almost always equal (one picture goes out before the next is read), so equal
  does not mean "no problem": the next two numbers say where the time goes.
- `wait=`: share of the time spent waiting for the iPhone (Wi-Fi). `block=`: share of the time spent waiting
  for the radio's CarPlay program to take a picture. Low fps with `block` high = the radio is too slow. Low fps
  with `wait` high = the Wi-Fi (or the iPhone) is too slow.
- `now=phone:…s` / `now=radio:…s` appears only when pictures have stopped for over half a second: it says who
  is being waited for right now (the iPhone/Wi-Fi, or the radio). During such a freeze `wait` and `block` show 0.
- `rewrap_us=avg/max`: the translator's own work per picture, in microseconds (1000 = 1 ms). At 60 pictures
  per second there are about 16,000 µs per picture; the average should stay far below that.
- `write_us=avg/max`: how long one hand-over to the radio took. `gap_ms`: the longest pause between two pictures
  arriving (a stutter shows here).
- `drop`: pictures that could not be decrypted (should be 0).
- `cpu=`: how busy the radio's processor is in total. `wcpd=` (the translator) and `carplayd=` (the radio's
  CarPlay program): 100 % means one full processor core. `load=`: the usual Linux load number.
- `wifi=`: every 10 s, from the Wi-Fi driver: signal in % / the radio's send rate / the iPhone's send rate.
- A still CarPlay screen can show low fps on its own; judge while scrolling or with Maps moving.
- `aud_in`/`aud_out`: sound packets per second from the iPhone / microphone packets to it. `hid`: touches sent to
  the iPhone. `fb`: the iPhone's keep-alive messages.

## How to undo

- Take the card out (or delete `wcp-test*`): the radio is stock from the next start.
- Flash `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPREMOVE.tar` (the new one, built with WCPTEST8; it also undoes
  WCPTEST7): removes our lines, puts the version back to 5614, deletes `/opt/wcp` and `/pss2/wcp`.
- Last resort: the UART console inside the radio.

## Checksums (SHA-256)

- WCPTEST8: `ad815c74bc0c0396ca203a16ab3d52cf9192f9369ee071dd3f8fbd9c2266f14a` (14 Dec 2026: the iPhone's name in the
  App-Connect tile; the one before, `1d97a07e…` (SSH during the test, standby grace time), is in
  `build/packages/old/WCPTEST8-before-tile-name.tar`; `15d83246…` (review fixes) in `build/packages/old/WCPTEST8-before-ssh.tar`)
- WCPREMOVE: `3d2aee6916caa92d8aac00101f81088da04af14270a7b8bc635d037c2eec5427` (unchanged by the SSH build: it already
  deletes all of `/pss2/wcp`, so also the SSH keys in `/pss2/wcp/ssh`; also removes the Phones
  button, `docs/WCPPHONES-STEPS.md`; only change from `aac608a8…`: `sync` before each file swap)
