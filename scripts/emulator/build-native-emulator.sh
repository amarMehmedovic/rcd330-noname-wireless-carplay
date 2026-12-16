#!/bin/bash
# Builds the whole-radio emulator (dmaniaa's QEMU fork: qemu-system-arm -M rcd330 + qemu-system-rh850)
# natively on an Apple Silicon Mac, with USB host passthrough (libusb). See docs/dev/NATIVE-EMULATOR.md.
#
# Sources and the prepared radio files come out of the Docker volume rcd330-build (scripts/emulator/build-emulator.sh
# must have run there once). Everything lands in ~/rcd330-native-emu (outside this repository: it holds
# the radio's firmware files, which must never be committed).
#
#   scripts/emulator/build-native-emulator.sh            # copy (first time only), configure, build
#   scripts/emulator/build-native-emulator.sh --recopy   # copy sources and radio files from the volume again
#   --force: compile even while the Docker emulator (rcd330-emu) runs (it starves it; normally refused)
#   RCD330_NATIVE_DIR=<dir>          build somewhere else (default ~/rcd330-native-emu; the run scripts honour it too)
#   RCD330_VOLUME_EMULATOR=<folder>  copy from that folder of the volume instead of emulator (e.g. emulator-next,
#                                    used while a new upstream version is tested beside the current one)
#
# Needs: Docker (only for the copy), Xcode command line tools, Homebrew: meson ninja pkgconf glib pixman
# libusb dtc. The firmware update file must be in ~/rcd330 (same file Docker mounts as /fw).
set -euo pipefail
W=${RCD330_NATIVE_DIR:-$HOME/rcd330-native-emu}
FW_DIR=${RCD330_FW_DIR:-$HOME/rcd330}
CACHE_NAME=std_plus_pss-6.5inch_5614_VW_PQ_ROW
VOLEMU=${RCD330_VOLUME_EMULATOR:-emulator}
case "$VOLEMU" in ''|*[!A-Za-z0-9._-]*) echo "RCD330_VOLUME_EMULATOR: one folder name, letters/digits/._- only" >&2; exit 1 ;; esac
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
        "tar -C /b/$VOLEMU --exclude=qemu/build --exclude=qemu/.git \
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
# (A freshly staged cache has no vip_dflash.bin until the first boot: then nothing to keep here.)
[ -f "$C/vip_dflash.bin.orig" ] || [ ! -f "$C/vip_dflash.bin" ] || cp "$C/vip_dflash.bin" "$C/vip_dflash.bin.orig"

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

# 4b. Our QEMU fixes (scripts/emulator/patches/qemu-*.patch). Since qemu-rcd330 95c4ccd8a3 (dmaniaa merged them, 15 Dec 2026)
#     both are upstream, so with a current checkout every patch is skipped; the files stay for older checkouts.
#     Per patch: reverse dry-run passes -> already in, skip; forward dry-run passes -> apply; neither, but the
#     marker is in the source (an older or upstream-edited version of the same fix) -> skip with a note;
#     otherwise stop. RCD330_NO_PATCHES=1 skips them all.
#     - qemu-chipidea-port-speed.patch (marker PSPD in hw/usb): the i.MX ChipIdea USB port reports the device speed
#       (PORTSC[27:26]) and sets USBSTS bit 7 (SRI) each frame. Without it every device runs at full speed; with the
#       speed alone the radio's 3.0 kernel busy-waits forever for SRI after resetting a high-speed device.
#     - qemu-imx-uart-no-false-overrun.patch (marker "nfree - 1" in hw/char/imx_serial.c): never fill the UART's
#       32nd FIFO slot, which QEMU marks as an overrun; typed or pasted lines arriving at once otherwise lose
#       characters ('?' in the radio's shell).
patch_marker_present() {   # <patch file>: the fix's marker is in the QEMU source
    case "$(basename "$1")" in
    qemu-chipidea-port-speed.patch) grep -rqs PSPD "$Q/hw/usb" "$Q/include/hw/usb" ;;
    qemu-imx-uart-no-false-overrun.patch) grep -qs 'nfree - 1' "$Q/hw/char/imx_serial.c" ;;
    *) return 1 ;;
    esac
}
if [ "${RCD330_NO_PATCHES:-0}" != 1 ]; then
    for PATCH in "$(cd "$(dirname "$0")" && pwd)"/patches/qemu-*.patch; do
        P=$(basename "$PATCH")
        if (cd "$Q" && patch -p1 -R -s -f --dry-run < "$PATCH" >/dev/null 2>&1); then
            echo "QEMU patch $P: already in the source, skipped"
        elif (cd "$Q" && patch -p1 -s -f -N --dry-run < "$PATCH" >/dev/null 2>&1); then
            (cd "$Q" && patch -p1 -s -N < "$PATCH") || { echo "patch $P failed" >&2; exit 1; }
            echo "QEMU patch $P: applied"
        elif patch_marker_present "$PATCH"; then
            echo "QEMU patch $P: neither applies nor reverts, but its fix is in the source (another version); skipped"
        else
            echo "QEMU patch $P: does not apply and its fix is not in the source; stopping" >&2; exit 1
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
echo "Ready. Start with: scripts/emulator/run-native-emulator.sh"
