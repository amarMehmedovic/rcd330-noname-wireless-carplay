# Dongle trip: the first car test with the Wi-Fi dongle (owner checklist)

One page for the first wireless try with the ALFA AWUS036EACS (RTL8821CU) dongle. Flashing and the basics: [CAR-STEPS.md](CAR-STEPS.md); full details:
[WCPFULL-STEPS.md](WCPFULL-STEPS.md). Nothing here has run with a real dongle yet: this is the first time.

**Which build:** flash **W006** first (System information then shows `5614-W006`). W006 is W005 without the
radio's own restart: you restart it with the two knobs (step 4 below), because our restart broke the sound. W004
cannot do wireless CarPlay on your radio. Its log shows a network called `usb0` that is always there, even with no cable, and W004 took that
as "cable connected" and refused to start wireless. W005 counts `usb0` as a cable only when its link is up, which is
what your car showed during cable CarPlay.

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

If desk-test says the state does not match the package, the build helper has to remake `desk-state.tar` for W006 first.

## In the car (plan 10–15 minutes, engine running or parked with the ignition on)

Card (FAT32), with:
- an empty file **`wcp-test`**;
- a file **`wcp-minutes.txt`** whose first line is `10` (10 minutes instead of 5; pairing only opens about 1½
  minutes into the test).

Steps:
1. **No cable.** The car has one USB port: dongle in means wireless, cable out.
2. **Dongle in first**, then the card.
   - The dongle is only looked for once, about a minute after your restart (step 4). A dongle plugged in later is
     not used in that test.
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

## What to bring back

- **The whole SD card's `wcp-*` files.** The most important ones:
  - `wcp-status.txt`, `wcp-result.txt`: each step; the dongle's USB ID and speed; driver and firmware; the access
    point's channel; the Apple chip's certificate size;
  - `wcp-pairing.txt`: Bluetooth, iAP2, Wi-Fi handover;
  - `wcp-translate.txt`: what the iPhone asked over Wi-Fi; the AirPlay profile used;
  - `wcp-wifi.txt`, `wcp-dhcp.txt`, `wcp-plugin.txt`, `wcp-vmf.txt`, `wcp-load.txt`, `wcp-threads.txt`.
- Photos or notes: what the radio and the iPhone showed, and when.
- These files name your radio and phone: send them to Claude, do not post them.

**The sound cuts (separate question):** in one drive, listen to cable CarPlay with the card in but **no** `wcp-test`
on it.
- With W005, our script never touches a card that is just sitting there.
- If the cuts still come every ~10 s, they are not ours.
- A test boot adds our own load log and the minute-by-minute card copies, so it is not a clean comparison.
