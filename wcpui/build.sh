#!/bin/bash
# Builds the Phones add-on for the radio's hmi (ARM EABI softfp, glibc 2.13) into build/wcpui/:
#   libwcpui.so        the stub named in LD_PRELOAD (C library + libdl only)
#   libwcpui-hmi.so    the add-on itself, loaded by the stub inside /opt/hmi only
#   check.sh           copied
#   test/              test-only builds for the emulator (never packaged): libwcpui-hmi-{badhash,crash,nofont,nogpu}.so,
#                      libwcpui-hmi-crash.so, uisock-standin
# Run inside the build container:
#
#   docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro \
#       -v "$PWD/build/re/phones":/re-phones:ro -w /work rcd330-build wcpui/build.sh
#
# Needs (nothing from the radio is written into the repo or shipped):
#   - your own 5614 update, FW=/fw/<file>.tar (default: the first /fw/*5614*.tar): hmi and the radio's libraries
#     are unpacked to a temporary folder, to derive hmi_gen.h and to link and check against;
#   - the hand file build/re/phones/wcpui-hmi-5614.txt (gitignored; /re-phones in the container): see derive.py.
# Docs: docs/phones-button-research.md. Nothing built here has run on the real radio.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HERE=$ROOT/wcpui
OUT=$ROOT/build/wcpui
TMP=$(mktemp -d /tmp/wcpui.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$OUT/test" "$TMP/fw"
fail() { echo "wcpui/build.sh: $*" >&2; exit 1; }

FW=${FW:-$(ls /fw/*5614*.tar 2>/dev/null | head -n1 || true)}
[ -n "$FW" ] && [ -f "$FW" ] || fail "no update file (mount your ~/rcd330 at /fw, or FW=...)"
HAND=$ROOT/build/re/phones/wcpui-hmi-5614.txt; [ -f "$HAND" ] || HAND=/re-phones/wcpui-hmi-5614.txt
[ -f "$HAND" ] || fail "missing build/re/phones/wcpui-hmi-5614.txt: the hand-analysed positions in the 5614 hmi are kept out of the repository (docs/phones-button-research.md §9)"
tar -xf "$FW" -C "$TMP/fw" --wildcards 'opt/hmi' 'lib/*.so*' 'usr/lib/libGLESv2*' 'usr/lib/libEGL*' 'usr/lib/libGAL*' \
    'usr/lib/libVIVANTE*' 'usr/lib/libts*' 2>/dev/null || true
F=$TMP/fw
[ -f "$F/opt/hmi" ] || fail "no opt/hmi in $FW"
# a library of the radio by its run-time name (following the update's symlinks inside the unpacked copy)
lib() { for d in "$F/usr/lib" "$F/lib"; do p=$d/$1
            if [ -L "$p" ]; then t=$(readlink "$p"); case "$t" in /*) p=$F$t ;; *) p=$d/$t ;; esac; fi
            [ -f "$p" ] && { echo "$p"; return; }; done; fail "the update has no $1"; }

python3 -I "$HERE/derive.py" "$F/opt/hmi" "$HAND" "$OUT/hmi_gen.h"

# FreeType: only its headers, to know the shape of the radio's own libfreetype.so.6 (2.4.x), which the add-on finds
# in hmi at run time. Upstream release tarball, pinned (the same file came from both mirrors on 14 Dec 2026).
# The radio's library and fonts are never copied or shipped.
FT=freetype-2.4.8
FT_SHA=a9eb7da3875fcb2f022a9c280c01b94ae45ac83d8102838c05dce1277948fb71
mkdir -p "$ROOT/build/src"
if [ ! -f "$ROOT/build/src/$FT.tar.bz2" ]; then
    curl -sSfL -o "$ROOT/build/src/$FT.tar.bz2.part" "https://download.savannah.gnu.org/releases/freetype/freetype-old/$FT.tar.bz2" ||
        curl -sSfL -o "$ROOT/build/src/$FT.tar.bz2.part" "https://sourceforge.net/projects/freetype/files/freetype2/2.4.8/$FT.tar.bz2/download"
    mv "$ROOT/build/src/$FT.tar.bz2.part" "$ROOT/build/src/$FT.tar.bz2"
fi
echo "$FT_SHA  $ROOT/build/src/$FT.tar.bz2" | sha256sum -c - >/dev/null || { rm -f "$ROOT/build/src/$FT.tar.bz2"; fail "checksum mismatch: $FT.tar.bz2 (removed)"; }
tar -xjf "$ROOT/build/src/$FT.tar.bz2" -C "$TMP" "$FT/include"
FTINC=$TMP/$FT/include

echo "=== host test"
gcc -O1 -Wall -Wextra -Werror -o "$TMP/host_test" "$HERE/test/host_test.c"
"$TMP/host_test"

CC=arm-linux-gnueabi-gcc-9
CRT=/usr/arm-linux-gnueabi/lib
GCCLIB=$(dirname "$($CC -print-libgcc-file-name)")
# Ubuntu's headers are newer than the radio's glibc 2.13: 32-bit time/off_t, no fortify/stack protector; the link
# is against the radio's own libraries with -z defs, so a function the radio lacks stops the build here.
CFLAGS="-O2 -Wall -Wextra -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -marm -fno-stack-protector \
 -U_FORTIFY_SOURCE -U_TIME_BITS -U_FILE_OFFSET_BITS -D_GNU_SOURCE -fPIC -fvisibility=hidden -I$OUT -I$FTINC"
LIBC=$(lib libc.so.6); LIBDL=$(lib libdl.so.2); LIBPT=$(lib libpthread.so.0); LIBRT=$(lib librt.so.1)
GLES=$(lib libGLESv2.so.2)
LD="-shared -nostdlib -Wl,--hash-style=both -Wl,-z,defs -Wl,-rpath-link,$F/usr/lib:$F/lib"

$CC $CFLAGS -o "$OUT/libwcpui.so" "$HERE/stub.c" $LD -Wl,-soname,libwcpui.so "$LIBDL" "$LIBC" -lgcc
hmi_lib() {   # <output> [extra flags]
    o=$1; shift
    $CC $CFLAGS "$@" -o "$o" "$HERE/wcpui.c" $LD -Wl,-soname,libwcpui-hmi.so "$GLES" "$LIBPT" "$LIBDL" "$LIBRT" "$LIBC" -lgcc
    arm-linux-gnueabi-strip --strip-unneeded "$o"
}
hmi_lib "$OUT/libwcpui-hmi.so"
hmi_lib "$OUT/test/libwcpui-hmi-badhash.so" -DWCPUI_TEST_BAD_HASH
# crash: also without the list picture (file missing at run time), to see the drawn sign before the crash
hmi_lib "$OUT/test/libwcpui-hmi-crash.so" -DWCPUI_TEST_CRASH -DWCPUI_TEST_NO_ICON
hmi_lib "$OUT/test/libwcpui-hmi-nofont.so" -DWCPUI_TEST_NO_FONT
hmi_lib "$OUT/test/libwcpui-hmi-nogpu.so" -DWCPUI_TEST_NO_GPU
arm-linux-gnueabi-strip --strip-unneeded "$OUT/libwcpui.so"
install -m 755 "$HERE/check.sh" "$OUT/check.sh"
$CC -O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -marm -fno-stack-protector -U_FORTIFY_SOURCE \
    -U_TIME_BITS -U_FILE_OFFSET_BITS -fno-pie -c -o "$TMP/standin.o" "$HERE/test/uisock_standin.c"
$CC -nostdlib -no-pie -o "$OUT/test/uisock-standin" -Wl,--dynamic-linker=/lib/ld-linux.so.3 -Wl,--hash-style=both \
    -Wl,-rpath-link,"$F/lib" "$CRT/crt1.o" "$CRT/crti.o" "$GCCLIB/crtbegin.o" "$TMP/standin.o" "$LIBC" -lgcc \
    "$GCCLIB/crtend.o" "$CRT/crtn.o"

echo "=== checks"
NM=arm-linux-gnueabi-nm
# 1. Every function a library imports must exist, with that version, in the radio library it names (a missing
#    one would stop the load on the radio; for the stub that would be inside every program).
defined() { for n in $(arm-linux-gnueabi-readelf -d "$1" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p'); do
                $NM -D --defined-only "$(lib "$n")" | awk '{print $NF}' | sed 's/@@/@/'; done | sort -u; }
for so in "$OUT/libwcpui.so" "$OUT/libwcpui-hmi.so" "$OUT/test/libwcpui-hmi-badhash.so" "$OUT/test/libwcpui-hmi-crash.so" "$OUT/test/libwcpui-hmi-nofont.so" "$OUT/test/libwcpui-hmi-nogpu.so" "$OUT/test/uisock-standin"; do
    defined "$so" > "$TMP/def"
    missing=$($NM -D --undefined-only "$so" | awk '$1 != "w" {print $NF}' | sed 's/@@/@/' | grep -vxF -f "$TMP/def" || true)
    weakmissing=$($NM -D --undefined-only "$so" | awk '$1 == "w" {print $NF}' | sed 's/@@/@/' | grep -vxF -f "$TMP/def" || true)
    [ -z "$missing" ] || fail "$(basename "$so") imports what the radio's libraries lack: $(echo $missing)"
    echo "$(basename "$so"): $($NM -D --undefined-only "$so" | wc -l) imports, all in the radio's libraries${weakmissing:+ (weak, absent: $(echo $weakmissing))}"
done
# 2. The stub: only the C library and libdl; no library exports anything.
[ "$(arm-linux-gnueabi-readelf -d "$OUT/libwcpui.so" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | sort | tr '\n' ' ')" = "libc.so.6 libdl.so.2 " ] || fail "the stub needs more than libc and libdl"
MARKS='^(_edata|_end|__end__|_bss_end__|__bss_end__|__bss_start|__bss_start__)$'
for so in "$OUT/libwcpui.so" "$OUT/libwcpui-hmi.so"; do
    exp=$($NM -D --defined-only "$so" | awk '{print $NF}' | grep -vE "$MARKS" || true)
    [ -z "$exp" ] || fail "$(basename "$so") exports: $(echo $exp)"
    arm-linux-gnueabi-readelf -d "$so" | grep -qE '\((TEXTREL|RPATH|RUNPATH)\)' && fail "$(basename "$so") has TEXTREL/RPATH"
done
# 3. check.sh parses
sh -n "$OUT/check.sh"
ls -l "$OUT" "$OUT/test" | grep -v '^total'
echo "wcpui built: $OUT"
