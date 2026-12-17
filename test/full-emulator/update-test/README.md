# Running the radio's own updater on a package in the emulator

EMULATOR ONLY. A separate test radio (firmware id `..._T`, own cache folder), so the normal emulator is
never touched. Nothing here goes into a package.

## Use (inside the build container)

    # once
    docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro rcd330-build \
        test/full-emulator/update-test/emu.sh prepare
    # layer + boot (the layer's patched sysupdate needs the gitignored build/re/update-test/sysupdate-5614-patch.txt,
    # mounted at /re-update-test because build/ is the Docker volume in the container; --native does this itself)
    docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro \
        -v "$PWD/build/re/update-test":/re-update-test:ro rcd330-build \
        test/full-emulator/update-test/emu.sh layer flash /work/build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
    docker run -d -t --name rcd330-flash -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro rcd330-build \
        test/full-emulator/update-test/emu.sh run
    docker logs rcd330-flash 2>&1 | tr -d '\r' | grep -a '^TEST'          # progress
    docker exec rcd330-flash python3 -I /work/scripts/emulator/emulator-screenshot.py /tmp/s.png /tmp/mon.sock
    docker logs rcd330-flash > build/update-test/<name>.log 2>&1; docker rm -f rcd330-flash

`emu.sh run` gives the guest 1536 MiB (`RCD330_MEM`, applied to `tools/run_rcd330.sh` by
`scripts/emulator/build-emulator.sh`). For a second package starting from the first one's result:
`docker logs rcd330-flash 2>&1 | docker run -i --rm … emu.sh state <first pkg>` (checks every file's md5
against what the guest printed), then `emu.sh layer flash <second pkg> /work/build/update-test-state/state.tar`.
This needs the report (`TEST END`) of the first run; it has not been used yet.

## What the layer holds (second cpio appended to the initramfs)

- `/sysupdate/flag.ini` + `update_info.ini`: boot straight into update mode with the package name.
- `/usb.img`: FAT image holding the package, attached to `/dev/loop0` by the rcS test lines.
- `/etc/rc.d/rcS` (`rcS-update-test.diff` + `pathfix` in `emu.sh`): puts `/test/bin` first in `PATH`, where
  `cp find xargs awk free` point to a full busybox (see below; the emulator's own `/bin/busybox` has only 50
  applets and no `find`/`xargs`/`awk`/`free`, which the normal-mode menu needs), snapshots
  `/opt`, `/pss1`, `/pss2` (md5 list + copies of `launch.sh` and both `stdplus.ini`), starts `/test/watch.sh`.
- `/test/watch.sh`: every 10 s prints memory, file counts, running cp/tar/scripts, OOM lines; runs the
  report once the install has been quiet for 60 s (or 60 s after `flag.ini` changes, or at the time limit). (`du` is useless here: files on the RAM root file system show 0 blocks.)
- `/sbin/reboot` (`reboot-stub.sh`): the report (changed files with md5, diffs of the three files, CRLF
  counts, version lines, base64 of the small changed files for `emu.sh state`), once, instead of rebooting.
- `/bin/mount` (`mount-wrapper.sh`), `/pss1/config/sysupdate.conf` (stock, `ENABLE=1`), `/opt/sysupdate`
  patched by `patch_sysupdate_for_emulator.py` (emulated VIP never answers the update handshake).

## Native Mac emulator (14 Dec 2026)

Same kit, with `--native` (see `docs/dev/NATIVE-EMULATOR.md`). The layers go into the native emulator's own cache
(`~/rcd330-native-emu`), the stick is a FAT32 image attached as a real USB stick (`--usb`), not a loop file.

    E=test/full-emulator/update-test/emu.sh
    $E layer flash std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar --native    # update mode, stick image built
    $E run --stick --native        # report ends with TEST END (~2 min); stop: printf 'quit\n' | nc -U /tmp/mon.sock
    $E state std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar --native           # console.log -> update-state.tar
    $E layer installed --native; $E run --native                                 # normal boot of the result
    $E layer flash <second pkg> --state --native; $E run --stick --native   # e.g. the plain VW update on top
    $E layer probe <pkg> --native  # normal boot + stick + /sysupdate watcher (menu path: hold Setup 6 s)
    $E layer none --native         # back to the plain radio

Nothing persists natively: each QEMU start, and also a `system_reset`, reloads the RAM root from the
initramfs; a typed `reboot` does nothing. So the result of one run is carried to the next with `emu.sh state`.

## Kit notes (what the earlier runs taught; dated results of old builds are no longer listed here)

- **The emulated VIP never answers the update handshake,** so the updater never asks for its reboot: the test copy of
  `sysupdate` is patched to go on (test layer only), and the layer's `reboot` stub prints the report instead. The
  `system("reboot")` and `cp /pss1/stdplus.ini /opt/` sit in `sysupdate`'s VIP message handler.
- **In the Docker image `cp` is `lsusb`** (the firmware's `usr/bin/cp`, first in the emulator init's `PATH`); the layer
  puts a full busybox first. That was the old "backup never finishes".
- The updater's coding restore rewrites `/opt/stdplus.ini` (e.g. adds `RVC=0`); normal mode copies
  `/pss1/stdplus.ini` over it at the next start anyway.
- **Space check:** the emulator's root reports no size. `UT_OPTFS=<MiB> emu.sh layer flash … --native` puts `/opt` on
  a tmpfs of its own (`pre.sh`), so WCPFULL's free-space check measures real numbers (only `/opt` is modelled).
- **`/bin/mount` shim ignores every mount under `/tmp`.** With `UT_CARDTEST` the layer passes exactly
  `mount -t tmpfs … /tmp/wcp` to the real mount. The emulator's `/tmp` is a 735 MB tmpfs (the radio's: 5 MB).
- **Seed for a state with the right coding:** a state file holding only `opt/stdplus.ini` and `pss1/stdplus.ini` as a
  real normal-mode start leaves them (`[CODING] BT=1 CODINGS=3 RVC=1`, `[VIP]` section), copied to `update-state.tar`,
  then `layer flash … --state`. Without it the coding is 0/0/0 and the screen software shows Chinese.
  `desk-state.tar` and `owner-state.tar` are made this way.
- Card tests: `UT_CARDTEST=1` (boot 1, stand-in card `cardtest-card.sh`), `UT_CARDTEST=2` (the test boot),
  `UT_CARDDIR=` (a card folder from an earlier boot), `UT_CARDKB=`, `UT_CARDMOUNT=shim` (our mount ignored),
  `UT_STANDBY=`, `UT_STATE=`. Phones button: `UT_WCPUI=1` (GL extras + stand-in back end).
- `wcpbind` always fails in the emulator (its root is a ramfs that refuses bind sources), so the test boot falls
  back to the listen test. The emulator's init does not reap orphans: zombies are expected.
- Give `state` a log path without spaces.

## Quick native run (about 5 minutes; written 16 Dec 2026, NOT run yet)

For a car-iteration check of the watcher and the test boot (W004 and later) without waiting real minutes. Uses only
knobs that have run before; the order and the timings below are expected, not seen.

**What can be shortened, and what cannot.** `run.sh`'s own test variables (`STEP`, `TICK`, `ROUNDS`, `WSTEP` (10 s
between looks at the cards), `WPOLLS`, `WNOCARD` (the "armed boot but no card" window, 120 s),
`WCP_STANDBY_GRACE`, `R`) are for `package/rehearse.sh` only: in the emulator `run.sh` is started by the
installed `launch.sh` line with the radio's environment, and no `emu.sh` option passes them in (none is added on
purpose: it would be an untested path). What does work is what the shipped `run.sh` reads from the card:
`wcp-minutes.txt` (first line 1 to 60: the test length in minutes, default 5) and `wcp-standby.txt` (`UT_STANDBY`).
So: the trigger is on the card from power-on (found at the watcher's first look, a few seconds after `launch.sh`,
instead of a card put in by hand minutes later as in the W004 run, which armed at uptime 375 s), the restart still
waits for uptime 90 s (`MINUP`), and the test boot runs 1 minute instead of 5.
**Since W006 `run.sh` never calls `reboot`** (the owner restarts with the two knobs): `UT_CARDTEST=1`'s `reboot`
stand-in (`cardtest-reboot.sh`) is no longer reached, so boot 1 below ends at "armed" in the card's `wcp-status.txt`
(no "CARDTEST END"); start boot 2 by hand (`UT_CARDDIR`). The kit has not been adapted or run with W006.

**States (checked 16 Dec 2026, read only).** In the native cache (`$C` below): `update-state.tar` is an old
WCPTEST8 + WCPPHONES state (14 Dec), `desk-state.tar` = `owner-state.tar` = W008's install (since 16 Dec 2026, copy in `build/phase3-runs/w008-native/installed-state.tar`; W007's was in
`build/phase3-runs/w007-native/installed-state.tar`; before: the diagnostic build's, 1d26e758…), so **none holds W004**. W004's installed state is `build/phase3-runs/watch-native/installed-state.tar` (Mac side).
The seed (only `opt/stdplus.ini` and `pss1/stdplus.ini` as a real ENTRY_CMD leaves them, coding 1/3/1; 4 KiB) is
today `$C/update-state.before.tar`; every `emu.sh state … --state` overwrites that name, so copy it away first.

    E=test/full-emulator/update-test/emu.sh; P=std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
    C=~/rcd330-native-emu/src/rcd330-fw/build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW     # the native cache
    G="python3 -I scripts/desk-test/guest.py --sock /tmp/rcd330-cmd.sock"                   # root shell in the radio
    BOOT="env RCD330_MEM=1536 scripts/emulator/native-console/boot.sh --cmd-sock /tmp/rcd330-cmd.sock"
    cp $C/update-state.tar $C/update-state.before-quick.tar                  # to put back afterwards
    [ -f $C/seed-state.tar ] || cp $C/update-state.before.tar $C/seed-state.tar   # once; tar -tf: the two ini files only
    # 0. a state of the package under test (~3 min; needed for every new build; the Mac's build/packages must hold
    #    the package: scripts/build/quick-build.sh copies it there). For W004 itself skip this and instead:
    #    cp build/phase3-runs/watch-native/installed-state.tar $C/update-state.tar
    cp $C/seed-state.tar $C/update-state.tar
    UT_OPTFS=33 $E layer flash $P --state --native; $E run --stick --native   # "TEST END" after ~2 min, then:
    printf 'quit\n' | nc -U /tmp/mon.sock; $E state $P --state --native     # -> $C/update-state.tar
    # 1. boot 1 (~1.5 min): wcp-test on the card from power-on: armed at the watcher's first look, restart asked
    #    at uptime ~90 s (MINUP); "CARDTEST END" in ~/rcd330-native-emu/run/console.log, then quit
    UT_CARDTEST=1 $E layer installed --native; $BOOT
    #    variant, a card put in later (W005 and later look at a card's files only when its mount line changes, so a
    #    file written onto the mounted card is NOT seen: unmount it, wait more than one 10 s step, mount it again):
    #    UT_CARDTEST=1 UT_CARDEMPTY=1 $E layer installed --native; $BOOT   and in another terminal at ~30 s:
    #    $G exec 'echo quicktest1 > /mnt/sdcard/wcp-test; sync'     # card stays in: not armed (wcp-status.txt absent)
    #    $G exec '/opt/dbg/busybox umount /mnt/sdcard'; sleep 15     # "card out" (a "cards: none" history line)
    #    $G exec '/bin/busybox mount -t vfat /dev/mmcblk0p1 /mnt/sdcard'   # "card in": armed within 10 s
    # 2. boot 2, the test boot (~1.5 min): 1-minute test, boot 1's history carried over
    mkdir -p $C/quick-card; echo quicktest1 > $C/quick-card/wcp-test.armed; echo 1 > $C/quick-card/wcp-minutes.txt
    tr -d '\r' < ~/rcd330-native-emu/run/console.log | grep -a '^CARDTEST:   ' | sed 's/^CARDTEST:   //' > $C/quick-history.txt
    UT_CARDTEST=2 UT_CARDDIR=/native-cache/quick-card UT_HISTORY=/native-cache/quick-history.txt \
        $E layer installed --native; $BOOT
    #    expect "test started" at uptime ~6 s and "test ended" at ~66 s; then read the card and quit:
    $G exec 'cat /mnt/sdcard/wcp-status.txt; tail -n 30 /mnt/sdcard/wcp-result.txt'
    # afterwards: the native cache as it was
    cp $C/update-state.before-quick.tar $C/update-state.tar; $E layer none --native

Expected time (not measured): boots 1 + 2 with their layers about 5 minutes; with step 0 about 8 minutes.
`UT_CARDDIR`, `UT_HISTORY`, `UT_CARDEMPTY` reach the layer build through `test/full-emulator/native.sh` (forwarded as
they are), so their paths are the container's: the native cache is `/native-cache` there.
One emulator at a time; quit with `printf 'quit\n' | nc -U /tmp/mon.sock`. Boot 2's card holds no SSH key and no
standby file this way (add `wcp-ssh-key.pub` / `wcp-standby.txt` to `quick-card/` to test those). The W004 run's logs
and card copies are in `build/phase3-runs/watch-native/`.

## Results (16 Dec 2026, W008: install + 1-minute test boot, no dongle)

Seed + `UT_OPTFS=33 layer flash` W008 (d591b7b8…): installed, 31376 KiB free, `5614-W008`. `UT_CARDTEST=2` with a card holding
`wcp-test.armed` + `wcp-minutes.txt` = 1: test started at 4.6 s, ended at 64.4 s; `== Wi-Fi country: GB (default)`, 8821cu
`result 0 (rtw_country_code=GB)`, the driver's parameter read back as `GB` (no wlan0, so no proc lines); `== dongle (after
loading the drivers)` and `(end of the test)` lines; no driver-CD lines (none there). `desk-state.tar` = `owner-state.tar` =
`build/desk-test/desk-state.tar` = this install's state (f0a05615…; the old copy `build/desk-test/old/desk-state.before-w008.tar`).
Logs and card: `build/phase3-runs/w008-native/`.

## Results (16 Dec 2026, W007: back to stock with the plain VW update)

The plain update must be on the stick (and in the volume's and the Mac's `build/packages`, for `layer` and `state`) under a
name the updater finds: `std_plus_pss-6.5inch_…` (the owner's download says `6_5inch`). Copies removed afterwards.
- `UT_OPTFS=33 layer flash …WCPFULL.tar --state` on the seed: installed, `/opt/stdplus.ini` AP_VER 7.4.0.5, `5614-W007`.
- `layer probe <plain update> --state` (normal boot of that state): `/pss1` made by rcS with 7.4.0.5; Setup 6 s → Software
  update → Update software → release → "Are you sure" → Continue → Next: `IsPackageValid() ret=1 error_result=0`,
  `flag.ini` = `FLAG_UPDATE_HOST`. Same with W007 itself on the stick. Control: seed (7.4.0.3) + plain update → `ret=0
  error_result=6`, "Error: Variant conflict". Tap points: list rows (400, 100), Continue (210, 438), Next (590, 438).
- `layer flash <plain update> --state` (update mode): `launch.sh` stock md5, CUSTM 5614, AP_VER 7.4.0.3; `/opt/wcp` stays.
- Logs and screens: `build/phase3-runs/w007-native/`.

