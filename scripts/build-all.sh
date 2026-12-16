#!/bin/bash
# Rebuilds everything from source: sysroot, kernel modules, Wi-Fi driver, userland, wcpd and the
# update packages. Run inside the build container (see docs/dev/SETUP-MAC.md) or on Ubuntu 24.04.
#
#   FW=/path/to/std_plus_pss-6_5inch_5614_VW_PQ_ROW_CarPlayCallSoundFixed.tar scripts/build-all.sh
#
# Output: build/out/ (built files) and build/packages/ (WCPFULL, the only install package, built from FW and the
# intermediate WCPTEST8; WCPPHONES + WCPPHONESREMOVE); flash/ gets WCPFULL, WCPPHONES(REMOVE). No WCPREMOVE since W007:
# back to stock = flash the plain VW 5614 update.
# Stages can be run on their own: scripts/build-all.sh sysroot|radio|kernel|driver|userland|dropbear|wcpd|codecs|
# wcpd_audio|radioparts|wcpui|package. The packages ship wcpd-audio (wcpd with the translator's audio decoders, stages
# codecs + wcpd_audio) as wcpd inside /opt/wcp/programs.tar.xz; the plain wcpd (stage wcpd) is kept for tests.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
B=$ROOT/build
SYS=$B/sysroot
OUT=$B/out
SRC=$B/src
: "${FW:?set FW to your 5614 update .tar}"
export REALGCC=arm-linux-gnueabi-gcc-9
MUSL=$SYS/bin/musl-gcc
KM="ARCH=arm CROSS_COMPILE=arm-linux-gnueabi- CC=arm-linux-gnueabi-gcc-9 HOSTCFLAGS=-fcommon"
J=$(nproc)
mkdir -p "$B" "$OUT/modules" "$SRC"
log() { echo; echo "=== $*"; }

stage_sources() {
    log "sources"
    "$ROOT/scripts/fetch-deps.sh"
    cd "$SRC"
    # The container image drops apt's package lists to stay small; apt-get source/download need them.
    ls /var/lib/apt/lists/*Sources* >/dev/null 2>&1 || apt-get update -q >/dev/null
    # Ubuntu 24.04's patched sources, as used for the files that were tested.
    for p in musl libnl3 wpa busybox; do
        ls -d ${p}*/ >/dev/null 2>&1 || apt-get source -q "$p" >/dev/null
    done
    ls linux-firmware-realtek_*.deb >/dev/null 2>&1 || apt-get download linux-firmware-realtek >/dev/null
}

stage_sysroot() {
    log "musl sysroot, kernel headers, libnl"
    cd "$SRC"/musl-*/
    ./configure --prefix="$SYS" --target=arm-linux-gnueabi --enable-wrapper=gcc CROSS_COMPILE=arm-linux-gnueabi- CC=arm-linux-gnueabi-gcc-9 >/dev/null
    make -j"$J" >/dev/null; make install >/dev/null
    # Linux 3.0's headers_install empties its target, so install aside and merge without overwriting musl.
    rm -rf "$B/khdr"
    make -C "$B/linux" ARCH=arm headers_install INSTALL_HDR_PATH="$B/khdr" >/dev/null
    cp -rn "$B/khdr/include/." "$SYS/include/"
    cd "$SRC"/libnl3-*/
    ./configure --host=arm-linux-gnueabi CC="$MUSL" "CFLAGS=-march=armv7-a -marm -Os" --prefix="$SYS" \
        --enable-static --disable-shared --disable-cli --disable-pthreads >/dev/null
    make -j"$J" >/dev/null; make install >/dev/null
    cp "$(arm-linux-gnueabi-gcc-9 -print-file-name=libgcc_eh.a)" "$SYS/lib/libunwind.a"   # for Rust's std
}

stage_radio() {
    log "radio kernel symbols from your update file"
    mkdir -p "$B/radio"
    tar -xOf "$FW" kernelImage > "$B/radio/kernelImage"
    python3 -I "$ROOT/kernel/tools/k.py" "$B/radio/kernelImage" "$B/radio"
    python3 -I "$ROOT/kernel/tools/rec.py" "$B/radio/vmlinux.bin" "$B/radio/radio.symvers"
    wc -l < "$B/radio/radio.symvers"
}

stage_kernel() {
    log "kernel modules"
    cd "$B/linux"
    git checkout -q -- . && git clean -qfd
    cp "$ROOT/kernel/patches/compiler-gcc9.h" include/linux/
    for p in "$ROOT"/kernel/patches/0*.patch; do git apply "$p"; done
    cp "$ROOT/kernel/config-modules" .config
    { yes "" 2>/dev/null || true; } | make $KM oldconfig >/dev/null
    make $KM prepare modules_prepare >/dev/null
    awk '{printf "%s\t%s\tvmlinux\tEXPORT_SYMBOL\n", $1, $2}' "$B/radio/radio.symvers" > Module.symvers
    make $KM M=crypto modules >/dev/null
    make $KM M=net/wireless modules >/dev/null
    make $KM M=net/bluetooth modules >/dev/null
    make $KM M=drivers/bluetooth KBUILD_EXTRA_SYMBOLS="$PWD/net/bluetooth/Module.symvers" modules >/dev/null
    for m in crypto/arc4 crypto/hmac crypto/sha256_generic crypto/ccm net/wireless/cfg80211 \
             net/bluetooth/bluetooth net/bluetooth/rfcomm/rfcomm drivers/bluetooth/btusb; do
        arm-linux-gnueabi-strip --strip-debug -o "$OUT/modules/$(basename $m).ko" "$m.ko"
    done
}

stage_driver() {
    log "RTL8821CU driver"
    cd "$B/rtl8821cu"
    git checkout -q -- . && git clean -qfd
    git apply "$ROOT/kernel/patches/10-rtl8821cu-for-linux-3.0.patch"
    make -C "$B/linux" $KM M="$PWD" KBUILD_EXTRA_SYMBOLS="$B/linux/net/wireless/Module.symvers" \
        CONFIG_RTL8821CU=m CONFIG_PLATFORM_I386_PC=n \
        USER_EXTRA_CFLAGS="-DCONFIG_LITTLE_ENDIAN -DCONFIG_IOCTL_CFG80211 -Wno-error -Wno-date-time" modules >/dev/null
    arm-linux-gnueabi-strip --strip-debug -o "$OUT/modules/8821cu.ko" 8821cu.ko
}

stage_userland() {
    log "hostapd, busybox, small tools, Bluetooth firmware"
    cd "$SRC"/wpa-*/hostapd
    cp "$ROOT/userland/hostapd.config" .config
    make clean >/dev/null; make -j"$J" SYSROOT="$SYS" CC="$MUSL" PKG_CONFIG=false hostapd >/dev/null
    arm-linux-gnueabi-strip -o "$OUT/hostapd" hostapd
    cd ../wpa_supplicant   # test only: the pretend phone in the emulator
    cp "$ROOT/userland/wpa_supplicant-test.config" .config
    make clean >/dev/null; make -j"$J" SYSROOT="$SYS" CC="$MUSL" PKG_CONFIG=false wpa_supplicant >/dev/null
    cp wpa_supplicant "$OUT/wpa_supplicant-test"
    for v in "" -emulator-test -full-emulator; do
        rm -rf "$B/busybox$v"; cp -r "$SRC"/busybox-*/ "$B/busybox$v"
        cp "$ROOT/userland/busybox$v.config" "$B/busybox$v/.config"
        (cd "$B/busybox$v" && { yes "" 2>/dev/null || true; } | make oldconfig >/dev/null && make -j"$J" CC="$MUSL" CROSS_COMPILE=arm-linux-gnueabi- busybox >/dev/null)
    done
    cp "$B/busybox/busybox" "$OUT/busybox"
    $MUSL -march=armv7-a -static -Os -s -o "$OUT/wcp-eject" "$ROOT/tools/wcp-eject/wcp_eject.c"
    $MUSL -march=armv7-a -static -Os -s -o "$OUT/rtk-btfw" "$ROOT/tools/rtk-btfw/rtk_btfw.c"
    mkdir -p "$B/fw" && dpkg-deb -x "$SRC"/linux-firmware-realtek_*.deb "$B/fw"
    for f in rtl8821c_fw.bin rtl8821c_config.bin; do zstd -dfq "$B/fw/lib/firmware/rtl_bt/$f.zst" -o "$OUT/$f"; done
}

# SSH for the owner's debugging rounds (docs/car/WCPFULL-STEPS.md "SSH"): Dropbear from the pinned official release
# tarball (fetch-deps.sh dropbear), static ARM (musl), one multi-call binary with only the server and dropbearkey ->
# build/out/dropbearmulti (run as "dropbearmulti dropbear ..." / "dropbearmulti dropbearkey ..."). Build options:
# userland/dropbear-localoptions.h (keys only: password login not compiled in). One small source change,
# userland/dropbear-keydir-perms.patch: the authorized_keys permission walk ends at the -D directory.
# Test only, never packaged: build/out/dbclient-test (the client, for logging in inside the emulator).
DROPBEAR_V=2026.95
stage_dropbear() {
    log "dropbear $DROPBEAR_V (static ARM, dropbear + dropbearkey)"
    "$ROOT/scripts/fetch-deps.sh" dropbear
    local W=$B/dropbear-build
    rm -rf "$W"; mkdir -p "$W"
    tar -xjf "$SRC/dropbear/dropbear-$DROPBEAR_V.tar.bz2" -C "$W"
    cd "$W/dropbear-$DROPBEAR_V"
    patch -p1 --no-backup-if-mismatch < "$ROOT/userland/dropbear-keydir-perms.patch"
    cp "$ROOT/userland/dropbear-localoptions.h" localoptions.h
    # --disable-openpty: the radio's 3.0 kernel has no /dev/ptmx and no devpts (rcS's devpts mount fails), only two
    # old BSD ptys (/dev/ptyp0-1, /dev/ttyp0-1; seen in the emulator on the radio's kernel). musl's openpty needs
    # /dev/ptmx; without it dropbear uses its own BSD-pty code (src/sshpty.c), so an interactive login gets a terminal.
    ./configure --host=arm-linux-gnueabi CC="$MUSL" CFLAGS="-march=armv7-a -marm -Os" --enable-static \
        --disable-zlib --enable-bundled-libtom --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp \
        --disable-wtmpx --disable-loginfunc --disable-pututline --disable-pututxline --disable-openpty >/dev/null
    grep -q "^#define HAVE_OPENPTY" config.h && { echo "dropbear: openpty still on" >&2; exit 1; }
    make -j"$J" PROGRAMS="dropbear dropbearkey" MULTI=1 >/dev/null
    arm-linux-gnueabi-strip -o "$OUT/dropbearmulti" dropbearmulti
    make clean >/dev/null
    make -j"$J" PROGRAMS="dbclient" >/dev/null
    arm-linux-gnueabi-strip -o "$OUT/dbclient-test" dbclient
    file "$OUT/dropbearmulti" "$OUT/dbclient-test"; ls -l "$OUT/dropbearmulti"
}

stage_wcpd() {
    log "wcpd"
    cd "$ROOT/wcpd"
    export RUSTC_BOOTSTRAP=1 RUSTC=/usr/lib/rust-1.91/bin/rustc
    export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_LINKER="$MUSL"
    export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_RUSTFLAGS="-C target-feature=+crt-static -C link-self-contained=no -C link-arg=-lc"
    /usr/lib/rust-1.91/bin/cargo build -q --release --target armv7-unknown-linux-musleabi -Zbuild-std=std,panic_abort
    cp target/armv7-unknown-linux-musleabi/release/wcpd "$OUT/wcpd"
    env -u CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_LINKER /usr/lib/rust-1.91/bin/cargo test -q --release 2>&1 | grep "test result"
}

# ---- audio decoders for the translator (docs/research/audio-format-research.md §9). In the default run since 15 Dec 2026:
# the packages ship wcpd-audio as wcpd inside /opt/wcp/programs.tar.xz (without wcp-audio.txt on the card it behaves like the plain wcpd).
# Rebuilding only the decoder wcpd and the packages: scripts/build-all.sh codecs wcpd_audio package
# Source offer (LGPL/BSD): the exact tarballs (fetch-deps.sh codecs, sha256 pinned there) and the configure lines
# below are what goes into the package; THIRD-PARTY.md "Audio decoders" repeats them.
# codecs: FFmpeg 9.0.3 (only the fixed-point AAC decoder `aac_fixed`; no --enable-gpl/--enable-nonfree, so
# LGPL-2.1-or-later) and libopus 1.6.1 (fixed-point, BSD-3-Clause), from the pinned release tarballs
# (fetch-deps.sh codecs), plus wcpd/codec/wcp_codec.c, as static libraries for the host (cargo test) in
# build/codecs/host/lib and for the radio (musl, armv7-a soft-float: no FPU code; libopus has NEON paths chosen at run time) in build/codecs/arm/lib.
FFMPEG_V=9.0.3
OPUS_V=1.6.1
stage_codecs() {
    log "audio codecs: FFmpeg $FFMPEG_V aac_fixed + libopus $OPUS_V fixed-point (host and ARM)"
    "$ROOT/scripts/fetch-deps.sh" codecs
    for t in host arm; do
        local P=$B/codecs/$t W=$B/codecs-build/$t CC CFL AR FFX OPX
        rm -rf "$P" "$W"; mkdir -p "$P" "$W"
        tar -xJf "$SRC/codecs/ffmpeg-$FFMPEG_V.tar.xz" -C "$W"
        tar -xzf "$SRC/codecs/opus-$OPUS_V.tar.gz" -C "$W"
        if [ $t = host ]; then
            CC=gcc; CFL="-O2 -fPIC"; AR=ar; FFX="--enable-pic"; OPX=""
        else
            CC=$MUSL; CFL="-march=armv7-a -marm -O2"; AR=arm-linux-gnueabi-ar
            FFX="--enable-cross-compile --arch=arm --target-os=linux --cross-prefix=arm-linux-gnueabi-"; OPX="--host=arm-linux-gnueabi"
        fi
        (cd "$W/opus-$OPUS_V" && ./configure $OPX CC="$CC" CFLAGS="$CFL" --prefix="$P" --enable-fixed-point \
            --disable-shared --enable-static --disable-extra-programs --disable-doc --disable-intrinsics >/dev/null \
            && make -j"$J" >/dev/null && make install >/dev/null)
        (cd "$W/ffmpeg-$FFMPEG_V" && ./configure $FFX --cc="$CC" --extra-cflags="$CFL" --prefix="$P" \
            --disable-everything --enable-decoder=aac_fixed --disable-programs --disable-doc --disable-avdevice \
            --disable-avformat --disable-avfilter --disable-swscale --disable-swresample --disable-network \
            --disable-autodetect --disable-asm --disable-pthreads --disable-debug --enable-static --disable-shared >/dev/null \
            && make -j"$J" >/dev/null && make install >/dev/null)
        $CC $CFL -Wall -I"$P/include" -I"$P/include/opus" -c "$ROOT/wcpd/codec/wcp_codec.c" -o "$W/wcp_codec.o"
        $AR rcs "$P/lib/libwcpcodec.a" "$W/wcp_codec.o"
        ls -l "$P/lib/"*.a
    done
}

# wcpd with the decoders (cargo feature `codecs`, linked against build/codecs/arm) -> build/out/wcpd-audio, plus the
# host tests with the feature. Its own target folder; build/out/wcpd (stage wcpd, the plain build for tests) is untouched.
# package/build.py ships build/out/wcpd-audio as wcpd inside /opt/wcp/programs.tar.xz.
stage_wcpd_audio() {
    log "wcpd with the audio decoders -> $OUT/wcpd-audio (shipped as wcpd inside /opt/wcp/programs.tar.xz)"
    cd "$ROOT/wcpd"
    export RUSTC_BOOTSTRAP=1 RUSTC=/usr/lib/rust-1.91/bin/rustc CARGO_TARGET_DIR="$B/wcpd-audio-target"
    export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_LINKER="$MUSL"
    export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_RUSTFLAGS="-C target-feature=+crt-static -C link-self-contained=no -C link-arg=-lc"
    /usr/lib/rust-1.91/bin/cargo build -q --release --features codecs --target armv7-unknown-linux-musleabi -Zbuild-std=std,panic_abort
    cp "$CARGO_TARGET_DIR/armv7-unknown-linux-musleabi/release/wcpd" "$OUT/wcpd-audio"
    env -u CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_LINKER /usr/lib/rust-1.91/bin/cargo test -q --release --features codecs 2>&1 | grep "test result"
    unset CARGO_TARGET_DIR
    ls -l "$OUT/wcpd" "$OUT/wcpd-audio"
}

stage_radioparts() {
    log "wcp-vmf and the dual-mode plug-in (linked against the radio's own libraries from FW, never shipped from it)"
    # wcp-vmf links against the radio's libvmf_client.so: from the emulator's unpacked firmware if there is one,
    # otherwise straight from the update file (temporary folder in the build volume, never in the repo)
    if ls "$B"/emulator/rcd330-fw/build/cache/*/stage/opt/lib/libvmf_client.so >/dev/null 2>&1; then
        OUT="$OUT" "$ROOT/radio/vmf/build.sh"
    else
        mkdir -p "$B/fwlib" && tar -xf "$FW" -C "$B/fwlib" opt/lib/libvmf_client.so
        OUT="$OUT" VMF_LIB="$B/fwlib/opt/lib/libvmf_client.so" "$ROOT/radio/vmf/build.sh"
    fi
    FW="$FW" "$ROOT/plugin/build.sh"
    mkdir -p "$OUT/plugin"
    cp "$B/plugin/wcpdev.so" "$B/plugin/wcpbind" "$OUT/plugin/"
}

# The Phones button add-on (wcpui/, its own package WCPPHONES). Needs the hand file with the 5614 positions, which is
# kept out of the repository (build/re/phones, or mounted at /re-phones); without it this stage is skipped and
# build.py leaves WCPPHONES out.
stage_wcpui() {
    if [ -f "$B/re/phones/wcpui-hmi-5614.txt" ] || [ -f /re-phones/wcpui-hmi-5614.txt ]; then
        log "Phones button add-on"
        FW="$FW" "$ROOT/wcpui/build.sh"
    else
        log "Phones button add-on: skipped (no build/re/phones/wcpui-hmi-5614.txt)"
    fi
}

# WCPFULL is the only install package (owner's decision, 15 Dec 2026; docs/car/WCPFULL-STEPS.md): the whole stock 5614
# update plus our files, only for radios already on 5614. build.py still makes WCPTEST8, but only as the build
# intermediate build_full.py takes opt/wcp and the install steps from; it never goes to flash/.
stage_package() {
    log "update packages"
    mkdir -p "$B/packages"
    python3 -I "$ROOT/package/build.py" "$FW" "$OUT" "$B/packages"
    # refuses anything but a whole 5614 6.5" VW PQ ROW update; warns if the file is not the tested one
    python3 -I "$ROOT/package/build_full.py" "$FW" "$B/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar" "$B/packages"
    ls -l "$B/packages"
    # Ready-to-flash copies in the repo's git-ignored flash/ folder (see flash/README.md): WCPFULL and the Phones add-on
    # with its remover. Nothing else belongs there; anything else found there (an older WCPTEST8, the old WCPREMOVE) is
    # moved aside.
    mkdir -p "$ROOT/flash" "$B/packages/old"
    local p f n list="WCPFULL WCPPHONES WCPPHONESREMOVE"
    for f in "$ROOT"/flash/std_plus_pss-6.5inch_*.tar; do
        [ -f "$f" ] || continue
        n=${f##*_ROW_}; n=${n%.tar}
        case " $list " in *" $n "*) ;; *) mv "$f" "$B/packages/old/$(basename "$f" .tar)-was-in-flash.tar"; echo "moved aside: $f" ;; esac
    done
    rm -f "$ROOT/flash/SHA256SUMS"
    for p in $list; do
        f=std_plus_pss-6.5inch_5614_VW_PQ_ROW_$p.tar
        [ -f "$B/packages/$f" ] || continue
        cp "$B/packages/$f" "$ROOT/flash/"
        (cd "$ROOT/flash" && sha256sum "$f" >> SHA256SUMS)
    done
    cat "$ROOT/flash/SHA256SUMS"
}

if [ $# -gt 0 ]; then
    for s in "$@"; do "stage_$s"; done
else
    stage_sources; stage_sysroot; stage_radio; stage_kernel; stage_driver; stage_userland; stage_dropbear; stage_wcpd
    stage_codecs; stage_wcpd_audio; stage_radioparts; stage_wcpui; stage_package
    # everything was just built from the current sources: scripts/quick-build.sh may reuse it from now on
    "$ROOT/scripts/quick-build.sh" --adopt all --status || true
fi
