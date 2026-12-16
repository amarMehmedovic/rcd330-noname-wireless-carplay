# Alps route, Phase 0: listen at the car (owner steps)

**What it answers:** does the iPhone open the iPod/CarPlay link (iAP2) to the radio's **own** Bluetooth by itself when it
reconnects? If yes, the radio's own Bluetooth could later replace the dongle's Bluetooth (plan: `docs/research/alps-route-plan.md`).
If no, nothing changes: the dongle route stays.

**What it changes:** nothing on the radio. A small script listens on the radio's internal message bus for a few minutes
and writes a log to the SD card. No package, no flashing. It needs the SSH access of a WCPFULL card test.

## When

Only on a radio with WCPFULL installed, which itself is only for radios showing Software 5614, part number 6RD035187B,
Bluetooth C210 (`docs/car/WCPFULL-STEPS.md`, check first).

During a WCPFULL card test at the car (`docs/car/WCPFULL-STEPS.md`), with:
- the dongle in the USB port (SSH only exists while the dongle's Wi-Fi runs);
- on the SD card: `wcp-test`, **`wcp-listen`** (an empty file) and `wcp-ssh-key.pub` (your laptop's key);
- the iPhone **already paired with the car's normal Bluetooth** (the radio's own phone menu, as for calls).

Do **not** tap "RCD330 AIR" on the iPhone during this test (that is the dongle, a different path). If the iPhone
connects to it by itself, note it.

## Steps (about 15 minutes)

1. Before: write a Wi-Fi password of your own (8 to 63 letters and digits) as the first line of `wcp-test`, so you know
   it at the car (otherwise the radio makes a random one and writes it only to the card).
   Start the card test (ignition on, card in, wait a full minute, then restart the radio by holding the two knobs;
   since W006 it no longer restarts itself). About a minute after that restart, join the
   laptop to the Wi-Fi **RCD330-TEST** with that password.
2. On the laptop, in the project folder:

       tools/alps-phase0.sh

   It prints "spy running …" and then a live list of messages. Leave it running.
3. Three times, about 30 s apart:
   - type `BT off 1` + Enter on the laptop, then switch Bluetooth **off** on the iPhone (Control Center is not enough:
     use Settings > Bluetooth);
   - wait 10 s, type `BT on 1` + Enter, switch Bluetooth **on** again; wait until the radio shows the phone connected
     (calls/music icon), then 20 s more.
   - Use `2` and `3` for the next rounds.
4. Once more with the car's menu: type `menu disconnect` + Enter, disconnect the phone in the radio's Bluetooth menu;
   then `menu connect` + Enter and connect it again from the same menu.
5. Optional: type `cable` + Enter and plug the iPhone in with the cable (stock CarPlay starts), wait 30 s, unplug.
6. Press **Ctrl-C** on the laptop. It stops the listener and copies the log to `build/alps-phase0/<date>/`.
   Then let the card test finish (20 min) or switch off as usual.

Marks: letters, digits, spaces and `. , : + = _ -` only.

## What to bring back

- The folder `build/alps-phase0/<date>/` (`radio-log.txt`, `live.txt`, `summary.txt`).
- The SD card's `wcp-alps0.txt` (the same log, written by the radio itself; it is there even if the laptop lost the
  Wi-Fi) and the usual `wcp-*.txt` files.
- One line: did the iPhone show anything new (CarPlay offer, "RCD330" entries) during the rounds?

If the laptop loses the Wi-Fi in the middle: join again, then `tools/alps-phase0.sh status`, and at the end
`tools/alps-phase0.sh stop` and `tools/alps-phase0.sh fetch`. The listener stops by itself after 15 minutes
(`--minutes` to change, at most 180) or when the card test ends.

## Optional step: the radio's Bluetooth service list (SDP)

The plan's step 1 asks whether the radio announces the iPod/CarPlay (iAP2) service. macOS has no built-in tool that
lists another device's full service records:
- `system_profiler SPBluetoothDataType` shows a short service summary (for example `< HFP A2DP … SerialPort >`) only for
  devices **paired with the Mac**. Pairing the Mac with the car uses one of the radio's phone places (remove it
  afterwards); whether the radio accepts a Mac at all is untried. `SerialPort` there would be a hint, not proof.
- The full list needs Apple's **Bluetooth Explorer** ("Additional Tools for Xcode", Apple developer download).

So this step is **optional**; Phase 0 step 3 (the listener) answers the main question without it.

## Limits (from the plan)

- SSH starts tens of seconds after power-on, so a link the iPhone opens right at ignition is not seen; Phase 0 sees
  reconnects only.
- The bus helper reads at most 1 KB per message: the biggest data pieces may be cut. Link up/down, order and small
  pieces show.
- Rehearsed only in the emulator (no real phone link there: the emulated Bluetooth module has no iAP2 service). The SSH
  path itself runs for the first time at the car.
