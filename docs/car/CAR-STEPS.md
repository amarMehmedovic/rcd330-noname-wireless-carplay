# Car steps (one page)

The short version for the car. Everything else (why, logs, SSH, standby, undo) is in
[WCPFULL-STEPS.md](WCPFULL-STEPS.md). The first wireless try with the dongle has its own sheet:
[DONGLE-TRIP.md](DONGLE-TRIP.md).

**Noname radio, Part number 6RD035187B, Software 5614 (or `5614-W…`; another version ends up on 5614,
like flashing VW's own 5614 update).** Paired phones are wiped by the update.

## At home

- **USB stick** (FAT32): only `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar` from `flash/`, no other `.tar`.
  Check it: `shasum -a 256 /Volumes/<STICK>/*.tar` must match `flash/SHA256SUMS`.
- **SD card** (FAT32): one empty file **`wcp-test`**. Show file extensions and check it is not `wcp-test.txt`.
  **Lock switch up** (unlocked): a locked card is seen, but nothing can happen.
  With the dongle: also `wcp-minutes.txt` with `10` in its first line.

## Flash (about 5 minutes)

1. Engine running. **No SD card** in the radio.
2. Stick in. Hold **Setup** 5–6 s → Update software → pick the file → confirm → wait. It restarts by itself, maybe
   more than once. Do not switch off.
3. Stick out. System information must show **`5614-W` + the build number** (e.g. `5614-W008`).
   Plain `5614` means our part was not installed: bring the stick back (`wcp-install.txt`).

## Test (5 minutes, 10 with the dongle)

1. Dongle trip only: **dongle in the USB port first** (no cable).
2. **SD card in.** Wait **one full minute**. The radio shows nothing; it prepares the test.
3. **Hold the two knobs** until the radio restarts. Never skip this: the radio no longer restarts itself (its own
   restart broke the sound).
4. After the restart:
   - without the dongle: cable CarPlay with music. Listen: sound normal? FM normal?
   - with the dongle: follow [DONGLE-TRIP.md](DONGLE-TRIP.md) (pair "RCD330 AIR" on the iPhone).
     **Don't press Disconnect on App-Connect during a wireless session** (it probably cuts the USB port's power, and the dongle with it). End it on the iPhone.
5. Keep the radio on until the time is up. Switching off early only loses the last minute of logs.
6. Radio off, **card out**.

## Bring back

- **The whole SD card** (or a zip of it).
- **`wcp-install.txt`** from the USB stick, after any flash. A reflash also prints the radio's history of every start
  since the last flash: the way to find out why a test did nothing.
- Your notes: what the screen showed, sound OK or not, roughly when.

## If something is off

| What you see | What to do |
|---|---|
| Nothing happens after the card (still `wcp-test` on it) | Lock switch, `.txt` name. Then reflash: `wcp-install.txt` shows why (since W007 a "card handler stopped: …" line) |
| `wcp-test.armed` on the card, no test after the knobs | Switch the radio fully off and on once |
| Sound wrong after a test start | Card out, switch off and on: a normal start is stock. Tell me |
| To run the test again | On a computer, rename `wcp-test.used` to `wcp-test`; card out, wait 20 s, card in |
| Turn our part off | Leave the card out: without `wcp-test` nothing of ours runs |
| Back to stock | Flash your plain VW 5614 update, renamed `std_plus_pss-6.5inch_5614_VW_PQ_ROW_CarPlayCallSoundFixed.tar` (works since W007) |
