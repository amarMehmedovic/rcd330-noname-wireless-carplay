# EMULATOR ONLY. Sourced by phase3/emu3.sh and hmi-screen/apply.sh: puts their test layer on the native Mac
# emulator (scripts/emulator/run-native-emulator.sh) instead of the Docker volume's emulator.
#
# How: on the Mac, "--native" (or NATIVE=1) runs the same script again in the rcd330-build container (the cross
# compiler lives there), with the native cache folder mounted at /native-cache. The container builds the layer as
# usual, but writes rootfs.cpio.gz = native rootfs.base.cpio.gz + layer into the native cache, and leaves the Docker
# volume's rootfs.cpio.gz alone. "none" is done on the Mac alone (copy of the base, no Docker).
# The fresh mtime of rootfs.cpio.gz keeps run_rcd330.sh from staging the rootfs again (it re-stages when a
# dependency such as the firmware tar or tools/*.sh is newer than rootfs.cpio.gz).
# Works with macOS's bash 3.2.

NATIVE_ID=std_plus_pss-6.5inch_5614_VW_PQ_ROW
NATIVE_DIR=${RCD330_NATIVE_DIR:-$HOME/rcd330-native-emu}
NATIVE_HOST_CACHE=$NATIVE_DIR/src/rcd330-fw/build/cache/$NATIVE_ID
# RCD330_VOLUME_EMULATOR=<folder>: the container sees that folder of the volume as build/emulator (e.g. emulator-next
# while a new upstream emulator is tested beside the current one; pair it with RCD330_NATIVE_DIR). Default: emulator.
NATIVE_VOLEMU=${RCD330_VOLUME_EMULATOR:-emulator}

# Mac side: refuse while a native emulator runs (a running QEMU has already read its rootfs, but the next start,
# maybe someone else's, would get the new one). NATIVE_FORCE=1 overrides.
native_check_free() {
    if [ "${NATIVE_FORCE:-0}" != 1 ] && pgrep qemu-system- >/dev/null; then
        echo "a native emulator (qemu-system-arm/rh850) is running; stop it first (NATIVE_FORCE=1 to override)" >&2
        exit 1
    fi
    [ -f "$NATIVE_HOST_CACHE/rootfs.base.cpio.gz" ] || { echo "no $NATIVE_HOST_CACHE/rootfs.base.cpio.gz (scripts/emulator/build-native-emulator.sh)" >&2; exit 1; }
}

# Mac side: back to the plain rootfs.
native_none() {
    native_check_free
    cp "$NATIVE_HOST_CACHE/rootfs.base.cpio.gz" "$NATIVE_HOST_CACHE/rootfs.cpio.gz.tmp"
    mv "$NATIVE_HOST_CACHE/rootfs.cpio.gz.tmp" "$NATIVE_HOST_CACHE/rootfs.cpio.gz"
    touch "$NATIVE_HOST_CACHE/rootfs.cpio.gz"
    cmp -s "$NATIVE_HOST_CACHE/rootfs.base.cpio.gz" "$NATIVE_HOST_CACHE/rootfs.cpio.gz"
    echo "native rootfs: none (plain, same as rootfs.base.cpio.gz)"
}

# Mac side: run <script relative to the repo> <args...> in the build container, writing into the native cache.
native_in_docker() {
    native_check_free
    command -v docker >/dev/null || { echo "docker not found (the layer is built in the rcd330-build image)" >&2; exit 1; }
    # build/ is the Docker volume in the container, so the Mac's gitignored build/re/<topic> folders (5614-only
    # numbers kept out of the repository) are passed in read-only at /re-<topic> when they exist: phones (Phones
    # button tests), update-test (patch_sysupdate_for_emulator.py), hmi-screen (apply.sh diag), phase3 (emu3.sh,
    # optional aptrace field).
    # (One variable each: the repository path may contain spaces.)
    re_ph=; [ ! -d "$ROOT/build/re/phones" ] || re_ph="$ROOT/build/re/phones"
    re_ut=; [ ! -d "$ROOT/build/re/update-test" ] || re_ut="$ROOT/build/re/update-test"
    re_hs=; [ ! -d "$ROOT/build/re/hmi-screen" ] || re_hs="$ROOT/build/re/hmi-screen"
    re_p3=; [ ! -d "$ROOT/build/re/phase3" ] || re_p3="$ROOT/build/re/phase3"
    case "$NATIVE_VOLEMU" in ''|*[!A-Za-z0-9._-]*) echo "RCD330_VOLUME_EMULATOR: one folder name" >&2; exit 1 ;; esac
    vol_emu=; [ "$NATIVE_VOLEMU" = emulator ] || vol_emu="type=volume,src=rcd330-build,dst=/work/build/emulator,volume-subpath=$NATIVE_VOLEMU"
    docker run --rm -v "$ROOT":/work -v rcd330-build:/work/build ${vol_emu:+--mount "$vol_emu"} -v "$NATIVE_HOST_CACHE":/native-cache -w /work \
        ${re_ph:+-v "$re_ph":/re-phones:ro} ${re_ut:+-v "$re_ut":/re-update-test:ro} ${re_hs:+-v "$re_hs":/re-hmi-screen:ro} ${re_p3:+-v "$re_p3":/re-phase3:ro} \
        -e NATIVE_CACHE=/native-cache -e P3_PASSES -e P3_DEVPLUG -e WCPUI_VARIANT -e WCPUI_SEED -e WCPUI_NOSOCK -e WCPUI_PHONES -e WCPUI_P3 -e WCPUI_BADICON -e UT_WCPUI -e UT_CARDTEST -e UT_STANDBY -e UT_OPTFS -e UT_CARDDIR -e UT_CARDKB -e UT_CARDMOUNT -e UT_CARDEMPTY -e UT_HISTORY -e UT_STATE rcd330-build "$@"
    touch "$NATIVE_HOST_CACHE/rootfs.cpio.gz"   # newer than every staging dependency, seen from the Mac
    ls -l "$NATIVE_HOST_CACHE/rootfs.base.cpio.gz" "$NATIVE_HOST_CACHE/rootfs.cpio.gz"
}

# Container side (NATIVE_CACHE set): native rootfs.cpio.gz = native base + <layer.cpio.gz>. <volume base> must be
# the same file as the native base, because the layer was built against the volume's stage (launch.sh, libraries).
native_stack() {   # <volume base> <layer.cpio.gz>
    cmp -s "$1" "$NATIVE_CACHE/rootfs.base.cpio.gz" || {
        echo "the native rootfs.base.cpio.gz differs from the Docker volume's; rebuild the native copy" \
             "(scripts/emulator/build-native-emulator.sh --recopy) before using a layer built here" >&2; exit 1; }
    cat "$NATIVE_CACHE/rootfs.base.cpio.gz" "$2" > "$NATIVE_CACHE/rootfs.cpio.gz.tmp"
    mv "$NATIVE_CACHE/rootfs.cpio.gz.tmp" "$NATIVE_CACHE/rootfs.cpio.gz"
    touch "$NATIVE_CACHE/rootfs.cpio.gz"
    echo "native rootfs: base + $(basename "$(dirname "$2")")/$(basename "$2")"
}
