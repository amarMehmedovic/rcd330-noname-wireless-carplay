# The whole-radio emulator, natively on the Mac (with USB passthrough)

Short version: the same emulator as in Docker (dmaniaa's QEMU fork, `-M rcd330` + the `rh850` VIP), built as
a native Apple Silicon program. It boots the 5614 radio to the FM page, roughly twice as fast as the Docker
copy or more (rough: one boot each), and it can hand a real USB device from the Mac to the emulated radio (`usb-host`, via libusb). That
last part has **not yet been tried with a real device in the radio** (see "Real USB device, bare QEMU" below).

Why: when the RTL8821CU dongle arrives, plug it into the Mac and test our drivers, Bluetooth and Wi-Fi on the
radio's own kernel at the desk, before the car.

## Version (15 Dec 2026) and updating to a new upstream

Current: **rcd330-fw `ae7adf5`** (Emulator Plan 5) and **qemu-rcd330 `95c4ccd8a3`** (merge of our PR #1: both QEMU fixes
below are upstream now). Before: rcd330-fw `5bfcd05`, qemu `5f2040801e` (+ our two patches). Rollback copies:
`~/rcd330-native-emu-old` (Mac) and the volume folder `emulator-old-5bfcd05` (rename it back to `emulator`, and the Mac
folder back to `~/rcd330-native-emu`; both sides together, because the layer kits compare their `rootfs.base.cpio.gz`).

What the update changed for us:
- Staging (`tools/build_rootfs.sh`): new `/sbin/init` (from `init.c`) and hal shim, both still built from source by
  `scripts/emulator/build-emulator.sh` (checked: they differ from `tools/prebuilt/`); `/usr/bin/msc` gets a guard line for the
  new `--pss-img` disk. The 5614 `rootfs.base.cpio.gz` therefore changed (sha256 7fdda9d6…), so the cache was staged
  again. Unchanged: `libQtCore.so.4` is still upstream's prebuilt stand-in (as before; the 5614 update has none), busybox is ours.
- New init: waits up to 1 s for a card on the second SD controller (persistent `/pss`, only with an `index=1` SD drive;
  our `--sd` stays on the first) and starts a root shell on UART2 (`/dev/ttymxc1`). On 5614 nothing else holds `ttymxc1`.
- New hal shim: `/dev/mtd5` becomes a 12 MiB file `/pss2/mtd5.bin` (RAM) when a program opens it; `BT_VER` read from the
  `[VIP]` section.
- `run_rcd330.sh`: `-smp` from `--smp`/`QEMU_SMP`, **default 1** (keep it: the radio is an i.MX6 Solo); `<&0` is upstream
  now. Our edits (`RCD330_VNC`, `RCD330_BIND`, `RCD330_MEM`, `RCD330_EXTRA_ARGS`, safe tar unpack) still apply.
- Nothing new is downloaded at build or run time (`tools/build_hmi.sh` downloads Qt/FreeType sources, but we never run it).

New upstream features (not yet used by our kits):
- **UART2 exec channel**: `scripts/emulator/native-console/boot.sh --cmd-sock /tmp/rcd330-cmd.sock` (or `run-native-emulator.sh`)
  gives a second root shell on a Unix socket, without echo or prompt and separate from the console log. Tried: `echo …;
  pidof hmi` answered at once. Could replace `type.py` for scripted commands (clean output, no console noise).
- **Snapshots** (`--snapshot-img <qcow2>`, `savevm`/`loadvm`): needs `qemu-img`, which our configure leaves out
  (`--disable-tools`), and the VIP is a second QEMU; not tried.
- `--pss-img <file>` (persistent FAT32 `/pss1` + `/pss2` across starts, on a second USB disk LUN) and `--base-rootfs <dir>`
  (a full NAND dump's libraries instead of upstream's stand-ins): not tried. `--pss-img` could replace `emu.sh state` for
  update tests, but it changes the USB layout the stick test uses.
- SMP (`--smp 2`): not for us (i.MX6 Solo).

How the update was done (repeat it this way next time):
1. In the volume, a fresh folder `emulator-next`: `git clone --reference /b/emulator/<x> --dissociate` of both upstreams
   (branch tips = the new SHAs, so no checkout needed), `qemu/subprojects/keycodemapdb` copied from the old tree.
2. Stage with the folder mounted as `build/emulator`:
   `docker run … -v rcd330-build:/work/build --mount type=volume,src=rcd330-build,dst=/work/build/emulator,volume-subpath=emulator-next
   -v ~/rcd330:/fw:ro -e EMU_ROOTFS_ONLY=1 -e FW=/fw/<5614 tar> rcd330-build scripts/emulator/build-emulator.sh` (pin the new SHAs first).
3. `RCD330_NATIVE_DIR=~/rcd330-native-emu-new RCD330_VOLUME_EMULATOR=emulator-next scripts/emulator/build-native-emulator.sh`;
   copy the old `vip_dflash.bin.orig` into the new cache (a fresh stage has none; also put it into the volume's cache as
   `vip_dflash.bin`, done on 15 Dec, so that `--recopy` gets a clean flash).
4. Test with both variables set (every script honours them; `native.sh` mounts the volume folder for the layer builds).
5. Switch (lock held, no QEMU): rename both sides, then `rm -rf ~/rcd330-native-emu/src/qemu/build` and run the build script
   again (meson's build folder holds absolute paths).

Tests of 15 Dec 2026 (new build, 1 CPU): FM page (VNC shot); 80-character typed line intact; `P3_PASSES=M emu3.sh layer lo`
+ `p3 wireless-vmf`: 115 → Connect → 113 → 29, fake iPhone 200 frames, screen shim 200 data calls, clean end; update kit:
WCPFULL installed (after-script status 0, launch.sh stock + 2 lines, `5614-WCPF`), then WCPREMOVE (launch.sh stock md5,
`/opt/wcp` and `/pss2/wcp` gone, `/pss1` back to `5614`); `apply.sh wcpui`: Phones button and phone name on App-Connect;
emulated stick hot-plug: high speed, `sda`, clean disconnect. Update kit side notes: flashed without `--state`, so
`/pss1` had no `[VIP]` section, sysupdate saw the VIP versions as `NA` and the flag stayed `FLAG_UPDATE_HOST` (the seeded run
of 14 Dec ended in `FLAG_UPDATE_VIP`); after WCPREMOVE `/opt/stdplus.ini` still says `5614-WCPF` (mode 755), as in the old
emulator's run (`build/phase3-runs/wcpfull-native/logs/f3-flash-wcpremove.log`); `/pss1` is back to `5614`. Not run on
the new build: `UT_CARDTEST`, the other `p3` words (ssh, standby, term, opus), `P3_DEVPLUG=wrap`. After the switch: FM page, typing, hot-plug, exec channel
again from `~/rcd330-native-emu`. Not done: the Linux (Docker) QEMU build in the volume (`scripts/emulator/build-emulator.sh`
without `EMU_ROOTFS_ONLY`, ~30 min), so `scripts/emulator/run-emulator.sh` and the Docker-only kits (`emu3.sh prepare`/`P3_ID`,
`hmi-screen/boot_test.sh`) need that first; their `_P3`/`_T` caches are only in `emulator-old-5bfcd05`.

## Build

    scripts/emulator/build-native-emulator.sh            # first run: copies sources from Docker, then builds (~2 min)
    scripts/emulator/build-native-emulator.sh --recopy   # copy sources and radio files from the volume again

It refuses to compile while the Docker emulator (`rcd330-emu`) runs (`--force` overrides). The radio
files are reset to the plain rootfs only when they are copied.

- Everything lives in `~/rcd330-native-emu` (outside the repo; it holds radio firmware files, never commit them).
- Sources: copied out of the Docker volume `rcd330-build` (`emulator/qemu`, `emulator/rcd330-fw`, without the
  Linux build folder and git history), so it is exactly the QEMU we already use. The copy itself downloads nothing (the volume's sources come from the two upstream git repositories, see "Version").
- Radio files: the prepared 5614 cache (`build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW`: kernel, rootfs, VIP
  image, VIP data flash) is copied too, so no Linux staging tools are needed on the Mac. The script resets
  `rootfs.cpio.gz` to the plain `rootfs.base.cpio.gz` (same as `test/full-emulator/hmi-screen/apply.sh none`) and
  keeps a pristine `vip_dflash.bin.orig`. The firmware tar is taken from `~/rcd330`.
- Homebrew formulas: meson, ninja, pkgconf, glib, pixman, libusb (already there) and **dtc** (installed for this:
  QEMU's ARM boards need libfdt, which Docker gets from Debian's libfdt-dev).
- QEMU configure: `--target-list=arm-softmmu,rh850-softmmu --enable-libusb --enable-vnc --enable-fdt=system
  --disable-slirp --disable-gtk --disable-sdl --disable-tools --disable-download`, plus
  `-I/opt/homebrew/include -L/opt/homebrew/lib` (meson does not look in `/opt/homebrew` for libfdt by itself).
  Cocoa support is built in but unused (screen on VNC only).

### Patches

Our two QEMU fixes (`scripts/emulator/patches/qemu-*.patch`, see "USB speed" and "Typing") are upstream since qemu-rcd330
`95c4ccd8a3`. The build script skips a patch that is already in (reverse dry-run passes, or its marker is in the source:
`PSPD` in `hw/usb`, `nfree - 1` in `hw/char/imx_serial.c`), applies it to older checkouts, and stops otherwise.

One more, not to the emulator itself: QEMU's `configure` insists on a test-only Python group (setuptools,
wheel) that Homebrew's Python does not have, and `--disable-download` forbids fetching it. The build script
turns that one `|| exit 1` into a warning (copy in `~/rcd330-native-emu/patches/01-configure-tooling-optional.patch`).
The C code compiled with no changes and no warnings (Apple clang 21).

## Run

    scripts/emulator/run-native-emulator.sh                         # plain boot
    scripts/emulator/run-native-emulator.sh --usb-host 0bda:c820    # + give the Mac's USB device 0bda:c820 to the radio

- Console in the terminal (type into the radio's shell), screen on VNC `127.0.0.1:5900`, VIP control port
  `127.0.0.1:4444`, QEMU monitor on `/tmp/mon.sock`, QMP on `/tmp/qmp.sock` (for `scripts/emulator/emulator-tap.py`;
  `--qmp <sock>` for another path). Same as the Docker setup, so
  `scripts/emulator/emulator-screenshot.py /abs/path/shot.png` works unchanged. Give it an **absolute** path: QEMU
  writes the picture relative to its own folder.
- Stop: **Ctrl-C** (ends both QEMUs and cleans up). Ctrl-A X does not work here.
- It refuses to start if the Docker emulator (`rcd330-emu`) or another `qemu-system-arm` runs, or if port
  5900 or 4444 is taken (one emulator at a time).
- Other options go to upstream `tools/run_rcd330.sh` (`--sd <img>`, `--usb <img>`, `--dry-run`).
- How it works: it runs a copy of upstream `run_rcd330.sh` with two edits: stdin kept for QEMU (as in
  `scripts/emulator/run-emulator.sh`) and extra QEMU arguments for `usb-host`.
- The test layers (`hmi-screen/apply.sh`, `phase3/emu3.sh`) work natively with `--native`: see "Testing CarPlay
  on the native emulator" below.
- It deletes `/tmp/mon.sock` and `/tmp/qmp.sock` only when it really starts (never with `--dry-run`, never while
  a `qemu-system-*` runs): deleting the path of a running emulator's socket cuts it off from its monitor for good
  (happened once on 14 Dec 2026).

## What was tested (13 Dec 2026, one boot)

| Check | Result |
|---|---|
| Build | OK, 2 min 8 s (`ninja -j4`, M-series, 10 cores) |
| Boot to the FM page | **OK**: "88.3 MHz", presets, Band/Station list/Tune/Setup |
| HMI `VPowerProxy::WS_RUNNING` | at 5.6–7.1 s kernel time |
| `start_carplay.sh` runs | at 7.1–11.2 s kernel time (Docker, run 19 in `docs/design/dual-mode-plugin.md`: about 15–25 s) |
| Guest clock | tracks the wall clock (uptime 234 s after 237 s) |
| `usb-host` compiled in | yes (`qemu-system-arm -device help` lists it) |
| libusb on macOS | `-machine none` + `info usbhost`: libusb's macOS backend runs its scan (`LIBUSB_DEBUG=4`), returns zero devices and no error (nothing is plugged in; the Mac shows only its two built-in buses). Claiming a real device: later seen with a bare QEMU (see "Real USB device, bare QEMU"); `usb-host` device created and waits for its device |
| USB bus | `usb-bus.0` exists (first of four i.MX6 ChipIdea controllers; upstream's `--usb` uses it too) |
| Hot-plug (emulated stick via monitor) | radio log: `usb 1-1: new … USB device`, `scsi0 : usb-storage`, `sda`, the radio's media service reacts; `device_del` gives `USB disconnect` |
| Hot-plug of `usb-host` via monitor | `device_add usb-host,…,id=dongle` / `device_del dongle` both accepted |
| Real USB device passed through | not into the radio yet; a bare QEMU opened a real stick (see "Real USB device, bare QEMU") |
| Build script from scratch (`--recopy`) | OK, 2 min 25 s including the copy from Docker |

Quick check without the radio, once a device is plugged in:

    (sleep 1; echo "info usbhost"; sleep 1; echo quit) | \
      ~/rcd330-native-emu/src/qemu/build/qemu-system-arm -machine none -display none -nodefaults -monitor stdio

Why the speed-up (inferred, not measured): the `rcd330-build` Docker image is amd64, so on this arm64 Mac all of Docker's QEMU runs
under a second layer of emulation. The native build has no such layer. Wall-clock time to the FM page was
not measured precisely. The first screenshot was taken late because the screenshot path was relative.

## Hot-plug from the monitor (for the "pull the dongle out" tests)

    printf 'device_add usb-host,vendorid=0x0bda,productid=0xc820,bus=usb-bus.0,id=dongle\n' | nc -U /tmp/mon.sock
    printf 'device_del dongle\n' | nc -U /tmp/mon.sock
    printf 'info usb\n' | nc -U /tmp/mon.sock

(Checked against a bare QEMU.) With `--usb-host` at start, the device should also be pluggable later: QEMU
watches for it (not yet seen with a real device).

## USB speed (fixed by our QEMU patch)

Without a fix the radio's kernel saw every USB device at full speed (12 Mbit/s, "not running at top speed"):
QEMU's ChipIdea model never fills the port-speed field PORTSC[27:26], which the radio's TDI/ARC EHCI driver
reads. Filling it alone made things worse: after resetting a high-speed device the i.MX6 3.0 kernel
(`MX6_USB_HOST_HACK`, enabling HOSTDISCONDETECT) clears USBSTS bit 7 (SRI, start of frame) and busy-waits
for it, and QEMU never set that bit, so the kernel spun forever (no `sda`, console unresponsive).

`scripts/emulator/patches/qemu-chipidea-port-speed.patch` does both: speed in PORTSC[27:26] and SRI set each frame
(write-1-to-clear), only for the ChipIdea controller. The build script applies it (skip all our patches with
`RCD330_NO_PATCHES=1`). Seen on 13 Dec 2026: virtual stick as `new high speed USB device`, `sda` attached,
radio UI kept running. Not yet seen with a real device through `--usb-host`. The Docker build had neither fix before qemu `95c4ccd8a3`; with that version (once its Linux QEMU is built) it has both.

14 Dec 2026, after the QEMU maintainer's review: SRI was only set while QEMU's frame timer ran, which stops when
both USB schedules are idle (and slows to every 65 ms otherwise). Now clearing SRI starts the timer within 1 ms,
and it runs until SRI is set again; also named constants, the flag renamed `tdi_quirks`, one blank line less in
the UART patch. Seen natively: on the old build, clearing SRI by hand with idle schedules (`busybox devmem
0x02184144 32 0x80`) left it clear for 5+ s; on the new build it is back by the next read. On hot-plug the radio's
kernel clears SRI with the async schedule on, so it never hung, but it waited longer (1588–4397 polls, now
909–947). New build: FM page, 4 hot-plugs after 20 s idle (480 Mb/s, `sda`, shell answers), idle CPU unchanged
(~13 %), fast-typed 85-character lines intact. Resume and suspend were not traced.

(Obsolete since qemu `95c4ccd8a3`, kept for older checkouts.) **Rebuilding `~/rcd330-native-emu` with the new patch files:** take the old ones out first, or the build script
stops with "patch … failed" (its "already applied?" check cannot see the old version):

    cd ~/rcd330-native-emu/src/qemu
    for p in qemu-chipidea-port-speed qemu-imx-uart-no-false-overrun; do
      git -C "<this repo>" show 9242a37:scripts/emulator/patches/$p.patch | patch -p1 -R
    done

then `scripts/emulator/build-native-emulator.sh`. (`--recopy` would also work, but it deletes all of `src/`, including the
firmware cache with any test layer, `update-state.tar` and `update-stick.img`.)

## Real USB device, bare QEMU (13 Dec 2026)

- A bare QEMU (`-M virt` + `qemu-xhci`, monitor `device_add usb-host,vendorid=0x1005,productid=0xb113`) opened a
  real USB stick at 480 Mb/s, without sudo; libusb detached macOS's driver.
- The device only opens once the VM is running (not under `-S`).
- The stick went back to macOS afterwards.
- Not yet passed into the radio itself.

## When the dongle arrives (to check, not yet known)

The one-command kit for this is `scripts/desk-test.sh` (owner steps: `docs/car/WCPFULL-STEPS.md` "Desk test first"); the
steps below are the manual way.

1. Plug it into the Mac. Find its IDs: `system_profiler SPUSBHostDataType` (RTL8821CU is usually `0bda:c820`
   or `0bda:c821`). Some of these dongles first show up as a small CD-ROM (driver disk, `0bda:1a2b`) and
   need a "mode switch". If macOS mounts a disk from it, eject that first.
2. See whether macOS binds a driver to it: `ioreg -p IOUSB -l -w0 | less` (look for the device and its
   interfaces). macOS has no driver for this Wi-Fi chip; whether its Bluetooth stack grabs the BT interface is unknown.
3. Start: `scripts/emulator/run-native-emulator.sh --usb-host <vid>:<pid>`. If QEMU says it cannot claim or detach
   the device, try once with `sudo`. With a USB stick a bare QEMU needed no sudo: libusb detached macOS's driver
   itself (see "Real USB device, bare QEMU"); the dongle is untested.
4. In the radio: `dmesg | tail`, then load our modules (`kernel/` build output; get them in with
   `--usb <img>` or `--sd <img>`), then hostapd / `wcpd` as on the car.
5. The port runs at high speed with our patch (see "USB speed"); the real dongle has not been tried yet.

## Typing into the console (fixed by our QEMU patch)

QEMU's i.MX UART marks the character stored in the 32nd slot of its receive FIFO as an overrun. A real UART
receives one character per bit time, so the radio drains the FIFO long before that; QEMU hands over a whole
typed or pasted line at once, and the radio's shell showed `?` for some characters (also the "garbled digits"
seen in the Docker runs). `scripts/emulator/patches/qemu-imx-uart-no-false-overrun.patch` never fills that slot.
Seen on 13 Dec 2026: an 80-character line typed at full speed and a pasted line arrived intact.

Saved settings: each start copies the clean VIP data flash back (`vip_dflash.bin.orig`), because a QEMU killed
mid-write once left the menus in Chinese. `--keep-vip-state` keeps the last boot's settings instead.

For scripted runs (Claude): see "Testing CarPlay on the native emulator" (`scripts/emulator/native-console/`).


## Testing CarPlay on the native emulator

The phase-3 test kit (`test/full-emulator/phase3/`) and the screen layers (`hmi-screen/apply.sh`) run on the native
emulator. Only their build stays in Docker (the `rcd330-build` image has the ARM cross compiler); the boot is native.
Run everything below **on the Mac**, from the repository. One emulator at a time; check `pgrep -l qemu-system` first.

**Install a layer** (refused while a `qemu-system-*` runs; takes effect at the next start):

    P3_PASSES=M test/full-emulator/phase3/emu3.sh layer lo --native                    # pass M, devshim
    P3_PASSES=M P3_DEVPLUG=wrap test/full-emulator/phase3/emu3.sh layer lo --native    # pass M, dual-mode plug-in (run V2)
    test/full-emulator/hmi-screen/apply.sh label --native                              # (or diag)
    test/full-emulator/hmi-screen/apply.sh none --native     # back to plain (same as emu3.sh layer none --native)

How: `--native` (or `NATIVE=1`) runs the same script in `rcd330-build` with the native cache
(`~/rcd330-native-emu/src/rcd330-fw/build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW`) mounted; the container builds
the layer as usual and writes `rootfs.cpio.gz` = native `rootfs.base.cpio.gz` + layer cpio there. The Docker volume's
`rootfs.cpio.gz` is not touched. It refuses if the native base differs from the volume's (the layer is built
against the volume's `stage`). `none` is a plain copy on the Mac, no Docker. Shared code: `test/full-emulator/native.sh`.
The fresh mtime of `rootfs.cpio.gz` keeps `run_rcd330.sh` from staging the rootfs again (it re-stages only when the
firmware tar, `tools/*.sh` etc. are newer); a boot that re-staged prints `Staging firmware` on the console.
The layer takes whatever `build/fake-iphone`, `build/out/wcp-vmf`, `build/plugin` and `build/phase3/cpclient` hold
in the volume (build them first, as for Docker).

**Start and drive** (scripted; a person can also use `scripts/emulator/run-native-emulator.sh` in a terminal and type):

    RCD330_MEM=1024 scripts/emulator/native-console/boot.sh          # blocks: start it in the background
    #  console → ~/rcd330-native-emu/run/console.log (previous one kept as console.log.prev)
    grep -a "P3 M: ready" ~/rcd330-native-emu/run/console.log
    python3 scripts/emulator/native-console/type.py                   # Enter
    python3 scripts/emulator/native-console/type.py p3 wireless-vmf   # types a line, then Enter
    python3 scripts/emulator/emulator-screenshot.py /abs/path/shot.png
    python3 scripts/emulator/emulator-tap.py 565 252                  # tap (screen pixels 800x480) through /tmp/qmp.sock
    printf 'quit\n' | nc -U /tmp/mon.sock                    # stop (ends both QEMUs)

`RCD330_MEM=1024` matches what `emu3.sh run` gives the Docker emulator (`emu3.sh run --native` does the same,
interactively). Typing is reliable natively (UART patch), so digits are fine; the `p3` words stay digit-free for
Docker. `~/rcd330-native-emu/run/{boot.sh,type.py,ptyrun.py}` now only call the repository copies.

**Restore** when done: stop the emulator, then `test/full-emulator/hmi-screen/apply.sh none --native`
(`cmp rootfs.cpio.gz rootfs.base.cpio.gz` in the cache is then equal).

**Tested (14 Dec 2026, one boot):** `P3_PASSES=M P3_DEVPLUG=wrap … layer lo --native`, boot (no re-staging) →
`P3 M: ready` (wcpbind EINVAL, plug-in installed by copy, as in Docker run V2) → `p3 wireless-vmf` → page 115
"New device detected" → tap Connect (565,252) → HMI pages 113, then 29 with the screen shim's test band; fake iPhone
sent 200 frames, exit 0; screenshim 200 data calls; clean end (`201:8 [3,0]`, iOS-typed remove, flag file gone).
Then `apply.sh none --native`: rootfs equal to base. Still Docker-only: the layer build itself, `emu3.sh prepare`
(separate test radios via `P3_ID`), and the update test (`test/full-emulator/update-test/`).
