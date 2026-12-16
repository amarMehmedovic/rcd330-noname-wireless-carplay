#!/bin/bash
# Emulator only. Adds files for the 5614 screen work to the emulator's initramfs as a second cpio
# layer (the kernel unpacks both), on top of the untouched rootfs.base.cpio.gz that
# scripts/emulator/build-emulator.sh keeps. Nothing here goes into an update package.
#
#   test/full-emulator/hmi-screen/apply.sh diag     # + hmi_diag.so (prints why hmi does not redraw; needs the
#                                                    # gitignored build/re/hmi-screen/hmi_diag_5614.h; a plain docker
#                                                    # run must mount that folder at /re-hmi-screen, --native does)
#   test/full-emulator/hmi-screen/apply.sh phones   # + libwcpui_poc.so (Phones button proof of concept)
#   test/full-emulator/hmi-screen/apply.sh redraw   # + libwcpui_redraw.so (Phones button step 1: redraw test; needs
#                                                    # the gitignored build/re/phones/redraw_test.h)
#   test/full-emulator/hmi-screen/apply.sh wcpui    # + the Phones add-on from build/wcpui (wcpui/build.sh first), loaded
#                                                    # as on the radio except for the launch.sh line (see the case below).
#       WCPUI_VARIANT=badhash|crash|nofont|nogpu   a test build of the add-on;  WCPUI_NOSOCK=1   no stand-in ui.sock;
#       WCPUI_SEED='attempt=start old-boot;start-fails=2'   files to put into /pss2/wcpui before the boot
#       WCPUI_P3=1   on top of the phase-3 layer (see the wcpui case below)
#       WCPUI_PHONES='none' or extra phone names for the stand-in (each one word)
#   test/full-emulator/hmi-screen/apply.sh label    # /pss1/stdplus.ini says 5614-WCPT (name test)
#   test/full-emulator/hmi-screen/apply.sh none     # back to the plain emulator rootfs
#
# Run inside the build container, after scripts/emulator/build-emulator.sh.
#
# Native Mac emulator (docs/dev/NATIVE-EMULATOR.md): run on the Mac with --native (or NATIVE=1), e.g.
#   test/full-emulator/hmi-screen/apply.sh none --native    # plain native rootfs (no Docker needed)
#   test/full-emulator/hmi-screen/apply.sh label --native   # built in the rcd330-build container, then stacked
#                                                           # on the native cache's rootfs.base.cpio.gz
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
ARGS=; for a in "$@"; do if [ "$a" = --native ]; then NATIVE=1; else ARGS="$ARGS $a"; fi; done
set -- $ARGS
. "$ROOT/test/full-emulator/native.sh"
if [ "${NATIVE:-0}" = 1 ] && [ -z "${NATIVE_CACHE:-}" ]; then   # Mac side (see ../native.sh)
    only_none=1; for what in "$@"; do [ "$what" = none ] || only_none=0; done
    if [ "$only_none" = 1 ]; then native_none; else native_in_docker test/full-emulator/hmi-screen/apply.sh "$@"; fi
    exit 0
fi
HERE=$ROOT/test/full-emulator/hmi-screen
B=$ROOT/build
C=$B/emulator/rcd330-fw/build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW
L=$B/fwlib/lib
O=$B/hmi-screen
[ -f "$C/rootfs.base.cpio.gz" ] || { echo "run scripts/emulator/build-emulator.sh first" >&2; exit 1; }
rm -rf "$O" && mkdir -p "$O/layer/opt/lib" "$O/layer/etc"

# The emulator's init sets LD_PRELOAD itself (/etc/profile is not read), so extra libraries go in
# /etc/ld.so.preload, which the radio's glibc loads into every program.
preload=
extra=
for what in "$@"; do
    case "$what" in
    diag)   # the hmi addresses live in the gitignored build/re/hmi-screen/hmi_diag_5614.h (kept out of the repository)
        RE=$ROOT/build/re/hmi-screen; [ -f "$RE/hmi_diag_5614.h" ] || RE=/re-hmi-screen   # container: mounted by ../native.sh
        [ -f "$RE/hmi_diag_5614.h" ] || { echo "missing build/re/hmi-screen/hmi_diag_5614.h (5614-only hmi addresses, kept out of the repository; in the container it is expected at /re-hmi-screen)" >&2; exit 1; }
        arm-linux-gnueabi-gcc-9 -O2 -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
            -I"$RE" -shared -fPIC -nostdlib -Wl,-s -o "$O/layer/opt/lib/libhmi_diag.so" "$HERE/hmi_diag.c" \
            "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libdl.so.2" "$L/libpthread.so.0" "$L/libc.so.6" -lgcc
        preload="$preload /opt/lib/libhmi_diag.so" ;;
    phones)   # proof of concept: Phones button on App-Connect (../phones-poc/wcpui_poc.c, docs/research/phones-button-research.md)
        arm-linux-gnueabi-gcc-9 -O2 -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
            -shared -fPIC -nostdlib -Wl,-s -o "$O/layer/opt/lib/libwcpui_poc.so" \
            "$ROOT/test/full-emulator/phones-poc/wcpui_poc.c" \
            "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libdl.so.2" "$L/libpthread.so.0" "$L/libc.so.6" "$L/librt.so.1" -lgcc
        preload="$preload /opt/lib/libwcpui_poc.so" ;;
    redraw)   # Phones button step 1: redraw test (../phones-poc/wcpui_redraw_test.c, docs/research/phones-button-research.md §8)
        RE=$ROOT/build/re/phones; [ -f "$RE/redraw_test.h" ] || RE=/re-phones   # --native: mounted by ../native.sh
        [ -f "$RE/redraw_test.h" ] || { echo "missing build/re/phones/redraw_test.h (5614-only numbers, kept out of the repository)" >&2; exit 1; }
        arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
            -I"$RE" -shared -fPIC -nostdlib -Wl,-s -o "$O/layer/opt/lib/libwcpui_redraw.so" \
            "$ROOT/test/full-emulator/phones-poc/wcpui_redraw_test.c" \
            "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libdl.so.2" "$L/libpthread.so.0" "$L/libc.so.6" "$L/librt.so.1" -lgcc
        preload="$preload /opt/lib/libwcpui_redraw.so" ;;
    wcpui)   # the Phones add-on (wcpui/, docs/research/phones-button-research.md §9). Emulator stand-ins for step 3's
             # launch.sh change: the stub is loaded through /etc/ld.so.preload (the emulator's init owns
             # LD_PRELOAD), and a copy of the stock launch.sh gets the marker line before pwr_agent (same
             # conditions as §7.5, but 600 s instead of 60 s: the emulator boots slowly), then check.sh and the
             # stand-in ui.sock in the background.
        W=$B/wcpui; [ -f "$W/libwcpui.so" ] || { echo "run wcpui/build.sh first" >&2; exit 1; }
        mkdir -p "$O/layer/opt/wcpui" "$O/layer/pss2/wcpui"
        cp "$W/libwcpui.so" "$W/check.sh" "$W/test/uisock-standin" "$O/layer/opt/wcpui/"
        cp "$W/${WCPUI_VARIANT:+test/}libwcpui-hmi${WCPUI_VARIANT:+-$WCPUI_VARIANT}.so" "$O/layer/opt/wcpui/libwcpui-hmi.so"
        : > "$O/layer/pss2/wcpui/enabled"
        echo "${WCPUI_SEED:-}" | tr ';' '\n' | while IFS== read -r k v; do [ -z "$k" ] || echo "$v" > "$O/layer/pss2/wcpui/$k"; done
        # WCPUI_P3=1: together with the phase-3 test kit (run `P3_PASSES=M emu3.sh layer lo --native` first): its
        # layer goes under ours and its launch.sh is the one that gets our lines. Also adds real-wcpd.sh, which
        # swaps the stand-in for the real wcpd (main mode, test transport in place of Bluetooth; three test phones).
        LS=$C/stage/opt/launch.sh
        if [ "${WCPUI_P3:-0}" = 1 ]; then
            P3L=$B/phase3; [ -f "$P3L/layer.cpio.gz" ] && [ -f "$P3L/layer/opt/phase3/wcpd" ] || { echo "no phase-3 layer with wcpd (P3_PASSES=M emu3.sh layer lo)" >&2; exit 1; }
            LS=$P3L/layer/opt/launch.sh; under=$P3L/layer.cpio.gz
            cat > "$O/layer/opt/wcpui/real-wcpd.sh" <<'REAL'
#!/bin/sh
# EMULATOR TEST ONLY: the real wcpd behind the Phones button, in place of the stand-in.
killall uisock-standin wcpd 2>/dev/null
mkdir -p /pss2/wcp /tmp/run/wcp
printf 'A4:C1:38:11:22:33\t3\t-\tAnna'"'"'s iPhone\nF0:99:B6:44:55:66\t2\t-\tiPhone von Jürgen\n5C:1B:F4:77:88:99\t1\t-\tWork phone\n' > /pss2/wcp/phones
printf 'WCP_TEST_SOCKET=/tmp/wcpd-test.sock\nWCP_IFACE=lo\nWCP_SSID=emu-test\nWCP_PSK=emu-test-psk\nWCP_HOOK_WAIT=1\n' > /tmp/wcpd-ui.env
/opt/phase3/wcpd /tmp/wcpd-ui.env 2>&1 | sed 's/^/realwcpd: /' &
REAL
            chmod 755 "$O/layer/opt/wcpui/real-wcpd.sh"
        fi
        if [ "${WCPUI_BADICON:-0}" = 1 ]; then    # the list picture replaced by zero bytes of the right size (name and size from the generated header)
            ip=$(sed -n 's/^#define HMI_ICON_PATH "\(.*\)"$/\1/p' "$W/hmi_gen.h"); is=$(sed -n 's/^#define HMI_ICON_SIZE //p' "$W/hmi_gen.h")
            [ -n "$ip" ] && [ -n "$is" ] && mkdir -p "$O/layer$(dirname "$ip")" && head -c "$is" /dev/zero > "$O/layer$ip"
        fi
        [ "$(grep -cx './pwr_agent -o -v &' "$LS")" = 1 ]
        awk -v sock="${WCPUI_NOSOCK:-0}" -v sockargs="${WCPUI_PHONES:-}" '$0 == "./pwr_agent -o -v &" {
            print "[ -f /opt/wcpui/libwcpui.so ] && [ -f /pss2/wcpui/enabled ] && [ ! -e /pss2/wcpui/disabled ] && [ ! -e /pss2/wcpui/attempt ] && read wcpui_up wcpui_rest < /proc/uptime && [ \"${wcpui_up%%.*}\" -lt 600 ] && read wcpui_id < /proc/sys/kernel/random/boot_id && echo \"start $wcpui_id\" > /pss2/wcpui/attempt"
            print "echo \"wcpui-gate: uptime $wcpui_up attempt: $(cat /pss2/wcpui/attempt 2>&1)\""
            print; print "[ -f /opt/wcpui/check.sh ] && /bin/sh /opt/wcpui/check.sh &"
            if (sock != 1) print "/opt/wcpui/uisock-standin " sockargs " &"
            next } { print }' "$LS" > "$O/layer/opt/launch.sh"
        chmod 755 "$O/layer/opt/launch.sh"
        # the emulator's GL stand-in lacks two functions the radio's GLES has (../phones-poc/gl_extras.c)
        arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -shared -fPIC -nostdlib -Wl,-s \
            -o "$O/layer/opt/lib/libwcpui_emu_gl.so" "$ROOT/test/full-emulator/phones-poc/gl_extras.c" "$L/libdl.so.2" "$L/libc.so.6"
        preload="$preload /opt/lib/libwcpui_emu_gl.so /opt/wcpui/libwcpui.so" ;;
    label)
        mkdir -p "$O/layer/pss1"
        sed -e 's/^CUSTM_PQ=5614$/CUSTM_PQ=5614-WCPT/' -e 's/^CUSTM_MQB=5614$/CUSTM_MQB=5614-WCPT/' \
            "$C/stage/pss1/stdplus.ini" > "$O/layer/pss1/stdplus.ini"
        [ "$(diff "$C/stage/pss1/stdplus.ini" "$O/layer/pss1/stdplus.ini" | grep -c '^>')" = 2 ]
        extra=1 ;;
    none) ;;
    *) echo "unknown: $what" >&2; exit 1 ;;
    esac
done

if [ -z "$preload$extra" ]; then
    [ -z "${NATIVE_CACHE:-}" ] || { echo "apply.sh none --native runs on the Mac" >&2; exit 1; }
    cp "$C/rootfs.base.cpio.gz" "$C/rootfs.cpio.gz"
    touch "$C/rootfs.cpio.gz"
else
    [ -z "$preload" ] || echo $preload > "$O/layer/etc/ld.so.preload"
    (cd "$O/layer" && find . | cpio -o -H newc 2>/dev/null | gzip -1) > "$O/layer.cpio.gz"
    if [ -n "${under:-}" ]; then cat "$under" "$O/layer.cpio.gz" > "$O/both.cpio.gz" && mv "$O/both.cpio.gz" "$O/layer.cpio.gz"; fi
    if [ -n "${NATIVE_CACHE:-}" ]; then native_stack "$C/rootfs.base.cpio.gz" "$O/layer.cpio.gz"   # --native
    else cat "$C/rootfs.base.cpio.gz" "$O/layer.cpio.gz" > "$C/rootfs.cpio.gz"; touch "$C/rootfs.cpio.gz"; fi
fi
echo "rootfs: $* (ld.so.preload:${preload:- none})"
