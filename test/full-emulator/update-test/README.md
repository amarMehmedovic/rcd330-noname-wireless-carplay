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
        test/full-emulator/update-test/emu.sh layer flash /work/build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST6.tar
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
    $E layer flash std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar --native   # update mode, stick image built
    $E run --stick --native        # report ends with TEST END (~2 min); stop: printf 'quit\n' | nc -U /tmp/mon.sock
    $E state std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar --native          # console.log -> update-state.tar
    $E layer installed --native; $E run --native                                 # normal boot of the result
    $E layer flash <second pkg> --state --native; $E run --stick --native   # (WCPREMOVE was used here; deleted in W007)
    $E layer probe <pkg> --native  # normal boot + stick + /sysupdate watcher (menu path: hold Setup 6 s)
    $E layer none --native         # back to the plain radio

Nothing persists natively: each QEMU start, and also a `system_reset`, reloads the RAM root from the
initramfs; a typed `reboot` does nothing. So the result of one run is carried to the next with `emu.sh state`.

Results (WCPTEST8 then WCPREMOVE, logs and screenshots kept outside the repo):
- Update mode, both packages: accepted, `PACK_TYPE` VW_PQ_PSS, config flags all 0 except middleware,
  item `opt/wcp`; `before: nothing to do`; backup made and removed in < 1 s; `tar -xvf … opt/wcp -C /`;
  `HostAppUpdate() end ret = 1`; after-script ran. Then `SendUpdateStatus 3` and handshake retries forever:
  the emulated VIP never answers, so the reboot is never asked for (report after 60 s quiet).
- WCPTEST8: `launch.sh` = stock + exactly the two lines, `opt/wcp/launch.sh.orig` = stock; `/pss1/stdplus.ini`
  differs from stock only in `CUSTM_PQ`/`CUSTM_MQB` = `5614-WCP8`; `/pss2/wcp` not created.
- Normal boot of that result: Setup > Software update shows "Software: 5614-WCP8" (no Hardware field on
  that page); without an SD card `run.sh` waits its 5 min for a card and exits; no `/tmp/wcp`, nothing else of ours.
- Normal-mode menu with the WCPREMOVE stick: "Select release" > "Are you sure…" > "Attention…" > Next:
  package checked and accepted, `flag.ini` = `FLAG_UPDATE_HOST`, `update_info.ini` written (144 bytes, no
  `[CODING]`), then `SendUpdateStatus 1` to the VIP 4 times and stop; the screen stays on "Attention".
- WCPREMOVE: `/opt/launch.sh` and `/pss1/stdplus.ini` byte-identical to the stock firmware's, `/opt/wcp` and
  `/pss2/wcp` gone. `/opt/stdplus.ini` is not the stock one, but only through the updater's own coding
  restore (adds `RVC=0`), the same after either package; on the radio normal mode first copies
  `/pss1/stdplus.ini` over it (seen: ENTRY_CMD), so that file is rewritten by every update anyway.

## Results (13 Dec 2026, WCPTEST6)

**Why the backup "never finished" before: not memory.** The emulator's init (`tools/arm_init/init.c`) sets
`PATH=/opt:/usr/sbin:/usr/bin:/sbin:/bin:.`, and the firmware ships `usr/bin/cp`, which is really
`lsusb` (usbutils 0.70, 48 KB). So every `cp` in the emulator runs lsusb: `cp: invalid option -- 'r'` +
lsusb help (log `build/update-test/wcptest6-run1-cp-is-lsusb.log`; the same already happens at boot,
`cp -a` in the filesystems script). `sysupdate` then just sits there. The real radio's etc/profile has
`/bin` first, so there `cp` is busybox's (inferred; the real radio's init PATH is not known). Memory was
not short: 1.4 GiB guest, ~1.15 GiB free throughout.

Run 2 (PATH fixed for the test, 1536 MiB), log `build/update-test/wcptest6-run2.log`, screenshots
`wcptest6-screen-*.png`. Seen:
- package accepted, `before: nothing to do`;
- backup done and removed within the first ~45 s (`/sysupdate/backup` gone by the first check);
- `tar -xvf` listed all 17 `opt/wcp/*` files: the files came from the install, not from a state layer
  (this run had none);
- `/opt/wcp` then held 19 entries (folder + 17 files + 1 more), which fits the after-script's
  `launch.sh.orig` (inferred: the report that would show it never ran);
- screen "正在更新软件..." (updating software), progress 55 % → 99 % in ~6 min, then stuck at 99 %;
  `flag.ini` stayed `FLAG_UPDATE_HOST` (rewritten without newline), no reboot request in 17 min; stopped
  at t=1020 s on request, before the report, so `launch.sh` / `stdplus.ini` contents were **not** seen.

Why it stops at 99 % (from the code, not proven): the `system("reboot")` and
`cp /pss1/stdplus.ini /opt/` are in `sysupdate`'s VIP message handler, i.e. they run only when
the VIP answers. The emulated VIP never answers update messages.

## Next

- To see the reboot path too: find which VIP message `sysupdate` waits for at 99 % and have the emulated
  VIP (or a test-only patch of the copy) send it.

## Results (14 Dec 2026, WCPPHONES: the Phones button's packages, native)

- `layer flash …_WCPPHONES.tar --state --native` on the saved WCPTEST8 state, then `state … --state --native`
  (adds the result to that state), `UT_WCPUI=1 layer installed --native` (normal boot; adds the emulator's GL
  extras and a stand-in back end, the add-on itself comes in through the installed `launch.sh` line), then
  `layer flash …_WCPREMOVE.tar --state --native`.
- Results: `docs/research/phones-button-research.md` §12; logs and screens in `build/phones-research/step3/`.
- Give `state` a log path without spaces.
- Card-test restart (14 Dec 2026): `UT_WCPUI=1 UT_CARDTEST=1 emu.sh layer installed --native` boots the installed
  state with a stand-in SD card (`cardtest-card.sh`) and a reporting `reboot` (`cardtest-reboot.sh`); the wireless
  package's real `run.sh` arms the card and asks for the restart; `CARDTEST` lines show what is left for the
  next boot. Results: `docs/research/phones-button-research.md` §12.

- Desk kit (15 Dec 2026, `scripts/desk-test.sh`): `UT_STATE=desk-state.tar UT_CARDTEST=2 UT_CARDDIR=/native-cache/desk-card
  UT_CARDKB=8192 emu.sh layer installed --native` boots the test boot from the kit's own state file with exactly the card
  files the kit staged (no fixed password line, no test key); the RAM disk behind the stand-in card is 100 MiB.

## Results (14 Dec 2026, WCPTEST8 with SSH and the standby grace time, native, clean state)

- `layer flash …_WCPTEST8.tar --native` (no `--state`): accepted, `m_vipNeedUpdate = 0`, `tar` listed the
  `opt/wcp` files (new: `dropbearmulti`), after-script ran: `launch.sh` changed, `launch.sh.orig` = stock md5,
  CUSTM 5614 → 5614-WCP8. `state` made from that log (all 29 changed files md5-equal to the guest).
- `layer flash …_WCPREMOVE.tar --state --native`: `opt/launch.sh` and `pss1/stdplus.ini` back to the stock md5
  (852709f2…, b6c289ac…), every `opt/wcp` file gone, CUSTM 5614. Logs: `build/phase3-runs/update-test-ssh/`.
- Afterwards the native cache's `update-state.tar` was put back to the one that was there before (the hand-built
  WCPTEST8 + WCPPHONES state) and the root file system to plain.
- `UT_CARDTEST=2 UT_STANDBY=20 emu.sh layer installed --native` on that state (the test boot): boot.sh consumed the
  marker, `wcpbind` failed as usual in the emulator (ramfs), `run.sh` ran the listen test, found no `wlan0`/`hci0` and
  ended without its main loop ("SSH: needs the access point"). A second `run.sh` started by hand with `R=` a stand-in
  root (real `/opt/wcp`, card, `/pss2`; fake `wlan0`/`hci0` folders and uptime) ran the main loop with the real
  standby watcher: 16:1 standby/wake sent with `wcp-vmf` → every transition logged, clean end
  (`build/phase3-runs/update-test-ssh/cardtest-boot2-standby.log`). The emulator's init does not reap orphans
  (many zombies, also stock ones), so a zombie `wcp-vmf` after the watcher stops is expected there.

## WCPFULL's space check (15 Dec 2026, native)

WCPFULL's after-script unpacks our files from the stick only if the root file system has room (`df`). The emulator's
root is a RAM file system that reports no size, so the script would always (safely) install nothing. For the test,
`UT_OPTFS=<MiB> emu.sh layer flash … --native` puts `/opt` on a tmpfs of its own (`pre.sh`: a copy of `/opt`, sized
its use + `<MiB>`, bound over `/opt` before the updater starts); the shipped script runs unchanged and measures real
numbers. Only `/opt` is modelled (`/usr`, `/lib`, `/sysupdate` stay on the RAM root). `make_state.py` takes our files
from WCPFULL's `wcp/` folder.

Results (logs and screens in `build/phase3-runs/space-guard-native/`, WCPFULL 8a5e3d26… with a 16 MiB margin (needed 24280 KiB); the 24 MiB build 39fbc58e… needs 32472 KiB, see below):
- `UT_OPTFS=40`: `/opt` 136316 KiB used + 40960; after the radio's own items 38544 KiB free (so a same-version
  reflash of `opt` cost about 2.4 MiB net here); needed 24280 → installed; `launch.sh` stock + 2 lines; note on the
  stick. Normal boot (`UT_CARDTEST=1`): FM page, Software update shows `5614-WCPF`, `run.sh` armed the card and asked
  for its restart.
- WCPREMOVE on that state (`--state`): `launch.sh` stock md5, `/opt/wcp` and `/pss2/wcp` gone, `/pss1` back to `5614`.
- `UT_OPTFS=20`: 18064 KiB free after the radio's items, needed 24280 → "NOT installed: too little room"; `launch.sh`
  stock md5, no `/opt/wcp`, mark `5614`, `AP_VER` 7.4.0.3.
- Rebuilt with a 24 MiB margin (39fbc58e…, `UT_OPTFS=40`): 38544 KiB free, needed 32472 → installed, `5614-WCPF`,
  `launch.sh` stock + 2 lines. (The normal boot and WCPREMOVE above ran on 8a5e3d26…; only the margin number differs.)

## Compressed programs, RAM disk, system report (15 Dec 2026, native, WCPFULL 68824558…)

After the first flash on the car (31452 KiB free there, the old package needed 32472): our programs are one archive on
flash (`/opt/wcp/programs.tar.xz`), unpacked by `run.sh` into a tmpfs of our own at `/tmp/wcp` (docs/dev/DEVELOPING.md
"Flash budget"). Logs, screens and the emulator's `wcp-install.txt` are in gitignored `build/phase3-runs/compressed-native/`.

- **The emulator's `/bin/mount` shim ignores every mount under `/tmp`** (exit 0, nothing mounted). The shipped scripts
  then rightly ran nothing (trigger → `wcp-test.failed`, reason on the card: first try of the card test). So with
  `UT_CARDTEST` the layer's `/bin/mount` passes exactly `mount -t tmpfs … /tmp/wcp` to the real mount and everything
  else to the shim. The emulator's `/tmp` is a 735 MB tmpfs (the radio's: 5 MB), so "how full is `/tmp`" is read as
  used KiB, not from its size.
- **Seed for a state with the right coding:** a state file holding only `opt/stdplus.ini` and `pss1/stdplus.ini` as a
  real normal-mode ENTRY_CMD leaves them (26 lines, LF, `[CODING] BT=1 CODINGS=3 RVC=1`, `[VIP]` section), copied to
  `update-state.tar`, then `layer flash … --state`. The updater's coding restore then writes `BT=1 CODINGS=3 RVC=1`
  (CRLF) by itself. `desk-state.tar` and `owner-state.tar` are made this way; without the seed they get 0/0/0 and
  the screen software shows Chinese.
- Run 1, `UT_OPTFS=33 emu.sh layer flash …WCPFULL.tar --state --native` (seed): 31376 KiB free after the radio's own
  items, needed 27304 (files 2728 + margin 24576) → installed, `launch.sh` stock + 2 lines, `5614-WCPF`;
  `wcp-install.txt` on the stick with the "== system" report (11 KiB; uptime 59.4 s at the script's start, report
  0.15 s, script end 60.1 s).
- Run 2, normal boot of that state: FM page (English), `/pss1` `5614-WCPF`, coding 1/3/1, `run.sh` waiting for a
  card, **no `/tmp/wcp`, no `/tmp/run`, nothing mounted**; the radio's `/tmp` holds 360 KiB (all its own).
- Run 3, `UT_CARDTEST=2`: `boot.sh` mounted the tmpfs at 4.4 s (before `wcpbind`, which fails in the emulator as
  always); `run.sh`: free RAM logged before/after, **17 files unpacked and checked in 1360 ms**, RAM disk 7548 KiB
  used; load logger running as `/tmp/wcp/bin/wcpd`; no dongle → "nothing to pair". The radio's `/tmp`: still 360 KiB
  used (ours there: the mount point and the link `/tmp/run/wcp`).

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
WCPTEST8 + WCPPHONES state (14 Dec), `desk-state.tar` = `owner-state.tar` = W007's install (since 16 Dec 2026; copy in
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

