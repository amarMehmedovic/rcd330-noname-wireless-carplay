#!/bin/bash
# Builds the whole-radio emulator (dmaniaa's QEMU fork: qemu-system-arm -M rcd330 + qemu-system-rh850)
# natively on an Apple Silicon Mac, with USB host passthrough (libusb). See docs/NATIVE-EMULATOR.md.
#
# Sources and the prepared radio files come out of the Docker volume rcd330-build (scripts/build-emulator.sh
# must have run there once). Everything lands in ~/rcd330-native-emu (outside this repository: it holds
# the radio's firmware files, which must never be committed).
#
#   scripts/build-native-emulator.sh            # copy (first time only), configure, build
#   scripts/build-native-emulator.sh --recopy   # copy sources and radio files from the volume again
#   --force: compile even while the Docker emulator (rcd330-emu) runs (it starves it; normally refused)
#
# Needs: Docker (only for the copy), Xcode command line tools, Homebrew: meson ninja pkgconf glib pixman
# libusb dtc. The firmware update file must be in ~/rcd330 (same file Docker mounts as /fw).
set -euo pipefail
W=${RCD330_NATIVE_DIR:-$HOME/rcd330-native-emu}
FW_DIR=${RCD330_FW_DIR:-$HOME/rcd330}
CACHE_NAME=std_plus_pss-6.5inch_5614_VW_PQ_ROW
RECOPY=0
FORCE=0
for a in "$@"; do
    case "$a" in
    --recopy) RECOPY=1 ;;
    --force) FORCE=1 ;;
    *) echo "unknown option: $a" >&2; exit 1 ;;
    esac
done
if [ "$FORCE" = 0 ] && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx rcd330-emu; then
    echo "the Docker emulator (rcd330-emu) is running; compiling now can starve it (--force to override)" >&2
    exit 1
fi
COPIED=0

for f in meson ninja pkgconf glib pixman libusb dtc; do
    brew list --formula "$f" >/dev/null 2>&1 || { echo "missing Homebrew formula: $f (brew install $f)" >&2; exit 1; }
done

# 1. Copy sources (no Linux build dir, no git history) and the base 5614 cache out of the volume.
if [ "$RECOPY" = 1 ] || [ ! -f "$W/src/qemu/configure" ]; then
    rm -rf "$W/src" && mkdir -p "$W/src"
    docker run --rm -v rcd330-build:/b -v "$W/src":/out rcd330-build sh -c \
        "tar -C /b/emulator --exclude=qemu/build --exclude=qemu/.git \
             --exclude='rcd330-fw/build/cache/${CACHE_NAME}_*' -cf - qemu rcd330-fw | tar -C /out -xf -"
    COPIED=1
fi
Q=$W/src/qemu
R=$W/src/rcd330-fw
C=$R/build/cache/$CACHE_NAME

# 2. Fix the links that point into the container (/work/..., /fw/...).
ln -sfn ../qemu "$R/qemu"
TAR=$(ls "$FW_DIR"/std_plus_pss-6*5614*.tar 2>/dev/null | head -1)
[ -n "$TAR" ] || { echo "no 5614 firmware tar in $FW_DIR" >&2; exit 1; }
mkdir -p "$R/original-fw"
ln -sfn "$TAR" "$R/original-fw/$CACHE_NAME.tar"

# 3. After a copy: plain rootfs (what test/full-emulator/hmi-screen/apply.sh none does; the volume's copy may
#    hold a test layer) and a pristine VIP data flash. The fresh mtime on rootfs.cpio.gz also keeps
#    run_rcd330.sh from re-staging with Linux tools.
[ "$COPIED" = 0 ] || cp "$C/rootfs.base.cpio.gz" "$C/rootfs.cpio.gz"
[ -f "$C/vip_dflash.bin.orig" ] || cp "$C/vip_dflash.bin" "$C/vip_dflash.bin.orig"

# 4. QEMU's configure insists on a test-only python group (setuptools, wheel) that Homebrew's python
#    lacks and --disable-download forbids fetching. Make that step a warning (idempotent).
OLD='${source_path}/pythondeps.toml tooling || exit 1'
NEW='${source_path}/pythondeps.toml tooling || echo "WARNING: python tooling group not installed (only needed for QEMU tests)"'
if grep -qF "$OLD" "$Q/configure"; then
    python3 - "$Q/configure" "$OLD" "$NEW" <<'EOF'
import sys
p, old, new = sys.argv[1:]
s = open(p).read()
open(p, 'w').write(s.replace(old, new, 1))
EOF
fi

# 4b. Our QEMU fixes (scripts/patches/qemu-*.patch), each applied once (skipped if already in);
#     RCD330_NO_PATCHES=1 skips them all.
#     - qemu-chipidea-port-speed.patch: the i.MX ChipIdea USB port reports the device speed (PORTSC[27:26]) and
#       sets USBSTS bit 7 (SRI) each frame. Without it every device runs at full speed; with the speed alone the
#       radio's 3.0 kernel busy-waits forever for SRI after resetting a high-speed device.
#     - qemu-imx-uart-no-false-overrun.patch: never fill the UART's 32nd FIFO slot, which QEMU marks as an
#       overrun; typed or pasted lines arriving at once otherwise lose characters ('?' in the radio's shell).
if [ "${RCD330_NO_PATCHES:-0}" != 1 ]; then
    for PATCH in "$(cd "$(dirname "$0")" && pwd)"/patches/qemu-*.patch; do
        if ! (cd "$Q" && patch -p1 -R -s -f --dry-run < "$PATCH" >/dev/null 2>&1); then
            (cd "$Q" && patch -p1 -s -N < "$PATCH") || { echo "patch $PATCH failed" >&2; exit 1; }
        fi
    done
fi

# 5. Configure (VNC only, libusb for usb-host, system libfdt from Homebrew's dtc) and build.
B=$Q/build
if [ ! -f "$B/build.ninja" ]; then
    mkdir -p "$B"
    (cd "$B" && PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig:/opt/homebrew/share/pkgconfig ../configure \
        --target-list=arm-softmmu,rh850-softmmu --disable-werror --disable-docs \
        --disable-gtk --disable-sdl --disable-tools --disable-guest-agent --disable-download --disable-slirp \
        --enable-libusb --enable-vnc --enable-fdt=system \
        --extra-cflags=-I/opt/homebrew/include --extra-ldflags=-L/opt/homebrew/lib)
fi
ninja -C "$B" -j4 qemu-system-arm qemu-system-rh850
"$B/qemu-system-arm" --version | head -1
echo "Ready. Start with: scripts/run-native-emulator.sh"
