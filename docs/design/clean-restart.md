# Clean restart: asking the VIP to restart the whole radio

**Status (16 Dec 2026): found and checked in the emulator. Never sent on the real radio. Not used by any package.**

## Why

A plain Linux `reboot` restarts only the i.MX6. The VIP (the radio's second processor, which runs power, audio
amplifier, tuner and CAN) is not told. On the car this broke the sound afterwards: cuts and crackle (W004),
then total silence, even on FM (W005). Restarting with the knobs was always clean (W006). So an automatic
restart must go through the VIP. (The owner's gesture is "hold the two knobs"; the emulator test below used the
power knob alone, held about 10 s. That both gestures end in the same VIP routine is likely but not proven.)

## The message

**VMF group 143, message 39, payload `[26, 2]`** (two bytes, `0x1A 0x02`).

- The radio's `vgw` passes VMF 143:39 to the VIP's HMI channel. The VIP reads the first byte as a command;
  command 26 is "remote power key", and the second byte says which kind.
- `2` makes the VIP do **exactly what it does when the power knob is held for about 10 seconds**: it increases
  its "manual reset" counter by one, saves its settings, stops its parts, waits until its settings memory is
  written, and then resets its own processor (read in the code; the emulator does not model that last step). When the VIP starts again it brings up the rest of the radio from scratch,
  including the audio parts.
- The radio's own HMI has code that sends this message (with 0, 1 and 2), so it is a message the VIP expects
  from Linux, not a debug back door.

Do **not** send these instead:

| Message | What it does | Why not |
|---|---|---|
| 143:39 `[26, 0]` or `[26, 1]` | power key short press: radio off/on | turns the radio off, no restart |
| 143:25 `[1]` (the updater's "update status") | puts the VIP into its own update loader, then resets | starts the VIP's update mode; Linux would then boot against a VIP that waits for an update |
| a plain `reboot` | Linux only | broke the sound on the car |

The VIP also has a "format settings memory" key combination. Nothing above touches it.

## Evidence

- **Reading the radio's programs (5614):** the HMI builds 143:39 `[26, x]`; `vgw`'s routing table sends
  143:39 to the VIP's HMI channel; in the VIP firmware, command 26 with `2` posts the same internal message
  as the knob's long-press branch, and that message leads to the "manual reset" routine, which saves and then
  resets the VIP processor. The updater's 143:25 `[1]` leads to a different routine that leaves a marker for
  the VIP's loader, so that the VIP stays in its update loop.
- **Native emulator (real 5614 VIP firmware on the RH850 QEMU, breakpoints over its debug port):**
  - Sending 143:39 `[26, 2]` from Linux with our `wcp-vmf` helper: the VIP went through the remote power key
    handler and the manual-reset routine and reached the reset routine. The VIP's settings memory got its manual-reset
    counter written (0 → 1), nothing else changed. The update routine was not reached.
  - Control: holding the emulated power knob for 13 s ran the **same** routines in the same order and wrote
    the same counter.
  - A second send in the same emulator run left the emulated VIP stuck in its settings-memory wait. That is an
    emulator artefact: after the first send the emulated VIP carried on with its parts stopped, because its
    self-reset is not modelled; on the radio the processor resets at that point.
- **Indirect car evidence that a VIP self-reset takes the i.MX6 down with it:** when the stock updater prepares an
  update, it asks the VIP for its (update) reset and has no `reboot` of its own on that path. Every update the
  owner has flashed restarted the whole radio that way. That is a different VIP routine with the same last step;
  it says nothing about the sound afterwards.
- **What the emulator cannot show:** the emulator does not model the VIP's self-reset, and it has no wire from
  the VIP to the i.MX6's power or reset. So in the emulator nothing restarts, for this message or for the
  knob. That the whole radio restarts, and that the sound is fine afterwards, is inferred from "same code as
  the knob" and must be checked on the car.

## Risks

- One write to the VIP's settings memory per restart (the counter, plus the settings it saves anyway). Fine for
  occasional use (a test arm); for a restart at *every* start this adds up: count it before deciding.
- Linux is cut off without a shutdown, like the knob. Run `sync` first. The root file system is read-only in
  normal mode; `/pss1` and `/pss2` already see unclean restarts today.
- Not tried on the car: whether the radio switches itself back on after the reset (the knob does), and how long
  it takes. `wcp-vmf` has never run on the real radio.

## Proposal for `run.sh` (not built)

Where W006 now writes the marker and asks the owner to restart with the knobs:

1. Write the marker and the history line as today, then `sync`.
2. Write a line to the card: `restart: asking the VIP (143:39 [26,2])`, then `sync`.
3. Send the message once through `wcp-vmf`: `send 143 39 26 2`, then `quit`. Log the `sent … RC` line.
   **The arming boot does not unpack `programs.tar.xz` today**, so either mount the RAM disk and unpack first
   (RAM check, about 7 s on the car), or ship the 10 KiB `wcp-vmf` on flash beside `run.sh` (inside the 6 MiB
   budget). Any failure here (no helper, send rc < 0) goes straight to step 4's message.
4. Wait up to 20 seconds. If Linux is still running, write to the card and the history: `no restart after 20 s:
   please restart with the knobs`, and go on as W006 does (watcher idles; the next start binds).
5. Never send it twice in one boot, never in the shutdown pass, never while a cable CarPlay session runs.
6. A card switch (for example `wcp-restart-knobs`) keeps the W006 behaviour (no message), so the first car
   test can compare both.

First car test: one arm with the message, then the same checks as after W006 (cable CarPlay and FM sound,
no cuts), and the time from the message to the FM page.
