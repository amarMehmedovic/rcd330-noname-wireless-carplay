#!/bin/bash
# Desk test of the Wi-Fi + Bluetooth dongle, before the car: the dongle in the Mac, passed into the emulated radio
# (native emulator, docs/dev/NATIVE-EMULATOR.md), which runs WCPFULL's installed wireless files as a card test.
# EMULATOR ONLY: nothing here goes into a package or to the radio. Owner's sheet: docs/car/WCPFULL-STEPS.md "Desk test".
#
#   scripts/desk-test.sh                  find the dongle, boot the radio with it, show the progress; Ctrl-C stops
#   scripts/desk-test.sh --dry-run        only show which USB device would be passed (or why none), change nothing
#   scripts/desk-test.sh --airplay appletv   also put wcp-airplay.txt (appletv) on the card (Screen Mirroring check)
#   scripts/desk-test.sh --no-ssh-key     no wcp-ssh-key.pub on the card (default: your ~/.ssh/*.pub keys that pass)
#   scripts/desk-test.sh --no-dongle      boot without any USB device (tests the kit itself)
#   --fixture <ioreg plist>               with --dry-run only: USB devices from a saved file (tests of this script)
#   --hostapd-debug                       wcp-hostapd-debug on the card: hostapd runs with -dd -t (log: hostapd.log)
#   --ap open                             wcp-ap.txt "open" on the card: an OPEN access point (no password), to see
#                                         whether a phone can join at all. Diagnostic only, never on the car by default
#   --package <WCPFULL tar>               test another WCPFULL build (e.g. build/ap-try/...WCPFULL.tar) instead of
#                                         flash/'s: its wcp/ files replace /opt/wcp in a scratch copy of desk-state.tar
#                                         (desk-state-try.tar in the native cache, deleted afterwards); desk-state.tar
#                                         itself is never changed
#
# Safety:
# - Only a device whose exact vendor:product our 8821cu driver lists is passed (scripts/desk-test/usb.py, read from the
#   8821cu.ko in WCPFULL). 1005:b113 (the owner's USB stick) never; nothing else of the Mac either.
# - One emulator at a time: refuses if a qemu-system-* runs; lock /tmp/rcd330-emu.lock (owner "desk-kit").
# - Stops only the emulator it started; puts the native emulator's root file system and VIP settings back afterwards;
#   uses its own state file (desk-state.tar), never update-state.tar.
# - The radio's boot 1 (wcp-test -> armed -> restart) is not run: a restart of the native emulator keeps nothing, so
#   the kit boots straight into the test boot (boot 2), as UT_CARDTEST=2 does. Boot 1 was tested on its own
#   (UT_CARDTEST=1, test/full-emulator/update-test/README.md).
# - The dual-mode CarPlay plug-in cannot be bound in the emulator (RAM root file system), so the radio runs the
#   listen test (Bluetooth, iAP2, Wi-Fi, an AirPlay stand-in that logs requests), not the translator.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HERE=$ROOT/scripts/desk-test
NATIVE_DIR=${RCD330_NATIVE_DIR:-$HOME/rcd330-native-emu}
C=$NATIVE_DIR/src/rcd330-fw/build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW
LOCK=/tmp/rcd330-emu.lock
MON=/tmp/mon.sock
CMDSOCK=/tmp/rcd330-cmd.sock
STICK_NEVER=1005:b113
CARDKB=${DESK_CARDKB:-8192}

DRY=0; NODONGLE=0; SSHKEY=1; AIRPLAY=; FIXTURE=; HAPDBG=0; APSEC=; PKGARG=
while [ $# -gt 0 ]; do
    case "$1" in
    --dry-run) DRY=1 ;;
    --no-dongle) NODONGLE=1 ;;
    --no-ssh-key) SSHKEY=0 ;;
    --airplay) AIRPLAY=${2:-}; shift
        case "$AIRPLAY" in carplay|carplay-hk|carplay-old|appletv) ;; *) echo "--airplay: carplay, carplay-hk, carplay-old or appletv" >&2; exit 1 ;; esac ;;
    --fixture) FIXTURE=${2:-}; shift ;;
    --hostapd-debug) HAPDBG=1 ;;
    --ap) APSEC=${2:-}; shift
        case "$APSEC" in open) ;; *) echo "--ap: only open" >&2; exit 1 ;; esac ;;
    --package) PKGARG=${2:-}; shift; [ -f "$PKGARG" ] || { echo "--package: no file $PKGARG" >&2; exit 1; } ;;
    -h|--help) sed -n 2,33p "$0"; exit 0 ;;
    *) echo "unknown option $1 (--help)" >&2; exit 1 ;;
    esac
    shift
done
[ -z "$FIXTURE" ] || [ "$DRY" = 1 ] || { echo "--fixture only with --dry-run" >&2; exit 1; }

PKG=$ROOT/flash/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
[ -f "$PKG" ] || PKG=$ROOT/build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
if [ -n "$PKGARG" ]; then
    PKG=$(cd "$(dirname "$PKGARG")" && pwd)/$(basename "$PKGARG")
    case "$(basename "$PKG")" in std_plus_pss-6.5inch_*_WCPFULL.tar) ;; *) echo "--package: a WCPFULL tar (std_plus_pss-6.5inch_..._WCPFULL.tar)" >&2; exit 1 ;; esac
fi
[ -f "$PKG" ] || { echo "no WCPFULL package (flash/ or build/packages/): scripts/build/build-all.sh" >&2; exit 1; }
echo "package: $(basename "$PKG") sha256 $(shasum -a 256 "$PKG" | cut -c1-16)..."

# ---- 1. the dongle
DONGLE=
if [ "$NODONGLE" = 1 ]; then
    echo "--no-dongle: no USB device is passed to the radio"
else
    echo "USB devices of this Mac:"
    set +e
    if [ -n "$FIXTURE" ]; then OUT=$(python3 -I "$HERE/usb.py" "$PKG" --fixture "$FIXTURE"); RC=$?
    else OUT=$(python3 -I "$HERE/usb.py" "$PKG"); RC=$?; fi
    set -e
    echo "$OUT"
    LAST=$(printf '%s\n' "$OUT" | tail -1)
    case "$RC:$LAST" in
    "0:PASS "*) DONGLE=${LAST#PASS } ;;
    2:NONE) echo "no dongle found: plug it into the Mac and run this again (or --no-dongle to test the kit)" >&2; exit 2 ;;
    *) echo "refused: ${LAST#REFUSE }" >&2; exit 3 ;;
    esac
fi
# The one place where a device is handed to QEMU; checked once more right here.
USBARGS=()
if [ -n "$DONGLE" ]; then
    [[ "$DONGLE" =~ ^[0-9a-f]{4}:[0-9a-f]{4}$ ]] || { echo "internal: bad device id '$DONGLE'" >&2; exit 1; }
    [ "$DONGLE" != "$STICK_NEVER" ] || { echo "internal: refusing $STICK_NEVER" >&2; exit 1; }
    python3 -I - "$PKG" "$DONGLE" <<'EOF' || { echo "internal: $DONGLE is not on the driver's list" >&2; exit 1; }
import io, lzma, re, sys, tarfile
# the driver is inside the package's wcp/programs.tar.xz (the archive run.sh unpacks into RAM)
ko = tarfile.open(fileobj=io.BytesIO(lzma.decompress(tarfile.open(sys.argv[1]).extractfile('wcp/programs.tar.xz').read()))).extractfile('8821cu.ko').read()
v, p = sys.argv[2].upper().split(':')
sys.exit(0 if re.search(rb'alias=usb:v' + v.encode() + rb'p' + p.encode() + rb'd', ko) else 1)
EOF
    USBARGS=(--usb-host "$DONGLE")
fi

OUTDIR=$ROOT/build/desk-test/$(date +%Y-%m-%d_%H%M%S)
BOOTCMD=(env RCD330_MEM=1536 "$ROOT/scripts/emulator/native-console/boot.sh" --cmd-sock "$CMDSOCK" ${USBARGS[@]+"${USBARGS[@]}"})
if [ "$DRY" = 1 ]; then
    echo "dry run: would pass ${DONGLE:-no device}; boot: ${BOOTCMD[*]}"
    echo "dry run: logs would go to $OUTDIR"
    pgrep qemu-system- >/dev/null && echo "dry run: note: a qemu-system-* is running now; a real run would refuse"
    [ -e "$LOCK" ] && echo "dry run: note: $LOCK exists ($(cat "$LOCK/owner" 2>/dev/null)); a real run would refuse"
    exit 0
fi

# ---- 2. one emulator at a time
if pgrep qemu-system- >/dev/null; then echo "a qemu-system-* is already running; stop it first" >&2; exit 1; fi
if ! mkdir "$LOCK" 2>/dev/null; then
    echo "emulator lock $LOCK is taken: $(cat "$LOCK/owner" 2>/dev/null || echo '(no owner file)')" >&2
    echo "if nothing is running any more: rm -r $LOCK" >&2; exit 1
fi
echo "desk-kit pid $$ $(date '+%Y-%m-%d %H:%M:%S')" > "$LOCK/owner"
BOOTPID=; ROOTFS_SAVED=; VIP_SAVED=; LAYERED=0
release_lock() { grep -q "^desk-kit pid $$ " "$LOCK/owner" 2>/dev/null && rm -rf "$LOCK"; return 0; }
restore() {
    if [ "$LAYERED" = 1 ]; then
        if [ "$ROOTFS_SAVED" = base ]; then cp "$C/rootfs.base.cpio.gz" "$C/rootfs.cpio.gz.tmp" && mv "$C/rootfs.cpio.gz.tmp" "$C/rootfs.cpio.gz"
        elif [ -n "$ROOTFS_SAVED" ]; then mv "$ROOTFS_SAVED" "$C/rootfs.cpio.gz"; fi
        touch "$C/rootfs.cpio.gz"
        echo "native emulator root file system put back ($([ "$ROOTFS_SAVED" = base ] && echo plain || echo as before))"
    fi
    [ -z "$VIP_SAVED" ] || mv "$VIP_SAVED" "$C/vip_dflash.bin"
    rm -rf "$C/desk-card"
    rm -f "$C/desk-state-try.tar"
}
stop_qemu() {
    [ -n "$BOOTPID" ] || return 0
    if kill -0 "$BOOTPID" 2>/dev/null; then
        echo "stopping the emulator ..."
        mkdir -p "$OUTDIR"   # what QEMU itself saw of the USB device (did it claim the dongle?)
        (printf 'info usb\ninfo usbhost\n'; sleep 1) | nc -U "$MON" > "$OUTDIR/qemu-usb.txt" 2>&1 || true
        printf 'quit\n' | nc -U "$MON" >/dev/null 2>&1 || true
        n=0; while kill -0 "$BOOTPID" 2>/dev/null && [ "$n" -lt 40 ]; do sleep 0.5; n=$((n+1)); done
        if kill -0 "$BOOTPID" 2>/dev/null; then kill -TERM -- "-$BOOTPID" 2>/dev/null || true; sleep 2; fi
    fi
    wait "$BOOTPID" 2>/dev/null || true
    BOOTPID=
    mkdir -p "$OUTDIR"
    cp "$NATIVE_DIR/run/console.log" "$OUTDIR/console.log" 2>/dev/null || true
}
dongle_back() {
    [ -n "$DONGLE" ] || return 0
    n=0
    while [ "$n" -lt 15 ]; do
        if python3 -I "$HERE/usb.py" "$PKG" 2>/dev/null | grep -qx "PASS $DONGLE"; then
            echo "dongle $DONGLE is back with macOS"; return 0
        fi
        sleep 1; n=$((n+1))
    done
    echo "dongle $DONGLE is not listed by macOS again yet: unplug it and plug it in again"
}
cleanup() {
    trap - EXIT INT TERM
    stop_qemu
    pgrep qemu-system- >/dev/null && echo "warning: a qemu-system-* still runs (not touched)"
    restore
    release_lock
    dongle_back
    [ ! -d "$OUTDIR" ] || echo "logs: $OUTDIR"
}
trap cleanup EXIT
trap 'exit 130' TERM

# ---- 3. emulator, state, card
[ -x "$NATIVE_DIR/src/rcd330-fw/qemu/build/qemu-system-arm" ] || { echo "native emulator not built: scripts/emulator/build-native-emulator.sh" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker is not running (the test layer is built in the rcd330-build image): start Docker Desktop" >&2; exit 1; }
# The installed state: WCPFULL's files as the radio's own updater left them in a native update test (made once with
# test/full-emulator/update-test/make_state.py from that run's console log; kept in build/desk-test/desk-state.tar,
# copied into the native cache when it is missing there, e.g. after the cache was staged again). Checked below.
ST=$C/desk-state.tar
[ -f "$ST" ] || [ ! -f "$ROOT/build/desk-test/desk-state.tar" ] || cp "$ROOT/build/desk-test/desk-state.tar" "$ST"
[ -f "$ST" ] || { echo "no $ST: see docs/car/WCPFULL-STEPS.md \"Desk test\" (made once from a native WCPFULL install)" >&2; exit 1; }
STNAME=desk-state.tar
if [ -n "$PKGARG" ]; then
    # Scratch state for another build: desk-state.tar with every /opt/wcp file the package carries replaced by the
    # package's (the installer copies wcp/ to /opt/wcp unchanged; launch.sh lines and state/ stay as installed).
    python3 -I - "$PKG" "$ST" "$C/desk-state-try.tar" <<'EOF' || { echo "--package: could not make the scratch state" >&2; exit 1; }
import io, sys, tarfile
p, s = tarfile.open(sys.argv[1]), tarfile.open(sys.argv[2])
new = {'opt/' + m.name: p.extractfile(m).read() for m in p.getmembers() if m.isfile() and m.name.startswith('wcp/')}
seen = set()
with tarfile.open(sys.argv[3], 'w') as o:
    for m in s.getmembers():
        n = m.name.lstrip('./')
        if m.isfile() and n in new:
            m.size = len(new[n]); o.addfile(m, io.BytesIO(new[n])); seen.add(n)
        else:
            o.addfile(m, s.extractfile(m) if m.isfile() else None)
missing = sorted(set(new) - seen)
if missing:
    print('package has files the installed state lacks (layout changed: make the state from a real install):', missing[:5]); sys.exit(1)
print(f'scratch state: {len(seen)} /opt/wcp files taken from {sys.argv[1].rsplit("/", 1)[-1]}')
EOF
    ST=$C/desk-state-try.tar; STNAME=desk-state-try.tar
fi
python3 -I - "$PKG" "$ST" <<'EOF' || { echo "desk-state.tar does not hold this WCPFULL's files: make it again (docs/car/WCPFULL-STEPS.md \"Desk test\")" >&2; exit 1; }
import sys, tarfile
p, s = tarfile.open(sys.argv[1]), tarfile.open(sys.argv[2])
want = {'opt/' + m.name: p.extractfile(m).read() for m in p.getmembers() if m.isfile() and m.name.startswith('wcp/')}
have = {m.name.lstrip('./'): m for m in s.getmembers() if m.isfile()}
bad = [n for n, d in want.items() if n not in have or s.extractfile(have[n]).read() != d]
launch = s.extractfile(have['opt/launch.sh']).read() if 'opt/launch.sh' in have else b''
if bad or b'/opt/wcp/' not in launch:
    print('state differs from the package:', bad[:5], 'launch.sh lines of ours:', b'/opt/wcp/' in launch); sys.exit(1)
print(f'state checked: {len(want)} files of /opt/wcp equal to the package, launch.sh has our lines')
EOF

rm -rf "$C/desk-card"; mkdir -p "$C/desk-card"
echo desk > "$C/desk-card/wcp-test.armed"            # shorter than 8: the radio makes a random Wi-Fi password
: > "$C/desk-card/wcp-listen"                         # the listen test (the plug-in cannot be bound here anyway)
[ -z "$AIRPLAY" ] || echo "$AIRPLAY" > "$C/desk-card/wcp-airplay.txt"
[ "$HAPDBG" = 0 ] || : > "$C/desk-card/wcp-hostapd-debug"
[ -z "$APSEC" ] || echo "$APSEC" > "$C/desk-card/wcp-ap.txt"
if [ "$SSHKEY" = 1 ]; then
    for k in "$HOME"/.ssh/*.pub; do
        [ -f "$k" ] || continue
        grep -E '^(ssh-ed25519 AAAAC3NzaC1lZDI1NTE5|ecdsa-sha2-nistp(256|384|521) AAAAE2VjZHNh|ssh-rsa AAAAB3NzaC1y)[A-Za-z0-9+/=]* ?[A-Za-z0-9@._:-]*$' "$k" \
            >> "$C/desk-card/wcp-ssh-key.pub" || true
    done
    if [ -s "$C/desk-card/wcp-ssh-key.pub" ]; then echo "SSH: $(grep -c '' "$C/desk-card/wcp-ssh-key.pub") public key(s) from ~/.ssh on the card"
    else rm -f "$C/desk-card/wcp-ssh-key.pub"; echo "SSH: no usable ~/.ssh/*.pub key, no SSH"; fi
fi
echo "card:$(for f in "$C"/desk-card/*; do printf ' %s' "${f##*/}"; done)"

if cmp -s "$C/rootfs.cpio.gz" "$C/rootfs.base.cpio.gz"; then ROOTFS_SAVED=base
else ROOTFS_SAVED=$C/rootfs.cpio.gz.desk-before; cp -p "$C/rootfs.cpio.gz" "$ROOTFS_SAVED"; fi
[ ! -f "$C/vip_dflash.bin" ] || { VIP_SAVED=$C/vip_dflash.bin.desk-before; cp -p "$C/vip_dflash.bin" "$VIP_SAVED"; }
LAYERED=1
echo "building the test layer (Docker, about a minute) ..."
UT_STATE=$STNAME UT_CARDTEST=2 UT_CARDDIR=/native-cache/desk-card UT_CARDKB=$CARDKB \
    "$ROOT/test/full-emulator/update-test/emu.sh" layer installed --native > /tmp/desk-test-layer.$$.log 2>&1 \
    || { cat /tmp/desk-test-layer.$$.log >&2; rm -f /tmp/desk-test-layer.$$.log; exit 1; }
grep -E '^(card from|gonefix|layer:)' /tmp/desk-test-layer.$$.log || true
rm -f /tmp/desk-test-layer.$$.log

# ---- 4. boot (own process group: a Ctrl-C here reaches only this script and the progress view, so the logs can be
# copied before the emulator is stopped) and watch
mkdir -p "$OUTDIR"
pgrep qemu-system- >/dev/null && { echo "a qemu-system-* started meanwhile; stopping" >&2; exit 1; }
set -m
"${BOOTCMD[@]}" > "$OUTDIR/boot.out" 2>&1 < /dev/null &
BOOTPID=$!
set +m
echo "emulator started (screen: VNC 127.0.0.1:5900); dongle: ${DONGLE:-none}"
trap 'echo " (Ctrl-C: copying the logs, then stopping)"' INT
python3 -I "$HERE/monitor.py" "$OUTDIR" --sock "$CMDSOCK" ${DONGLE:+--dongle "$DONGLE"} || true
trap 'exit 130' INT
exit 0
