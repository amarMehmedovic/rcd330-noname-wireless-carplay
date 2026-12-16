#!/bin/bash
# EMULATOR ONLY. Builds test/full-emulator/phase3/cpclient.c into build/phase3/cpclient: an ARM (armel,
# softfp) program for the radio's glibc 2.13, linked against the radio's own libCarPlayClient.so and
# libAirPlaySupport.so. Run inside the build container:
#
#   docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro rcd330-build \
#       test/full-emulator/phase3/build_client.sh
#
# The radio's libraries are taken from your update (FW=/fw/<5614 update>.tar, default: the first
# /fw/*5614*.tar) and unpacked to a temporary folder only; nothing from the radio is written into the repo.
# Without /fw it falls back to the emulator's unpacked file system (scripts/emulator/build-emulator.sh).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HERE=$ROOT/test/full-emulator/phase3
OUT=$ROOT/build/phase3
FWR=$(mktemp -d /tmp/cpclient-fw.XXXXXX)
trap 'rm -rf "$FWR"' EXIT
mkdir -p "$OUT"

FW=${FW:-$(ls /fw/*5614*.tar 2>/dev/null | head -n1 || true)}
STAGE=$ROOT/build/emulator/rcd330-fw/build/cache/std_plus_pss-6.5inch_5614_VW_PQ_ROW/stage
if [ -n "$FW" ] && [ -f "$FW" ]; then
    echo "radio libraries from $FW"
    tar -xf "$FW" -C "$FWR" --wildcards 'lib/*.so*' 'usr/lib/*.so*' 'opt/lib/*.so*' 2>/dev/null || true
elif [ -d "$STAGE/opt/lib" ]; then
    echo "radio libraries from $STAGE"
    mkdir -p "$FWR/lib" "$FWR/usr/lib" "$FWR/opt/lib"
    cp -a "$STAGE"/lib/*.so* "$FWR/lib/"; cp -a "$STAGE"/usr/lib/*.so* "$FWR/usr/lib/" 2>/dev/null || true
    cp -a "$STAGE"/opt/lib/*.so* "$FWR/opt/lib/"
else
    echo "no update file (/fw/*5614*.tar or FW=...) and no emulator file system" >&2; exit 1
fi
L=$FWR/lib; OL=$FWR/opt/lib
for f in "$L/libc.so.6" "$L/libpthread.so.0" "$L/libdl.so.2" "$OL/libCarPlayClient.so" "$OL/libAirPlaySupport.so"; do
    [ -e "$f" ] || { echo "missing $f in the update" >&2; exit 1; }
done

CC=arm-linux-gnueabi-gcc-9
CRT=/usr/arm-linux-gnueabi/lib
GCCLIB=$(dirname "$($CC -print-libgcc-file-name)")
# Ubuntu's headers are glibc 2.39: keep 32-bit time/off_t and no fortify/stack-protector, so only
# GLIBC_2.4-era symbols are referenced. crt1.o of 2.39 passes init=NULL to __libc_start_main, which
# 2.13 accepts (cpclient has no constructors). --no-as-needed keeps libAirPlaySupport.so as NEEDED:
# libCarPlayClient.so uses its IPC/CF/dispatch functions but does not list it itself. DT_RPATH
# (not RUNPATH) so /opt/lib is also searched for the libraries those libraries need.
CFLAGS="-O2 -Wall -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -marm -fno-stack-protector -fno-pie \
 -U_FORTIFY_SOURCE -U_TIME_BITS -U_FILE_OFFSET_BITS -D_GNU_SOURCE"
$CC $CFLAGS -c -o "$FWR/cpclient.o" "$HERE/cpclient.c"
$CC $CFLAGS -c -o "$FWR/compat.o" "$ROOT/test/full-emulator/glibc213_compat.c"
$CC -nostdlib -no-pie -o "$OUT/cpclient" \
    -Wl,--dynamic-linker=/lib/ld-linux.so.3 -Wl,--hash-style=both -Wl,--no-as-needed -Wl,--disable-new-dtags \
    -Wl,-rpath,/opt/lib -Wl,-rpath-link,"$OL":"$L":"$FWR/usr/lib" \
    "$CRT/crt1.o" "$CRT/crti.o" "$GCCLIB/crtbegin.o" \
    "$FWR/cpclient.o" "$FWR/compat.o" \
    "$OL/libCarPlayClient.so" "$OL/libAirPlaySupport.so" "$L/libpthread.so.0" "$L/libdl.so.2" "$L/libc.so.6" \
    -lgcc "$GCCLIB/crtend.o" "$CRT/crtn.o"
arm-linux-gnueabi-strip "$OUT/cpclient"

echo "=== checks"
readelf -d "$OUT/cpclient" | grep -E 'NEEDED|RPATH|RUNPATH'
readelf -l "$OUT/cpclient" | grep -o 'interpreter: [^]]*'
readelf -V "$OUT/cpclient" | sed -n '/.gnu.version_r/,$p' | grep -o 'Name: [A-Z_0-9.]*' | sort -u
# Every undefined symbol of cpclient and libCarPlayClient.so must be defined by the radio's libraries
# in the NEEDED closure, and every symbol version asked for must exist there.
python3 -I - "$OUT/cpclient" "$L" "$FWR/usr/lib" "$OL" <<'EOF'
import sys, os
from elftools.elf.elffile import ELFFile
exe, dirs = sys.argv[1], sys.argv[2:]
def find(n):
    for d in dirs:
        p = os.path.join(d, n)
        if os.path.exists(p): return p
    return None
def info(p):
    e = ELFFile(open(p, 'rb'))
    need = [t.needed for t in e.get_section_by_name('.dynamic').iter_tags() if t.entry.d_tag == 'DT_NEEDED']
    ds = e.get_section_by_name('.dynsym'); vs = e.get_section_by_name('.gnu.version')
    vd = e.get_section_by_name('.gnu.version_d'); vr = e.get_section_by_name('.gnu.version_r')
    vnames = {}
    if vd:
        for v, aux in vd.iter_versions():
            vnames[v['vd_ndx']] = next(aux).name
    if vr:
        for v, auxs in vr.iter_versions():
            for a in auxs: vnames[a['vna_other']] = a.name
    defs, und = {}, []
    for i, s in enumerate(ds.iter_symbols()):
        if not s.name: continue
        ver = None
        if vs:
            idx = vs.get_symbol(i)['ndx']
            if isinstance(idx, int): ver = vnames.get(idx & 0x7fff)
        if s['st_shndx'] == 'SHN_UNDEF':
            if s['st_info']['bind'] != 'STB_WEAK': und.append((s.name, ver))
        else: defs.setdefault(s.name, set()).add(ver)
    return need, defs, und
seen, order, todo = {}, [], [exe]
while todo:
    p = todo.pop(0)
    if p in seen: continue
    seen[p] = info(p); order.append(p)
    for n in seen[p][0]:
        q = find(n)
        if q is None: print('MISSING library', n, 'needed by', os.path.basename(p)); sys.exit(1)
        todo.append(os.path.realpath(q) if os.path.islink(q) else q)
alldefs = {}
for p in order:
    for n, vs in seen[p][1].items(): alldefs.setdefault(n, set()).update(vs)
bad = 0
for p in order:
    base = os.path.basename(p)
    if base not in ('cpclient', 'libCarPlayClient.so'): continue
    for n, ver in seen[p][2]:
        if n not in alldefs: print('UNRESOLVED', base, n); bad += 1
        elif ver and ver not in alldefs[n]: print('BAD VERSION', base, n + '@' + ver, 'have', alldefs[n]); bad += 1
print('library closure:', ' '.join(os.path.basename(p) for p in order[1:]))
print('symbol check:', 'OK' if not bad else '%d problems' % bad)
sys.exit(1 if bad else 0)
EOF
ls -l "$OUT/cpclient"
