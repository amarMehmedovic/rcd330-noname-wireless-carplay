# WCPFULL: the whole 5614 update plus the wireless files

**Not flashed on the real radio. Tested only in the emulator (14 Dec 2026).**
Package: `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar`, built on your machine from your own update file
(`…_CarPlayCallSoundFixed.tar`) by `package/build_full.py` into `build/packages/`. The package stage of
`scripts/build-all.sh` then copies it to the git-ignored `flash/` folder (with its line in `SHA256SUMS`). Do not share it.

## What it is

Your own 5614 update file, unchanged, with three small additions:

- the wireless files (`/opt/wcp`, exactly as in WCPTEST8);
- the two WCPTEST8 lines in `/opt/launch.sh`;
- System information shows **5614-WCPF**.

Every one of the 3706 files in your update file is still in it, byte for byte and in the same order. Only two
files change:

- `opt/stdplus.ini`: the version 7.4.0.3 becomes 7.4.0.4, so the radio accepts it (see below).
- `script/after_app_update.sh`: a short wrapper. It runs the radio's own after-script first (kept unchanged as
  `after_app_update.stock.sh`). If that script fails, the wrapper stops there. If it succeeds, the wrapper does the
  WCPTEST8 steps:
  1. checks every wireless file against its checksum;
  2. adds the two `launch.sh` lines;
  3. sets the version mark and changes the version back to 7.4.0.3.

The card test works exactly like WCPTEST8 (`docs/WCPTEST8-STEPS.md`).

## What the radio's own scripts do (unchanged, they ran in the emulator)

- **Before the copy:**
  - deletes `/opt/gresfiles` (the update puts it back);
  - writes the boot logo partition (`/dev/mtdblock5`) from the update's `logo.bin`.
- **After the copy:**
  - empties `/pss2/app_data`;
  - deletes `/race/database`, `/race/inter`, `/race/iPOD_logos`, `/race/mountab` and `/race/mount/base`.
- These scripts never touch `/opt/wcp` or `/pss2/wcp`.

A plain stock install of your file does exactly the same.

## Why the version change

The radio refuses an update with the same version as the installed one. In the emulator, your unchanged file was
refused and showed "Error: Variant conflict". Only the package copy changes, to 7.4.0.4. The radio ends up showing
7.4.0.3 as before.

7.4.0.4 is a one-character change (the file keeps its size). It also stays close to the real version if the restore
step never runs: if the radio's own after-script fails, our steps are skipped and the radio keeps showing 7.4.0.4.

After WCPFULL (inferred from the version check; not tried from the menu):
- WCPFULL itself can be flashed again;
- WCPREMOVE and WCPTEST8 are accepted;
- your unchanged stock file is refused, as it is today.

## Your settings (coding)

Checked in the emulator, line by line, against a plain install of your unchanged file from the same starting state.
After the first normal start, `/pss1/stdplus.ini` was identical to the stock install's except for the
`5614-WCPF` mark. Your coding is carried over exactly the way a stock install carries it. The values in the
emulator (BT=1, CODINGS=3, RVC=1, part number, Bluetooth C210) are the emulator's, not read from your radio.

The same happens with a stock install:
- `/pss1/stdplus.ini` is rebuilt from the new one (the updater deletes it);
- the key order in `[VIP]` changes;
- `/pss2/app_data` is emptied: **paired phones and the phonebook are wiped** (the radio recreates empty files).

## Risks, in plain words

- **This is a full dealer-style update.** All five update switches are on (kernel, bootloader, VIP, Bluetooth,
  software). In the emulator the radio's updater:
  - did no kernel or bootloader step (the versions were equal; there is no log line saying so, only the missing step);
  - skipped the Bluetooth firmware (C210 = C210);
  - **planned to reflash the VIP (the car-side chip), both of its parts.** It compared the emulated VIP's numbers
    (2.0.4.0 / 5.5.6.2) with the update file's (3.0.6 / 7.4.0.3) and found them different. Your stock file does the
    same. Which parts your real radio rewrites depends on its own version numbers, which have not been read yet.

  The emulator has no real VIP, so the VIP flash, the Bluetooth step and the final restart were **never seen**.
- **Power loss during the update is the main risk**, above all during the VIP flash. Only flash with the engine
  running or a battery charger on. Do not touch anything until the radio has restarted by itself.
- If the radio does not start its menu afterwards, neither WCPREMOVE nor another update can be run. Then only the
  UART console inside the radio helps. A broken VIP may not be fixable even that way.
- If WCPPHONES is installed, the full update resets `launch.sh`, so the Phones button is off afterwards (inferred,
  not tested). Install WCPPHONES again if you want it.

**Advice:** use WCPTEST8 (small, writes only `/opt/wcp`) for the wireless test. Use WCPFULL only if you really want
a full reinstall, and only after a WCPTEST8 card run went well.

## WCPREMOVE after WCPFULL

Tested in the emulator:
- `/opt/launch.sh` is back to your update file's version, byte for byte;
- `/opt/wcp` is gone (`/pss2/wcp` did not exist in that run; its removal was checked on the build machine only).

WCPREMOVE (3d2aee69…, rebuilt 14 Dec 2026) also puts the version mark back: **5614-WCPF → 5614**, only those two
lines change (build-machine rehearsal; the emulator run above was with the older WCPREMOVE 08c1ba54…, which left
5614-WCPF in place). WCPREMOVE does not touch anything else of the full update: the radio keeps the stock 5614
software from it.

## Steps

1. Copy only `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar` to the USB stick (no other `std_plus_pss-6.5inch*.tar`).
2. Engine running or charger on. Hold the **Setup** key for 5–6 s, then: Software update → Update software → pick the
   file → Continue → Next.
3. Wait. The radio restarts by itself, possibly more than once (VIP). Do not switch off.
4. Check System information: **5614-WCPF**. Check that your coding works (Bluetooth, camera if fitted).
