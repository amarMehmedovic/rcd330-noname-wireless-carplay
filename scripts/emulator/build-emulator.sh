#!/bin/bash
# Builds the emulator used for testing: dmaniaa's QEMU fork (radio CPU + VIP chip), the whole-radio
# file system from your update, and the test-only kernel modules (simulated Wi-Fi and Bluetooth).
# Run after scripts/build/build-all.sh, inside the build container:
#
#   FW=/fw/<your 5614 update>.tar scripts/emulator/build-emulator.sh
#
# Written from the commands used during development; the QEMU part takes ~30 minutes the first time.
# EMU_ROOTFS_ONLY=1: only the sources and the whole-radio file system (no Linux QEMU build, no test modules), e.g. to
# prepare a new upstream version for the native Mac emulator (docs/dev/NATIVE-EMULATOR.md "Updating to a new upstream").
#
# Pinned upstream versions (15 Dec 2026): rcd330-fw ae7adf5 (Emulator Plan 5), qemu-rcd330 95c4ccd8a3 (includes our
# two QEMU fixes). Before: rcd330-fw 5bfcd05444204f4ee209e99c21c552b289f786fc, qemu 5f2040801e9b43bfe1e1aa4d4fa7bd042cbc300b.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=$ROOT/build
E=$B/emulator
: "${FW:?set FW to your 5614 update .tar}"
export REALGCC=arm-linux-gnueabi-gcc-9
MUSL=$B/sysroot/bin/musl-gcc
KM="ARCH=arm CROSS_COMPILE=arm-linux-gnueabi- CC=arm-linux-gnueabi-gcc-9 HOSTCFLAGS=-fcommon"
mkdir -p "$E"

echo "=== sources"
[ -d "$E/rcd330-fw" ] || git clone https://github.com/dmaniaa/rcd330-fw "$E/rcd330-fw"
FW_REV=ae7adf593c81013994bfac5cad3b50d5718beafd
QEMU_REV=95c4ccd8a37ce5dfb52eda0252ae3ef7bb4c1490
[ "$(git -C "$E/rcd330-fw" rev-parse HEAD)" = "$FW_REV" ] || git -C "$E/rcd330-fw" checkout -q "$FW_REV"
[ -d "$E/qemu" ] || git clone -b rcd330 https://github.com/dmaniaa/qemu-rcd330 "$E/qemu"
[ "$(git -C "$E/qemu" rev-parse HEAD)" = "$QEMU_REV" ] || git -C "$E/qemu" checkout -q "$QEMU_REV"
# QEMU's subprojects normally download from gitlab; use the GitHub mirror of keycodemapdb instead.
if [ ! -d "$E/qemu/subprojects/keycodemapdb/.git" ] && [ ! -f "$E/qemu/subprojects/keycodemapdb/LICENSE.BSD" ]; then
    rev=$(sed -n 's/^revision *= *//p' "$E/qemu/subprojects/keycodemapdb.wrap")
    git clone https://github.com/qemu/keycodemapdb "$E/qemu/subprojects/keycodemapdb"
    git -C "$E/qemu/subprojects/keycodemapdb" checkout -q "$rev"
fi
sed -i "s|^\(\s*\)subdir('fp')|\1# subdir('fp')  # test-only, needs a download|" "$E/qemu/tests/meson.build"

echo "=== QEMU (radio CPU and VIP chip)"
if [ "${EMU_ROOTFS_ONLY:-0}" = 1 ]; then
    echo "(skipped: EMU_ROOTFS_ONLY=1)"
elif [ ! -x "$E/qemu/build/qemu-system-rh850" ]; then
    mkdir -p "$E/qemu/build" && cd "$E/qemu/build"
    ../configure --target-list=arm-softmmu,rh850-softmmu --disable-werror --disable-docs --disable-gtk \
        --disable-sdl --disable-tools --disable-guest-agent --disable-download >/dev/null
    make -j"$(nproc)" >/dev/null
fi
rm -rf "$E/rcd330-fw/qemu" && ln -s "$E/qemu" "$E/rcd330-fw/qemu"

echo "=== whole-radio file system"
cd "$E/rcd330-fw"
# The update's links point outside the unpack folder; unpack so they stay inside it.
cp tools/build_rootfs.sh tools/build_rootfs.sh.orig 2>/dev/null || true
sed -i 's|^tar -xf "\$FW_SRC" -C "\$STAGE_DIR"$|python3 -I '"$ROOT"'/test/full-emulator/safe_extract.py "$FW_SRC" "$STAGE_DIR"|; s#^(cd "\$FACTORY_BASE_STAGE" \&\& tar "\${FACTORY_TAR_ARGS\[@\]}" .) | (cd "\$STAGE_DIR" \&\& tar -Uxf -)$#(cd "$FACTORY_BASE_STAGE" \&\& tar "${FACTORY_TAR_ARGS[@]}" .) | python3 -I '"$ROOT"'/test/full-emulator/safe_extract.py - "$STAGE_DIR"#' tools/build_rootfs.sh
# Screen on VNC without the Qt window, reachable from outside the container (scripts/emulator/run-emulator.sh).
sed -i 's|^if \[\[ "\$HEADLESS" -eq 0 \]\]; then$|if [[ "$HEADLESS" -eq 0 \|\| -n "${RCD330_VNC:-}" ]]; then|; s|-vnc "127.0.0.1:\${VNC_DISPLAY}"|-vnc "${RCD330_BIND:-127.0.0.1}:${VNC_DISPLAY}"|; s|socket,id=vipctl,host=127.0.0.1,|socket,id=vipctl,host=${RCD330_BIND:-127.0.0.1},|' tools/run_rcd330.sh
# Opt-in guest memory (RCD330_MEM=1536 → -m 1536; default stays the machine's 512 MiB). The update test
# (test/full-emulator/update-test/emu.sh run) needs it: the whole root file system lives in RAM there.
grep -q RCD330_MEM tools/run_rcd330.sh || sed -i 's|^if \[\[ -n "\$SD_IMG" \]\]; then$|if [[ -n "${RCD330_MEM:-}" ]]; then QEMU_CMD+=(-m "$RCD330_MEM"); fi\n&|' tools/run_rcd330.sh
mkdir -p original-fw && ln -sf "$FW" original-fw/std_plus_pss-6.5inch_5614_VW_PQ_ROW.tar
# Guest helpers built from source rather than the prebuilt copies.
mkdir -p build/arm_init build/arm_hal_shim "$B/fwlib"
"$MUSL" -march=armv7-a -static -O2 -o build/arm_init/init tools/arm_init/init.c
python3 -I "$ROOT/test/full-emulator/safe_extract.py" "$FW" "$B/fwlib" lib
L=$B/fwlib/lib
arm-linux-gnueabi-gcc-9 -O2 -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
    -shared -fPIC -nostdlib -Wl,-s -o build/arm_hal_shim/libhal_gpio_shim.so tools/arm_hal_shim/hal_gpio_shim.c \
    "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libdl.so.2" "$L/libpthread.so.0" "$L/libc.so.6" -lgcc
# (without glibc213_compat.c the radio's hmi stops at start: "undefined symbol: fstat")
BUSYBOX_BIN="$B/busybox-full-emulator/busybox" ./tools/build_rootfs.sh --fw original-fw/std_plus_pss-6.5inch_5614_VW_PQ_ROW.tar >/dev/null
C=build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW
[ -f $C/rootfs.base.cpio.gz ] || cp $C/rootfs.cpio.gz $C/rootfs.base.cpio.gz
# (an existing rootfs.base.cpio.gz is kept: after an upstream update, stage into a fresh folder or delete it first)
if [ "${EMU_ROOTFS_ONLY:-0}" = 1 ]; then echo "=== done (EMU_ROOTFS_ONLY=1)"; exit 0; fi

echo "=== test-only kernel modules (simulated Wi-Fi and Bluetooth controllers)"
cd "$B/linux"
cp .config .config.shipped
cat >> .config <<'K'
CONFIG_MAC80211=m
CONFIG_MAC80211_HWSIM=m
CONFIG_BT_HCIVHCI=m
K
# silentoldconfig (not oldconfig) also updates include/config/auto.conf, which M= module builds read.
{ yes "" 2>/dev/null || true; } | make $KM silentoldconfig >/dev/null
make $KM M=net/mac80211 KBUILD_EXTRA_SYMBOLS="$PWD/net/wireless/Module.symvers" modules >/dev/null
make $KM M=drivers/net/wireless KBUILD_EXTRA_SYMBOLS="$PWD/net/wireless/Module.symvers $PWD/net/mac80211/Module.symvers" CONFIG_MAC80211_HWSIM=m modules >/dev/null || true
make $KM M=drivers/bluetooth KBUILD_EXTRA_SYMBOLS="$PWD/net/bluetooth/Module.symvers" CONFIG_BT_HCIVHCI=m modules >/dev/null
mkdir -p "$B/out/test-modules"
cp net/mac80211/mac80211.ko drivers/bluetooth/hci_vhci.ko "$B/out/test-modules/"
cp drivers/net/wireless/mac80211_hwsim.ko "$B/out/test-modules/" 2>/dev/null || echo "note: build mac80211_hwsim.ko and lib/average (as a module) by hand if needed"
mv .config.shipped .config
{ yes "" 2>/dev/null || true; } | make $KM silentoldconfig >/dev/null   # back to the shipped settings
"$MUSL" -march=armv7-a -static -Os -s -o "$B/out/fake_bt_controller" "$ROOT/test/sim/fake_bt_controller.c"
"$MUSL" -march=armv7-a -static -Os -s -o "$B/out/fake_phone" "$ROOT/test/sim/phone.c"

echo "=== done. Run the whole radio headless:"
echo "  cd $E/rcd330-fw && ./tools/run_rcd330.sh --fw original-fw/std_plus_pss-6.5inch_5614_VW_PQ_ROW.tar --headless"
