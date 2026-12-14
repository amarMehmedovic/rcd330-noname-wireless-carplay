#!/bin/bash
# Builds wcp-vmf (radio/vmf/wcp-vmf.c) for the radio: ARM, against the radio's own glibc 2.13 and its
# libvmf_client.so, both taken from the firmware unpacked in the build volume (never copied into the repo).
# Run inside the rcd330-build container from the repo root, after scripts/build-emulator.sh (which unpacks the
# firmware) and with build/fwlib (the radio's /lib):
#
#   radio/vmf/build.sh            -> build/out/wcp-vmf
#
# VMF_LIB=<path to libvmf_client.so> overrides where the library is taken from. The program only links here;
# it runs on the radio (or in the emulator), where /opt/lib/libvmf_client.so is loaded at run time.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=$ROOT/build
L=$B/fwlib/lib
ID=${P3_ID:-std_plus_pss-6.5inch_5614_VW_PQ_ROW}
VMF_LIB=${VMF_LIB:-$B/emulator/rcd330-fw/build/cache/$ID/stage/opt/lib/libvmf_client.so}
OUT=${OUT:-$B/out}
[ -f "$VMF_LIB" ] || { echo "no $VMF_LIB (run scripts/build-emulator.sh first, or set VMF_LIB)" >&2; exit 1; }
[ -f "$L/libc.so.6" ] || { echo "no $L/libc.so.6 (the radio's own /lib)" >&2; exit 1; }
mkdir -p "$OUT"
CRT=/usr/arm-linux-gnueabi/lib
GCCLIB=$(dirname "$(arm-linux-gnueabi-gcc-9 -print-libgcc-file-name)")
# The library uses librt/libpthread without listing them, so they are linked here.
arm-linux-gnueabi-gcc-9 -O2 -Wall -Wextra -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -marm -fno-stack-protector -fno-pie \
    -U_FORTIFY_SOURCE -U_TIME_BITS -U_FILE_OFFSET_BITS -D_DEFAULT_SOURCE -nostdlib -no-pie \
    -Wl,--dynamic-linker=/lib/ld-linux.so.3 -Wl,--hash-style=both -Wl,--no-as-needed -Wl,--disable-new-dtags \
    -Wl,-rpath,/opt/lib -Wl,-rpath-link,"$L":"$(dirname "$VMF_LIB")" \
    -o "$OUT/wcp-vmf" "$CRT/crt1.o" "$CRT/crti.o" "$GCCLIB/crtbegin.o" \
    "$ROOT/radio/vmf/wcp-vmf.c" "$ROOT/test/full-emulator/glibc213_compat.c" \
    "$VMF_LIB" "$L/librt.so.1" "$L/libpthread.so.0" "$L/libc.so.6" -lgcc "$GCCLIB/crtend.o" "$CRT/crtn.o"
# The radio has glibc 2.13: refuse anything that needs a newer symbol version.
if readelf -V "$OUT/wcp-vmf" | grep -o 'Name: GLIBC_[0-9.]*' | sort -u | grep -vqE 'GLIBC_2\.([0-9]|1[0-3])(\.[0-9]+)?$'; then
    echo "wcp-vmf references glibc symbol versions newer than 2.13:" >&2
    readelf -V "$OUT/wcp-vmf" | grep -o 'Name: GLIBC_[0-9.]*' | sort -u >&2
    exit 1
fi
arm-linux-gnueabi-strip "$OUT/wcp-vmf"
echo "built $OUT/wcp-vmf: $(readelf -d "$OUT/wcp-vmf" | grep -o 'Shared library: \[[^]]*\]' | tr '\n' ' ')"
