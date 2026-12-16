#!/bin/bash
# Runs the whole radio in the emulator natively on the Mac (after scripts/emulator/build-native-emulator.sh).
# Console on this terminal (type into the radio's shell), screen on VNC 127.0.0.1:5900, VIP control
# port 127.0.0.1:4444, QEMU monitor on /tmp/mon.sock (scripts/emulator/emulator-screenshot.py works with it), QMP on
# /tmp/qmp.sock (scripts/emulator/emulator-tap.py; another path with --qmp <sock>).
#
#   scripts/emulator/run-native-emulator.sh                          # plain boot
#   scripts/emulator/run-native-emulator.sh --usb-host 0bda:c820     # + give the Mac's USB device 0bda:c820 to the radio
#   scripts/emulator/run-native-emulator.sh --dry-run                # print the QEMU command lines only
#   scripts/emulator/run-native-emulator.sh --keep-vip-state         # keep the VIP's saved settings from the last boot
#
# --usb-host may be repeated; the device may also be plugged in after the start (QEMU attaches it when it
# appears). Other options go to upstream tools/run_rcd330.sh (e.g. --sd <img>, --usb <img>).
# Stop: Ctrl-C in this terminal (ends both QEMUs; Ctrl-A X does not work, the console is not muxed),
# or "quit" on the monitor socket.
set -euo pipefail
W=${RCD330_NATIVE_DIR:-$HOME/rcd330-native-emu}
R=$W/src/rcd330-fw
MON=${RCD330_MONITOR:-/tmp/mon.sock}
QMP=${RCD330_QMP:-/tmp/qmp.sock}
FW=$R/original-fw/std_plus_pss-6.5inch_5614_VW_PQ_ROW.tar
[ -x "$R/qemu/build/qemu-system-arm" ] || { echo "run scripts/emulator/build-native-emulator.sh first" >&2; exit 1; }

EXTRA=""
NHOST=0
ARGS=()
DRY=0
KEEPVIP=0
while [ $# -gt 0 ]; do
    case "$1" in
    --usb-host)
        [[ "${2:-}" =~ ^([0-9a-fA-F]{4}):([0-9a-fA-F]{4})$ ]] || { echo "--usb-host needs VID:PID (hex), e.g. 0bda:c820" >&2; exit 1; }
        EXTRA="$EXTRA -device usb-host,vendorid=0x${BASH_REMATCH[1]},productid=0x${BASH_REMATCH[2]},bus=usb-bus.0,id=hostusb$NHOST"
        NHOST=$((NHOST + 1))
        shift 2 ;;
    --dry-run) DRY=1; ARGS+=("$1"); shift ;;
    --keep-vip-state) KEEPVIP=1; shift ;;
    --qmp) QMP=${2:?--qmp needs a socket path}; shift 2 ;;
    --qmp=*) QMP=${1#*=}; shift ;;
    *) ARGS+=("$1"); shift ;;
    esac
done

if [ "$DRY" = 0 ]; then
    # One emulator at a time (the Docker one included), and the ports must be free.
    if command -v docker >/dev/null && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx rcd330-emu; then
        echo "the Docker emulator (rcd330-emu) is running; stop it first" >&2; exit 1
    fi
    # (macOS cuts process names to 15 characters: "qemu-system-rh8", so -x qemu-system-rh850 never matches)
    if pgrep qemu-system- >/dev/null; then
        echo "another qemu-system-arm/rh850 is already running" >&2; exit 1
    fi
    for p in 5900 4444; do
        if lsof -nP -iTCP:$p -sTCP:LISTEN >/dev/null 2>&1; then echo "TCP port $p is in use" >&2; exit 1; fi
    done
fi

cd "$R"
# (not in --dry-run: a running emulator's sockets must stay; deleting the path cuts it off from its monitor)
# Checked again here, right before the rm.
if [ "$DRY" = 0 ]; then
    pgrep qemu-system- >/dev/null && { echo "a qemu-system-* is running; not touching $MON / $QMP" >&2; exit 1; }
    rm -f "$MON" "$QMP"
fi
# Start from the clean VIP data flash (saved settings) unless --keep-vip-state: a QEMU killed mid-write can
# leave changed settings behind (13 Dec 2026: menus came up in Chinese after an aborted boot).
C=$R/build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW
if [ "$DRY" = 0 ] && [ "$KEEPVIP" = 0 ] && [ -f "$C/vip_dflash.bin.orig" ]; then
    cp "$C/vip_dflash.bin.orig" "$C/vip_dflash.bin"
fi
# Same as scripts/emulator/run-emulator.sh: keep stdin for QEMU (<&0) so typing reaches the radio's console (upstream has
# had the <&0 itself since rcd330-fw ae7adf5; the first edit then matches nothing and changes nothing).
# Second edit: RCD330_EXTRA_ARGS (word-split, no spaces inside an argument) is added to the QEMU command.
sed -e 's|^\( *\)"\${QEMU_CMD\[@\]}" &$|\1"${QEMU_CMD[@]}" <\&0 \&|' \
    -e 's|^    -serial stdio$|    -serial stdio ${RCD330_EXTRA_ARGS:-}|' \
    tools/run_rcd330.sh > tools/run_rcd330_native.sh
grep -q 'RCD330_EXTRA_ARGS' tools/run_rcd330_native.sh || { echo "upstream run_rcd330.sh changed; update this script" >&2; exit 1; }
chmod +x tools/run_rcd330_native.sh
RCD330_EXTRA_ARGS="$EXTRA" RCD330_VNC=1 RCD330_BIND=127.0.0.1 exec ./tools/run_rcd330_native.sh \
    --fw "$FW" --headless --monitor "$MON" --qmp "$QMP" ${ARGS[@]+"${ARGS[@]}"}
