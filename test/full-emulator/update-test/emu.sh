#!/bin/bash
# EMULATOR ONLY. Update tests with the radio's own updater. Nothing here goes into an update package.
#
# Docker (inside the build container): a second, separate emulated radio, so the normal one (scripts/emulator/run-emulator.sh)
# is never touched: its own firmware name (..._T), so its own cache folder, initramfs and VIP flash file.
#
#   emu.sh prepare                 build the test radio's file system (once, a few minutes)
#   emu.sh layer none              boot it as stock
#   emu.sh layer label             stock, but /pss1/stdplus.ini says CUSTM_PQ/MQB=5614-WCP (name check)
#   emu.sh layer flash <pkg.tar> [state.tar]
#                                  boot into the radio's own update mode with <pkg.tar> on a USB stick,
#                                  optionally starting from the files in state.tar (made by 'state')
#   emu.sh layer installed <state.tar>   normal boot starting from the files in state.tar (after an install)
#   emu.sh layer probe <pkg.tar>   normal boot with <pkg.tar> on a USB stick: persistence markers, /sysupdate watch
#   emu.sh state <pkg.tar> < log   from the console log of a flash run (docker logs), make the state the
#                                  radio was left in: build/update-test-state/state.tar
#   emu.sh run                     start it (monitor /tmp/mon.sock, QMP /tmp/qmp.sock, VIP port 4444);
#                                  guest RAM RCD330_MEM, default 1536 MiB (512 is too little, see README)
#
# Native Mac emulator (run on the Mac; README "Native"): the normal native radio (there is only one), layers are
# built in the rcd330-build container and stacked on the native rootfs.base.cpio.gz (../native.sh):
#   emu.sh layer flash|probe <pkg name> --native    package from the volume's build/packages; the USB stick (FAT32,
#                                  only that .tar) is written to <native cache>/update-stick.img, start with emu.sh run
#   emu.sh layer flash <pkg name> --state --native  starting from <native cache>/update-state.tar (probe too)
#   UT_OPTFS=<MiB> emu.sh layer flash ... --native  /opt on a tmpfs of its own, sized its use + <MiB> (pre.sh): the
#                                  emulator's RAM root reports no free space, WCPFULL's after-script needs a real number
#   emu.sh layer installed --native                 normal boot from <native cache>/update-state.tar
#   emu.sh layer none --native     plain native rootfs
#   emu.sh state <pkg name> [console.log] --native  state from the native console log -> <native cache>/update-state.tar
#   emu.sh state <pkg name> [console.log] --state --native   the same, added to the state that flash started from
#                                  (a second package on top of the first; removed files are left out)
#   UT_WCPUI=1 emu.sh layer installed --native      normal boot, plus what the emulator needs to show the Phones
#                                  button (WCPPHONES in the state): the GL stand-in's extras through
#                                  /etc/ld.so.preload and a stand-in back end (/test/uisock-standin, started by rcS).
#                                  The add-on itself is loaded only by the installed launch.sh line.
#   UT_CARDTEST=1 emu.sh layer installed --native   normal boot with a stand-in SD card holding wcp-test (RAM disk
#                                  named /dev/mmcblk0p1) and a reboot that only reports (CARDTEST lines): the first
#                                  boot of a wireless card test, up to its restart.
#   UT_CARDTEST=2 emu.sh layer installed --native   the same for the test boot (boot 2): card with wcp-test.armed,
#                                  wcp-ssh-key.pub, wcp-standby.txt (UT_STANDBY s), and the one-boot marker in
#                                  /opt/wcp/state (watch build, 16 Dec 2026; UT_HISTORY=<file>: boot 1's history.txt).
#   UT_CARDTEST=1 UT_CARDEMPTY=1 ...  boot 1 with a card that holds no trigger (put wcp-test there later, e.g. over
#                                  boot.sh --cmd-sock: the watcher finds it within 10 s at any uptime)
#   UT_CARDTEST=2 UT_CARDDIR=/native-cache/<dir> ...  boot 2 with exactly the card files in that folder of the native
#                                  cache (scripts/desk-test.sh); UT_CARDKB=<KiB> card size (default 2048);
#                                  UT_STATE=<file> another state file of the native cache than update-state.tar
#                                  UT_CARDMOUNT=shim: our RAM disk's mount is left to the emulator's shim (not mounted)
#   emu.sh run [--stick] --native  RCD330_MEM=1536 scripts/emulator/native-console/boot.sh [--usb <native cache>/update-stick.img]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HERE=$ROOT/test/full-emulator/update-test
B=$ROOT/build
E=$B/emulator/rcd330-fw
ID=std_plus_pss-6.5inch_5614_VW_PQ_ROW_T
O=$B/update-test

ARGS=; STATEFLAG=0; STICK=0
for a in "$@"; do
    case "$a" in --native) NATIVE=1 ;; --state) STATEFLAG=1 ;; --stick) STICK=1 ;; *) ARGS="$ARGS $a" ;; esac
done
set -- $ARGS
. "$ROOT/test/full-emulator/native.sh"
if [ "${NATIVE:-0}" = 1 ] && [ -z "${NATIVE_CACHE:-}" ]; then   # Mac side
    PK=$ROOT/build/packages   # the Mac's copies (same files as the volume's; only read)
    case "${1:-} ${2:-}" in
    "layer none") native_none ;;
    "layer flash"|"layer probe")
        N=$(basename "${3:?package name, e.g. std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar}")
        S=; [ "$STATEFLAG" = 0 ] || S=/native-cache/update-state.tar
        native_in_docker test/full-emulator/update-test/emu.sh layer "$2" "/work/build/packages/$N" $S ;;
    "layer installed")
        # UT_STATE=<file name in the native cache>: another state than update-state.tar (the desk kit's desk-state.tar)
        ST=${UT_STATE:-update-state.tar}
        case "$ST" in ''|*/*|*[!A-Za-z0-9._-]*) echo "UT_STATE: a file name in $NATIVE_HOST_CACHE" >&2; exit 1 ;; esac
        [ -f "$NATIVE_HOST_CACHE/$ST" ] || { echo "no $NATIVE_HOST_CACHE/$ST" >&2; exit 1; }
        native_in_docker test/full-emulator/update-test/emu.sh layer installed "/native-cache/$ST" ;;
    "state "*)
        N=$(basename "${2:?package name}")
        if [ "$STATEFLAG" = 1 ]; then
            cp "$NATIVE_HOST_CACHE/update-state.tar" "$NATIVE_HOST_CACHE/update-state.before.tar"
            python3 -I "$HERE/make_state.py" "$PK/$N" "$NATIVE_HOST_CACHE/update-state.tar" "$NATIVE_HOST_CACHE/update-state.before.tar" < "${3:-$NATIVE_DIR/run/console.log}"
        else python3 -I "$HERE/make_state.py" "$PK/$N" "$NATIVE_HOST_CACHE/update-state.tar" < "${3:-$NATIVE_DIR/run/console.log}"; fi ;;
    "run "*)
        U=; [ "$STICK" = 0 ] || U="--usb $NATIVE_HOST_CACHE/update-stick.img"
        RCD330_MEM=${RCD330_MEM:-1536} exec "$ROOT/scripts/emulator/native-console/boot.sh" $U ;;
    *) sed -n 2,30p "$0"; exit 1 ;;
    esac
    exit 0
fi
if [ -n "${NATIVE_CACHE:-}" ]; then ID=std_plus_pss-6.5inch_5614_VW_PQ_ROW; fi   # native: the normal radio's stage
C=$E/build/cache/$ID
cd "$E"

stick() {   # <pkg.tar> <image>: FAT image holding only that package
    rm -f "$2"
    # 64 MiB, or the package's size plus 48 MiB for a whole update (WCPFULL, about 222 MB)
    k=$(( $(stat -c %s "$1") / 1024 + 49152 )); [ $k -ge 65536 ] || k=65536
    if [ -n "${NATIVE_CACHE:-}" ]; then mkfs.vfat -F 32 -n WCPTEST -C "$2" $k >/dev/null   # FAT32, no partition table
    else mkfs.vfat -C "$2" $k >/dev/null; fi
    mcopy -i "$2" "$1" "::/$(basename "$1")"
    echo "stick $(basename "$2"): $(mdir -i "$2" -b ::/ | tr '\n' ' ') sha256 $(sha256sum "$1" | cut -c1-16)"
}
testfiles() {   # common to the layers: busybox, the stock files to compare with
    mkdir -p "$O/layer/opt/dbg" "$O/layer/test/orig"
    install -m 755 "$B/busybox-full-emulator/busybox" "$O/layer/opt/dbg/busybox"
    cp "$C/stage/opt/launch.sh" "$O/layer/test/orig/launch.sh"
    cp "$C/stage/opt/stdplus.ini" "$O/layer/test/orig/opt-stdplus.ini"
    cp "$C/stage/pss1/stdplus.ini" "$O/layer/test/orig/pss1-stdplus.ini"
}
pathfix() {   # rcS: /test/bin first in PATH, holding busybox commands the emulator lacks or gets wrong (emulator only):
              # - cp: the firmware's /usr/bin/cp is an lsusb binary, and the emulator's init has /usr/bin before /bin
              #   (on the radio cp is inferred to be busybox's);
              # - find, xargs, awk, free: missing from the emulator's own small /bin/busybox (the update file carries no
              #   /bin; the radio's busybox is not known here). The updater's package search runs "find ... | xargs"
              #   ("sh: find: not found" and "Error: No data available" without them, 14 Dec 2026); clear-cache.sh
              #   uses awk and free.
    mkdir -p "$O/layer/etc/rc.d" "$O/layer/test/bin"
    for c in cp find xargs awk free; do ln -sf /opt/dbg/busybox "$O/layer/test/bin/$c"; done
    [ -f "$O/layer/etc/rc.d/rcS" ] || cp "$C/stage/etc/rc.d/rcS" "$O/layer/etc/rc.d/rcS"
    sed -i '2i export PATH=/test/bin:$PATH   # emulator test layer (update-test/emu.sh pathfix)' "$O/layer/etc/rc.d/rcS"
}
gonefix() {   # a state from a whole update (WCPFULL, stock): the files the guest removed (make_state.py writes them to
              # test/gone.list) are removed again, right before rcS's own check that copies /opt/stdplus.ini, /opt/config
              # and /opt/hmi_autotest.ini to /pss1 when /pss1/stdplus.ini is missing (an overlay cannot remove a file).
              # The updater deletes /pss1/stdplus.ini when its item list holds "opt", so this is what the radio's next
              # start sees. rcS's copy also overwrites /pss1/config/sysupdate.conf, so the updater log switch goes into
              # /opt/config too (emulator only).
    [ -s "$O/layer/test/gone.list" ] || return 0
    sed -i 's|^flag=`grep "FLAG_UPDATE" /sysupdate/flag.ini`$|while read f; do rm -f "/$f"; done < /test/gone.list   # emulator test layer (update-test/emu.sh gonefix)\n&|' "$O/layer/etc/rc.d/rcS"
    grep -q 'gonefix' "$O/layer/etc/rc.d/rcS" || { echo "rcS: update check line not found" >&2; exit 1; }
    if [ -f "$O/layer/pss1/config/sysupdate.conf" ]; then
        mkdir -p "$O/layer/opt/config"; cp "$O/layer/pss1/config/sysupdate.conf" "$O/layer/opt/config/sysupdate.conf"
    fi
    echo "gonefix: $(tr '\n' ' ' < "$O/layer/test/gone.list")"
}

case "${1:-}" in
prepare)
    ln -sf "$(readlink original-fw/std_plus_pss-6.5inch_5614_VW_PQ_ROW.tar)" "original-fw/$ID.tar"
    BUSYBOX_BIN="$B/busybox-full-emulator/busybox" ./tools/build_rootfs.sh --fw "original-fw/$ID.tar" >/dev/null
    cp "$C/rootfs.cpio.gz" "$C/rootfs.base.cpio.gz"
    echo "prepared $C" ;;
layer)
    [ -f "$C/rootfs.base.cpio.gz" ] || { echo "run: emu.sh prepare" >&2; exit 1; }
    rm -rf "$O" && mkdir -p "$O/layer"
    case "${2:-}" in
    none) [ -z "${NATIVE_CACHE:-}" ] || { echo "layer none --native runs on the Mac" >&2; exit 1; }
        cp "$C/rootfs.base.cpio.gz" "$C/rootfs.cpio.gz"; touch "$C/rootfs.cpio.gz"; echo "layer: none"; exit 0 ;;
    label)
        mkdir -p "$O/layer/pss1"
        sed -e 's/^CUSTM_PQ=5614\(\r\{0,1\}\)$/CUSTM_PQ=5614-WCP\1/' -e 's/^CUSTM_MQB=5614\(\r\{0,1\}\)$/CUSTM_MQB=5614-WCP\1/' \
            "$C/stage/pss1/stdplus.ini" > "$O/layer/pss1/stdplus.ini"
        [ "$(diff "$C/stage/pss1/stdplus.ini" "$O/layer/pss1/stdplus.ini" | grep -c '^>')" = 2 ] ;;
    flash)
        P=${3:?package .tar}
        N=$(basename "$P")
        mkdir -p "$O/layer/sysupdate" "$O/layer/etc/rc.d" "$O/layer/bin" "$O/layer/sbin" "$O/layer/pss1/config" "$O/layer/test"
        [ -z "${4:-}" ] || tar -xf "$4" -C "$O/layer"
        testfiles
        # UT_OPTFS=<MiB>: /opt on a tmpfs of its own, its used size + this headroom (pre.sh), so df gives real numbers
        [ -z "${UT_OPTFS:-}" ] || { case "$UT_OPTFS" in *[!0-9]*) echo "UT_OPTFS: MiB" >&2; exit 1 ;; esac
                                     echo $((UT_OPTFS * 1024)) > "$O/layer/test/optfs.kb"; echo "UT_OPTFS: $UT_OPTFS MiB headroom"; }
        cp "$HERE/flag.ini" "$O/layer/sysupdate/flag.ini"
        sed "s|^PACK_NAME=.*|PACK_NAME=$N|" "$HERE/update_info.ini" > "$O/layer/sysupdate/update_info.ini"
        if [ -n "${NATIVE_CACHE:-}" ]; then
            # what the radio's normal mode wrote before its reboot (seen natively, 14 Dec 2026, Setup > Software update >
            # package > Continue > Next): 144 bytes, LF line ends, no [CODING]; BT/BAP versions of this emulated radio
            printf '[Package]\nCURRENT_LANG=0\nPACK_NAME=%s\nPACK_STATUS=NEW\n[Version]\nBT_VER=C210\nBAP_VER=V2.25.337.12\n' "$N" \
                > "$O/layer/sysupdate/update_info.ini"
        fi
        if [ -n "${NATIVE_CACHE:-}" ]; then stick "$P" "$NATIVE_CACHE/update-stick.img"   # attached with --usb
        else stick "$P" "$O/usb.img"; cp "$O/usb.img" "$O/layer/usb.img"; fi              # loop device in the guest
        cp "$C/stage/etc/rc.d/rcS" "$O/layer/etc/rc.d/rcS"
        patch -s "$O/layer/etc/rc.d/rcS" "$HERE/rcS-update-test.diff"
        pathfix
        gonefix
        install -m 755 "$HERE/mount-wrapper.sh" "$O/layer/bin/mount"
        install -m 755 "$HERE/reboot-stub.sh" "$O/layer/sbin/reboot"
        install -m 755 "$HERE/watch.sh" "$O/layer/test/watch.sh"
        install -m 644 "$HERE/pre.sh" "$O/layer/test/pre.sh"
        sed 's/^ENABLE=0/ENABLE=1/' "$C/stage/pss1/config/sysupdate.conf" > "$O/layer/pss1/config/sysupdate.conf"   # updater log on the console
        [ -z "${4:-}" ] || [ ! -f "$O/layer/pss1/stdplus.ini" ] || [ -f "$O/layer/pss1/config/sysupdate.conf" ]
        python3 -I "$HERE/patch_sysupdate_for_emulator.py" "$C/stage/opt/sysupdate" "$O/layer/opt/sysupdate"
        chmod 755 "$O/layer/opt/sysupdate" ;;
    installed)
        S=${3:?state.tar}
        mkdir -p "$O/layer/pss1/config"
        tar -xf "$S" -C "$O/layer"
        testfiles
        pathfix
        gonefix
        if [ "${UT_WCPUI:-0}" = 1 ]; then   # emulator-only helpers for the Phones button, outside the package's folders
            [ -f "$O/layer/opt/wcpui/libwcpui.so" ] || { echo "UT_WCPUI: the state has no /opt/wcpui" >&2; exit 1; }
            mkdir -p "$O/layer/opt/lib" "$O/layer/etc"
            arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -shared -fPIC -nostdlib -Wl,-s \
                -o "$O/layer/opt/lib/libwcpui_emu_gl.so" "$ROOT/test/full-emulator/phones-poc/gl_extras.c" "$B/fwlib/lib/libdl.so.2" "$B/fwlib/lib/libc.so.6"
            echo /opt/lib/libwcpui_emu_gl.so > "$O/layer/etc/ld.so.preload"
            install -m 755 "$B/wcpui/test/uisock-standin" "$O/layer/test/uisock-standin"
            sed -i 's|^\t\t\./launch\.sh$|\t\t/test/uisock-standin \&\n\t\t./launch.sh|' "$O/layer/etc/rc.d/rcS"
            grep -q '/test/uisock-standin' "$O/layer/etc/rc.d/rcS" || { echo "rcS: launch.sh line not found" >&2; exit 1; }
        fi
        if [ "${UT_CARDTEST:-0}" = 1 ] || [ "${UT_CARDTEST:-0}" = 2 ]; then   # emulator-only stand-ins for a wireless card test: a card, and reboot
            # UT_CARDKB: card size in KiB (default 2048; the RAM disk it is copied to must be at least as big)
            case "${UT_CARDKB:-2048}" in *[!0-9]*|'') echo "UT_CARDKB: KiB" >&2; exit 1 ;; esac
            mkfs.vfat -C "$O/layer/test/card.img" "${UT_CARDKB:-2048}" >/dev/null
            if [ "$UT_CARDTEST" = 2 ] && [ -n "${UT_CARDDIR:-}" ]; then
                # boot 2 with a card made elsewhere (scripts/desk-test.sh): exactly the files in UT_CARDDIR, nothing
                # of the default test card (no fixed password line, no test key), plus the one-boot marker
                [ -f "$UT_CARDDIR/wcp-test.armed" ] || { echo "UT_CARDDIR: no wcp-test.armed in $UT_CARDDIR" >&2; exit 1; }
                for f in "$UT_CARDDIR"/*; do mcopy -i "$O/layer/test/card.img" "$f" ::/; done
                mkdir -p "$O/layer/opt/wcp/state"; echo "emulator-previous-boot" > "$O/layer/opt/wcp/state/bind-next-boot"
                echo "card from $UT_CARDDIR: $(mdir -i "$O/layer/test/card.img" -b ::/ | tr '\n' ' ')"
            elif [ "$UT_CARDTEST" = 1 ] && [ "${UT_CARDEMPTY:-0}" = 1 ]; then   # boot 1, card without a trigger (put
                echo "emulator card, no trigger" > "$O/readme.txt"; mcopy -i "$O/layer/test/card.img" "$O/readme.txt" ::/   # one later, by hand)
            elif [ "$UT_CARDTEST" = 1 ]; then   # boot 1: wcp-test
                echo "emulator card test" > "$O/wcp-test"; mcopy -i "$O/layer/test/card.img" "$O/wcp-test" ::/wcp-test
            else   # boot 2 (the test boot): what boot 1 leaves (wcp-test.armed, the marker with another boot's id), plus
                   # an SSH key (a test-only public key) and a short standby grace time (UT_STANDBY s, default 20)
                echo "emulatortest1" > "$O/wcp-test.armed"
                echo "${UT_STANDBY:-20}" > "$O/wcp-standby.txt"
                echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAjY+kEWfS6uAR3sBJKIXGkX5ZNIvEzngqc4sJm//rFG emulator-test" > "$O/wcp-ssh-key.pub"
                mcopy -i "$O/layer/test/card.img" "$O/wcp-test.armed" "$O/wcp-standby.txt" "$O/wcp-ssh-key.pub" ::/
                mkdir -p "$O/layer/opt/wcp/state"; echo "emulator-previous-boot" > "$O/layer/opt/wcp/state/bind-next-boot"
            fi
            # boot 2 carries boot 1's history (UT_HISTORY=<file>: run.sh's history.txt as boot 1 left it)
            [ "$UT_CARDTEST" != 2 ] || [ -z "${UT_HISTORY:-}" ] || install -m 644 "$UT_HISTORY" "$O/layer/opt/wcp/state/history.txt"
            install -m 755 "$HERE/cardtest-card.sh" "$O/layer/test/card.sh"
            # The emulator's own /bin/mount (a shim of upstream's init) silently ignores every mount under /tmp (exit
            # 0, nothing mounted). The wireless scripts mount their RAM disk at /tmp/wcp and, rightly, run nothing
            # when it is not in /proc/mounts (seen natively, 15 Dec 2026: trigger -> wcp-test.failed). For the card
            # test only that one mount is passed to the real mount; everything else goes to the shim as before.
            # UT_CARDMOUNT=shim: leave the shim as it is (our RAM disk is then never mounted: the failure path of
            # the card test, as on a radio whose mount does nothing)
            [ -f "$C/stage/bin/mount" ] && head -n 1 "$C/stage/bin/mount" | grep -q '^#!/bin/sh' || { echo "no shell shim at $C/stage/bin/mount" >&2; exit 1; }
            mkdir -p "$O/layer/bin"
            [ "${UT_CARDMOUNT:-}" = shim ] || { printf '#!/bin/sh\n# EMULATOR ONLY (emu.sh UT_CARDTEST): the RAM disk of the wireless card test is really mounted\n'
              printf 'case " $* " in *" -t tmpfs "*" /tmp/wcp ") exec /bin/busybox mount "$@" ;; esac\n'
              tail -n +2 "$C/stage/bin/mount"; } > "$O/layer/bin/mount"
            [ "${UT_CARDMOUNT:-}" = shim ] || chmod 755 "$O/layer/bin/mount"
            mkdir -p "$O/layer/sbin"
            install -m 755 "$HERE/cardtest-reboot.sh" "$O/layer/sbin/reboot"
            install -m 755 "$HERE/cardtest-reboot.sh" "$O/layer/test/bin/reboot"
            sed -i 's|^\t\t\./launch\.sh$|\t\t/test/card.sh\n\t\t./launch.sh|' "$O/layer/etc/rc.d/rcS"
            grep -q '/test/card.sh' "$O/layer/etc/rc.d/rcS" || { echo "rcS: launch.sh line not found" >&2; exit 1; }
        fi ;;
    probe)
        P=${3:?package .tar}
        [ -n "${NATIVE_CACHE:-}" ] || { echo "probe: native only (needs the --usb stick)" >&2; exit 1; }
        mkdir -p "$O/layer/test" "$O/layer/pss1/config"
        [ -z "${4:-}" ] || tar -xf "$4" -C "$O/layer"   # optional: starting from a state (--state)
        testfiles
        stick "$P" "$NATIVE_CACHE/update-stick.img"
        install -m 755 "$HERE/probe.sh" "$O/layer/test/probe.sh"
        pathfix
        gonefix
        # start the probe right before launch.sh (normal mode)
        sed -i 's|^\t\t\./launch\.sh$|\t\t/test/probe.sh \&\n\t\t./launch.sh|' "$O/layer/etc/rc.d/rcS"
        grep -q '/test/probe.sh' "$O/layer/etc/rc.d/rcS" || { echo "rcS: launch.sh line not found" >&2; exit 1; }
        sed 's/^ENABLE=0/ENABLE=1/' "$C/stage/pss1/config/sysupdate.conf" > "$O/layer/pss1/config/sysupdate.conf" ;;
    *) echo "layer none|label|flash <pkg> [state]|installed <state>|probe <pkg>" >&2; exit 1 ;;
    esac
    (cd "$O/layer" && find . | cpio -o -H newc 2>/dev/null | gzip -1) > "$O/layer.cpio.gz"
    if [ -n "${NATIVE_CACHE:-}" ]; then native_stack "$C/rootfs.base.cpio.gz" "$O/layer.cpio.gz"
    else cat "$C/rootfs.base.cpio.gz" "$O/layer.cpio.gz" > "$C/rootfs.cpio.gz"; touch "$C/rootfs.cpio.gz"; fi
    echo "layer: $2 ${3:-} ${4:-}" ;;
state)
    mkdir -p "$B/update-test-state"
    python3 -I "$HERE/make_state.py" "${2:?package .tar}" "$B/update-test-state/state.tar" ;;
run)
    rm -f /tmp/mon.sock /tmp/qmp.sock
    RCD330_MEM=${RCD330_MEM:-1536} RCD330_VNC=1 exec ./tools/run_rcd330.sh --fw "original-fw/$ID.tar" --headless --monitor /tmp/mon.sock --qmp /tmp/qmp.sock ;;
*) sed -n 2,30p "$0"; exit 1 ;;
esac
