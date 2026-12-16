#!/bin/bash
# EMULATOR ONLY. Phase 3 test layer for the normal emulator (the one scripts/emulator/run-emulator.sh starts).
# Takes effect at its next start. Nothing here goes into an update package. Run inside the build container.
#
#   emu3.sh layer [IF]     add the phase 3 test: stand-in device plug-in, cpclient, test script;
#                          IF = network interface handed to carplayd (default lo)
#                          P3_PASSES="A C" emu3.sh layer lo   chooses the passes (default D: apclient)
#                          pass E (step 3c): the stock carplay_App beside devshim, VMF spy/injection with
#                          vmftool, carplay_App's own log via libapplog.so, the App key, apclient sessions
#                          pass M (manual 3c): like E up to carplay_App, then a shell on the console (type help)
#                          P3_DEVPLUG=wrap (pass M): the dual-mode plug-in (plugin/, bound with wcpbind over the
#                          stock plug-in) instead of devshim; default devshim. Wireless test (translator-design.md
#                          §10): the layer also takes build/fake-iphone/{wcpd,fake-iphone}, build/out/wcp-vmf and
#                          build/plugin/* when they exist (build them first: test/sim/fake-iphone-rs/build.sh,
#                          radio/vmf/build.sh, plugin/build.sh)
#   emu3.sh layer none     back to the stock radio (same as hmi-screen/apply.sh none)
#   P3_ID=<firmware id> emu3.sh prepare|layer|run   the same on a separate test radio instead
#
# Native Mac emulator (scripts/emulator/run-native-emulator.sh; docs/dev/NATIVE-EMULATOR.md), run these on the Mac, not in
# the container (NATIVE=1 instead of --native works too):
#   P3_PASSES=M emu3.sh layer lo --native   builds the layer in the rcd330-build container as above, then stacks it
#                                           on the native cache's rootfs.base.cpio.gz (the Docker cache is untouched)
#   emu3.sh layer none --native             back to the plain native rootfs (no Docker needed)
#   emu3.sh run --native [options]          scripts/emulator/run-native-emulator.sh with 1024 MiB and QMP on /tmp/qmp.sock
#
# In the test boot the stock CarPlay start (start_carplay.sh: iap2d, carplayd, carplay_App) is
# replaced by a no-op, and launch.sh starts /opt/phase3/phase3.sh, which starts carplayd by hand
# and then cpclient (create + start a CarPlay session). Output on the console, lines start with "P3".
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HERE=$ROOT/test/full-emulator/phase3
B=$ROOT/build
E=$B/emulator/rcd330-fw
ID=${P3_ID:-std_plus_pss-6.5inch_5614_VW_PQ_ROW}
C=$E/build/cache/$ID
O=$B/phase3
L=$B/fwlib/lib

# --native: see the header and ../native.sh. On the Mac only; the container side gets NATIVE_CACHE instead.
ARGS=; for a in "$@"; do if [ "$a" = --native ]; then NATIVE=1; else ARGS="$ARGS $a"; fi; done
set -- $ARGS
. "$ROOT/test/full-emulator/native.sh"
if [ "${NATIVE:-0}" = 1 ] && [ -z "${NATIVE_CACHE:-}" ]; then
    [ "$ID" = "$NATIVE_ID" ] || { echo "--native: only the normal radio (no P3_ID)" >&2; exit 1; }
    case "${1:-}" in
    layer) if [ "${2:-}" = none ]; then native_none; else native_in_docker test/full-emulator/phase3/emu3.sh layer "${2:-lo}"; fi ;;
    run) shift; RCD330_MEM=${RCD330_MEM:-1024} exec "$ROOT/scripts/emulator/run-native-emulator.sh" "$@" ;;
    *) echo "--native: layer [IF|none] or run" >&2; exit 1 ;;
    esac
    exit 0
fi
cd "$E"

case "${1:-}" in
prepare)
    [ "$ID" != std_plus_pss-6.5inch_5614_VW_PQ_ROW ] || { echo "the normal radio is prepared by scripts/emulator/build-emulator.sh" >&2; exit 1; }
    ln -sf "$(readlink original-fw/std_plus_pss-6.5inch_5614_VW_PQ_ROW.tar)" "original-fw/$ID.tar"
    BUSYBOX_BIN="$B/busybox-full-emulator/busybox" ./tools/build_rootfs.sh --fw "original-fw/$ID.tar" >/dev/null
    cp "$C/rootfs.cpio.gz" "$C/rootfs.base.cpio.gz"
    echo "prepared $C" ;;
layer)
    [ -f "$C/rootfs.base.cpio.gz" ] || { echo "run: emu3.sh prepare" >&2; exit 1; }
    if [ "${2:-}" = none ]; then
        [ -z "${NATIVE_CACHE:-}" ] || { echo "layer none --native runs on the Mac" >&2; exit 1; }
        cp "$C/rootfs.base.cpio.gz" "$C/rootfs.cpio.gz"; touch "$C/rootfs.cpio.gz"; echo "layer: none"; exit 0
    fi
    IF=${2:-lo}
    rm -rf "$O/layer" && mkdir -p "$O/layer/opt/lib" "$O/layer/opt/phase3" "$O/layer/opt/dbg" "$O/layer/pss1/config"
    arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
        -shared -fPIC -nostdlib -Wl,-soname,libCarPlayPlatformDevice.so -o "$O/layer/opt/phase3/devshim.so" \
        "$HERE/devshim.c" "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libc.so.6" -lgcc
    for f in CarPlayPlatformDeviceInit CarPlayPlatformDeviceDeInit CarPlayDeviceGetInfo CarPlayDeviceGetUSBMode \
             CarPlayDeviceSetUSBMode CarPlayDeviceActivateNetwork CarPlayDeviceStartBonjour CarPlayDeviceStopBonjour \
             CarPlayDeviceOpenIAP2 CarPlayDeviceCloseIAP2 CarPlayDeviceSendRoleSwitchCmd; do
        arm-linux-gnueabi-nm -D --defined-only "$O/layer/opt/phase3/devshim.so" | grep -q " T $f$" \
            || { echo "devshim lacks $f" >&2; exit 1; }
    done
    arm-linux-gnueabi-gcc-9 -O1 -fno-omit-frame-pointer -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
        -shared -fPIC -nostdlib -o "$O/layer/opt/phase3/liblocktrace.so" "$HERE/locktrace.c" \
        "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libdl.so.2" "$L/libc.so.6" -lgcc
    # no Apple chip in the emulator: stand-in for the MFi plug-in (see mfishim.c for why)
    arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
        -shared -fPIC -nostdlib -Wl,-soname,libCarPlayPlatformMFI.so -o "$O/layer/opt/lib/libCarPlayPlatformMFI.so" \
        "$HERE/mfishim.c" "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libc.so.6" -lgcc
    # pass D (step 3): oracle hooks for carplayd, and apclient (a wired-iPhone stand-in; only the radio's
    # glibc 2.13 is linked, so only its symbol versions can be referenced)
    # optional 5614-only offset for one extra aptrace field, kept out of the repository (see aptrace.c)
    APT_DEF=""
    APT_RE=$ROOT/build/re/phase3/aptrace-offsets.txt; [ -f "$APT_RE" ] || APT_RE=/re-phase3/aptrace-offsets.txt   # --native: mounted by ../native.sh
    if [ -f "$APT_RE" ]; then
        APT_OFF=$(sed -n 's/^event_client_offset[[:space:]]*=[[:space:]]*\([0-9a-fA-Fx]*\)[[:space:]]*$/\1/p' "$APT_RE" | head -n1)
        case "$APT_OFF" in 0x[0-9a-fA-F]*|[0-9]*) APT_DEF="-DAPTRACE_EVC_OFFSET=$APT_OFF" ;; esac
    fi
    arm-linux-gnueabi-gcc-9 -O1 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS $APT_DEF \
        -shared -fPIC -nostdlib -o "$O/layer/opt/phase3/libaptrace.so" "$HERE/aptrace.c" \
        "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libdl.so.2" "$L/libc.so.6" -lgcc
    # step 3c: carplay_App's own log (log_optional) on stderr; preloaded into carplay_App only (pass E)
    arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
        -shared -fPIC -nostdlib -o "$O/layer/opt/phase3/libapplog.so" "$HERE/applog.c" \
        "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libc.so.6" -lgcc
    # no VPU firmware in the emulator: logging stand-in for the screen plug-in (pass D copies it in)
    arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -U_TIME_BITS -U_FILE_OFFSET_BITS \
        -shared -fPIC -nostdlib -Wl,-soname,libCarPlayPlatformScreen.so -o "$O/layer/opt/phase3/screenshim.so" \
        "$HERE/screenshim.c" "$ROOT/test/full-emulator/glibc213_compat.c" "$L/libpthread.so.0" "$L/libc.so.6" -lgcc
    CRT=/usr/arm-linux-gnueabi/lib
    GCCLIB=$(dirname "$(arm-linux-gnueabi-gcc-9 -print-libgcc-file-name)")
    arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -marm -fno-stack-protector -fno-pie \
        -U_FORTIFY_SOURCE -U_TIME_BITS -U_FILE_OFFSET_BITS -D_DEFAULT_SOURCE -nostdlib -no-pie \
        -Wl,--dynamic-linker=/lib/ld-linux.so.3 -Wl,--hash-style=both -Wl,-rpath-link,"$L" \
        -o "$O/layer/opt/phase3/apclient" "$CRT/crt1.o" "$CRT/crti.o" "$GCCLIB/crtbegin.o" \
        "$HERE/apclient.c" "$HERE/bplist.c" "$HERE/apcrypto.c" "$ROOT/test/full-emulator/glibc213_compat.c" \
        "$L/libpthread.so.0" "$L/libc.so.6" -lgcc "$GCCLIB/crtend.o" "$CRT/crtn.o"
    if readelf -V "$O/layer/opt/phase3/apclient" | grep -o 'Name: GLIBC_[0-9.]*' | grep -vqE 'GLIBC_2\.4$'; then
        echo "apclient references glibc symbol versions newer than 2.4:" >&2
        readelf -V "$O/layer/opt/phase3/apclient" | grep -o 'Name: GLIBC_[0-9.]*' | sort -u >&2; exit 1
    fi
    # step 3c: VMF spy/sender against the radio's own libvmf_client.so, taken from the unpacked radio and never
    # copied into the repo (it uses librt/libpthread without listing them)
    arm-linux-gnueabi-gcc-9 -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -marm -fno-stack-protector -fno-pie \
        -U_FORTIFY_SOURCE -U_TIME_BITS -U_FILE_OFFSET_BITS -D_DEFAULT_SOURCE -nostdlib -no-pie \
        -Wl,--dynamic-linker=/lib/ld-linux.so.3 -Wl,--hash-style=both -Wl,--no-as-needed -Wl,--disable-new-dtags \
        -Wl,-rpath,/opt/lib -Wl,-rpath-link,"$L":"$C/stage/opt/lib" \
        -o "$O/layer/opt/phase3/vmftool" "$CRT/crt1.o" "$CRT/crti.o" "$GCCLIB/crtbegin.o" \
        "$HERE/vmftool.c" "$ROOT/test/full-emulator/glibc213_compat.c" \
        "$C/stage/opt/lib/libvmf_client.so" "$L/librt.so.1" "$L/libpthread.so.0" "$L/libc.so.6" -lgcc "$GCCLIB/crtend.o" "$CRT/crtn.o"
    if [ -f "$B/phase3/frame.h264" ]; then cp "$B/phase3/frame.h264" "$O/layer/opt/phase3/frame.h264"
    else echo "note: no build/phase3/frame.h264 (make_frame.sh); apclient sends a synthetic marker frame" >&2; fi
    # wireless test (translator-design.md §10, dual-mode-plugin.md §8): translator, VMF helper, fake iPhone, plug-in
    for f in fake-iphone/wcpd fake-iphone/fake-iphone out/wcp-vmf out/dropbearmulti out/dbclient-test; do
        if [ -f "$B/$f" ]; then install -m 755 "$B/$f" "$O/layer/opt/phase3/$(basename "$f")"
        else echo "note: no build/$f (wireless test commands will not work)" >&2; fi
    done
    # audio presets (docs/research/audio-format-research.md §9): the translator with the decoders and the test clips
    if [ -f "$B/out/wcpd-audio" ]; then
        install -m 755 "$B/out/wcpd-audio" "$O/layer/opt/phase3/wcpd-audio"
        mkdir -p "$O/layer/opt/phase3/audio"; cp "$ROOT"/test/sim/audio/*.au "$O/layer/opt/phase3/audio/"
    else echo "note: no build/out/wcpd-audio (scripts/build/build-all.sh codecs wcpd_audio); P3_AUDIO will not work" >&2; fi
    if [ -f "$B/plugin/wcpdev.so" ] && [ -f "$B/plugin/wcpbind" ]; then
        mkdir -p "$O/layer/opt/wcp/plugin"
        install -m 755 "$B/plugin/wcpdev.so" "$B/plugin/wcpbind" "$ROOT/plugin/wcp-radio-hook.sh" "$O/layer/opt/wcp/plugin/"
        printf 'events=1\n' > "$O/layer/opt/wcp/plugin/plugin.conf"
    else echo "note: no build/plugin/{wcpdev.so,wcpbind} (plugin/build.sh); P3_DEVPLUG=wrap falls back to devshim" >&2; fi
    # the install package's own flash files (busybox, the programs archive, its manifest), for "p3 ramfolder"
    PF=$B/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
    if [ -f "$PF" ] && tar -tf "$PF" wcp/programs.tar.xz >/dev/null 2>&1; then
        mkdir -p "$O/layer/opt/wcp" "$O/p3pkg"
        tar -xf "$PF" -C "$O/p3pkg" wcp/busybox wcp/programs.tar.xz wcp/MANIFEST.sha256
        install -m 755 "$O/p3pkg/wcp/busybox" "$O/p3pkg/wcp/programs.tar.xz" "$O/p3pkg/wcp/MANIFEST.sha256" "$O/layer/opt/wcp/"
        rm -rf "$O/p3pkg"
    else echo "note: no WCPFULL with programs.tar.xz in build/packages (p3 ramfolder will not work)" >&2; fi
    echo "${P3_DEVPLUG:-devshim}" > "$O/layer/opt/phase3/devplug"
    echo "${P3_PASSES:-D}" > "$O/layer/opt/phase3/passes"
    cp "$C/stage/opt/lib/libCarPlayPlatformDevice.so" "$O/layer/opt/phase3/stock-device.so"   # for the A/B pass
    if [ -f "$B/phase3/cpclient" ]; then cp "$B/phase3/cpclient" "$O/layer/opt/phase3/cpclient"
    else echo "note: no build/phase3/cpclient yet; the test only starts carplayd" >&2; fi
    install -m 755 "$HERE/phase3.sh" "$O/layer/opt/phase3/phase3.sh"
    install -m 755 "$HERE/p3" "$O/layer/opt/p3"   # pass M: manual commands on the console shell's PATH
    echo "$IF" > "$O/layer/opt/phase3/ifname"
    install -m 755 "$B/busybox-full-emulator/busybox" "$O/layer/opt/dbg/busybox"
    printf '#!/bin/sh\necho "P3: stock start_carplay.sh skipped (phase 3 test)"\n' > "$O/layer/opt/start_carplay.sh"
    chmod 755 "$O/layer/opt/start_carplay.sh"
    cp "$C/stage/opt/launch.sh" "$O/layer/opt/launch.sh"
    echo '/bin/sh /opt/phase3/phase3.sh &' >> "$O/layer/opt/launch.sh"
    # carplayd's own log on the console (same switch as sysupdate's: /pss1/config/<proc>.conf, ENABLE=1)
    sed 's/^ENABLE=0/ENABLE=1/; s/^CM_TRACE=0/CM_TRACE=1/' "$C/stage/pss1/config/pwr_agent.conf" > "$O/layer/pss1/config/carplayd.conf"
    # step 3c (pass E): the same for carplay_App (libOSAL reads /pss1/config/<process name>.conf)
    cp "$O/layer/pss1/config/carplayd.conf" "$O/layer/pss1/config/carplay_App.conf"
    (cd "$O/layer" && find . | cpio -o -H newc 2>/dev/null | gzip -1) > "$O/layer.cpio.gz"
    if [ -n "${NATIVE_CACHE:-}" ]; then native_stack "$C/rootfs.base.cpio.gz" "$O/layer.cpio.gz"   # --native
    else cat "$C/rootfs.base.cpio.gz" "$O/layer.cpio.gz" > "$C/rootfs.cpio.gz"; touch "$C/rootfs.cpio.gz"; fi
    echo "layer: phase3 (interface $IF, passes ${P3_PASSES:-D}, device plug-in ${P3_DEVPLUG:-devshim})" ;;
run)
    rm -f /tmp/mon.sock /tmp/qmp.sock
    RCD330_MEM=${RCD330_MEM:-1024} RCD330_VNC=1 exec ./tools/run_rcd330.sh --fw "original-fw/$ID.tar" --headless --monitor /tmp/mon.sock --qmp /tmp/qmp.sock ;;
*) sed -n 2,21p "$0"; exit 1 ;;
esac
