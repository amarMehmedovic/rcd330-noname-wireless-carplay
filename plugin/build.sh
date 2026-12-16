#!/bin/bash
# Builds the dual-mode device plug-in for the radio (ARM EABI softfp, glibc 2.13): build/plugin/wcpdev.so,
# build/plugin/wcpbind, and copies plugin/wcp-radio-hook.sh next to them. Run inside the build container:
#
#   docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro -w /work rcd330-build plugin/build.sh
#
# The radio's libraries are only linked against, from your update (FW=/fw/<5614 update>.tar, default the first
# /fw/*5614*.tar) or, without it, from the emulator's unpacked file system. They are unpacked to a temporary
# folder; nothing from the radio is written into the repo or into build/plugin. Does not touch the emulator.
# See docs/design/dual-mode-plugin.md. Nothing built here has run on the real radio.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HERE=$ROOT/plugin
OUT=$ROOT/build/plugin
FWR=$(mktemp -d /tmp/wcpdev-fw.XXXXXX)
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
L=$FWR/lib; UL=$FWR/usr/lib; OL=$FWR/opt/lib
# the stage's /usr/lib holds absolute symlinks into /opt/lib; resolve by name instead
pick() { for d in "$OL" "$UL" "$L"; do [ -f "$d/$1" ] && [ ! -L "$d/$1" -o -e "$d/$1" ] && { echo "$d/$1"; return; }; done
         for d in "$OL" "$UL" "$L"; do [ -L "$d/$1" ] && { t=$(readlink "$d/$1"); [ -f "$FWR$t" ] && { echo "$FWR$t"; return; }; }; done
         echo "missing $1 in the update" >&2; exit 1; }
STOCK=$(pick libCarPlayPlatformDevice.so)

# The wrapper's DT_NEEDED must be the stock plug-in's, in the same order, plus libdl at the end: carplay_App
# links the plug-in directly (unused), so this keeps its library closure as stock.
STOCK_NEEDED=$(readelf -d "$STOCK" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
echo "stock NEEDED: $(echo $STOCK_NEEDED)"
LIBS=
for n in $STOCK_NEEDED libdl.so.2; do LIBS="$LIBS $(pick $n)"; done

CC=arm-linux-gnueabi-gcc-9
CRT=/usr/arm-linux-gnueabi/lib
GCCLIB=$(dirname "$($CC -print-libgcc-file-name)")
# Ubuntu's headers are glibc 2.39: 32-bit time/off_t, no fortify/stack protector, so only 2.13-era symbols.
CFLAGS="-O2 -Wall -Wextra -Wno-unused-parameter -march=armv7-a -mfpu=vfpv3 -mfloat-abi=softfp -marm \
 -fno-stack-protector -U_FORTIFY_SOURCE -U_TIME_BITS -U_FILE_OFFSET_BITS -D_GNU_SOURCE"

# wcpdev.so: no crt files (no constructors), soname as stock, only the 11 entry points exported
$CC $CFLAGS -fPIC -fvisibility=hidden -c -o "$FWR/wcpdev.o" "$HERE/wcpdev.c"
$CC -shared -nostdlib -o "$OUT/wcpdev.so" -Wl,-soname,libCarPlayPlatformDevice.so \
    -Wl,--no-as-needed -Wl,--hash-style=both -Wl,-z,defs -Wl,-rpath-link,"$OL":"$UL":"$L" \
    "$FWR/wcpdev.o" $LIBS -lgcc
arm-linux-gnueabi-strip --strip-unneeded "$OUT/wcpdev.so"

# wcpbind: a small program against the radio's glibc, like test/full-emulator/phase3/apclient. It refuses a
# wrapper that is not byte for byte the wcpdev.so just built (size + SHA-256, baked in here, after the strip),
# and a stock plug-in that is not the one in your update file (its size and the revision string it carries,
# read from the file here: nothing of the radio's is written into the repository).
STOCK_SIZE=$(stat -c %s "$STOCK")
STOCK_REV=$(strings -n 8 "$STOCK" | sed -n 's/^\$Revision: \([A-Za-z0-9_.-]*\) \$$/\1/p')
[ -n "$STOCK_REV" ] && [ "$(echo "$STOCK_REV" | wc -l)" = 1 ] || { echo "stock plug-in: expected exactly one revision string" >&2; exit 1; }
W_SIZE=$(stat -c %s "$OUT/wcpdev.so")
W_SHA=$(sha256sum "$OUT/wcpdev.so" | cut -d' ' -f1)
echo "wcpbind built for: stock $STOCK_SIZE bytes, its revision string; wrapper $W_SIZE bytes, sha256 $W_SHA"
$CC $CFLAGS -fno-pie -DWCP_STOCK_SIZE="$STOCK_SIZE" -DWCP_STOCK_REV="\"$STOCK_REV\"" -DWCP_WRAPPER_SIZE="$W_SIZE" \
    -DWCP_WRAPPER_SHA256="\"$W_SHA\"" -c -o "$FWR/wcpbind.o" "$HERE/wcpbind.c"
$CC -nostdlib -no-pie -o "$OUT/wcpbind" \
    -Wl,--dynamic-linker=/lib/ld-linux.so.3 -Wl,--hash-style=both -Wl,-rpath-link,"$L" \
    "$CRT/crt1.o" "$CRT/crti.o" "$GCCLIB/crtbegin.o" "$FWR/wcpbind.o" "$L/libc.so.6" \
    -lgcc "$GCCLIB/crtend.o" "$CRT/crtn.o"
arm-linux-gnueabi-strip "$OUT/wcpbind"
install -m 755 "$HERE/wcp-radio-hook.sh" "$OUT/wcp-radio-hook.sh"

echo "=== checks"
fail() { echo "CHECK FAILED: $*" >&2; exit 1; }
W=$OUT/wcpdev.so
readelf -d "$W" | grep -E 'NEEDED|SONAME|RPATH|RUNPATH|INIT|FINI|TEXTREL'
GOT_NEEDED=$(readelf -d "$W" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
[ "$(echo $GOT_NEEDED)" = "$(echo $STOCK_NEEDED libdl.so.2)" ] || fail "NEEDED differs from stock + libdl"
readelf -d "$W" | grep -qE '\((INIT|FINI|INIT_ARRAY|FINI_ARRAY|TEXTREL|RPATH|RUNPATH)\)' && fail "constructor/destructor/TEXTREL/RPATH present"
# (linker section markers such as _edata/__bss_start are left out: every library has them, the stock one too)
MARKS='^(_edata|_end|__end__|_bss_end__|__bss_end__|__bss_start|__bss_start__)$'
EXP=$(arm-linux-gnueabi-nm -D --defined-only "$W" | awk '$2 !~ /^[Aa]$/ {print $3}' | grep -vE "$MARKS" | sort | tr '\n' ' ')
echo "exported: $EXP"
WANT="CarPlayDeviceActivateNetwork CarPlayDeviceCloseIAP2 CarPlayDeviceGetInfo CarPlayDeviceGetUSBMode CarPlayDeviceOpenIAP2 CarPlayDeviceSendRoleSwitchCmd CarPlayDeviceSetUSBMode CarPlayDeviceStartBonjour CarPlayDeviceStopBonjour CarPlayPlatformDeviceDeInit CarPlayPlatformDeviceInit "
[ "$EXP" = "$WANT" ] || fail "exports are not exactly the 11 entry points"
# The stock plug-in's own symbols must not be shadowed by anything we export (it resolves them globally first).
for s in $(arm-linux-gnueabi-nm -D --defined-only "$STOCK" | awk '$2 !~ /^[Aa]$/ {print $3}' | grep -vE "$MARKS"); do
    case " $WANT" in *" $s "*) ;; *) echo " $EXP" | grep -q " $s " && fail "wrapper exports stock-internal $s";; esac
done
strings "$W" | grep -q '^WCPDEV-WRAPPER-1 /tmp/wcp/stock/libCarPlayPlatformDevice.so$' || fail "marker"
# The forwarders log after the call, so they are not tail calls. That is exact anyway: libCarPlayPlatform.so
# passes only r0..r3 to every slot except Init (push {r3,lr}; blx), and Init is forwarded with all 5 arguments.
arm-linux-gnueabi-objdump -d "$W" > "$FWR/w.dis"
awk '$2 ~ /^<CarPlayPlatformDeviceInit(@@Base)?>:$/ {on=1; next} on && /^$/ {exit} on' "$FWR/w.dis" | grep -q 'blx' \
    || fail "Init has no indirect call"
# every undefined symbol must exist, with its version, in the radio's libraries (NEEDED closure)
python3 -I - "$W" "$OUT/wcpbind" -- "$OL" "$UL" "$L" <<'EOF'
import sys, os
from elftools.elf.elffile import ELFFile
i = sys.argv.index('--'); targets, dirs = sys.argv[1:i], sys.argv[i + 1:]
def find(n):
    for d in dirs:
        p = os.path.join(d, n)
        if os.path.exists(p): return p
        if os.path.islink(p):
            q = os.path.join(os.path.dirname(dirs[0]), '..', os.readlink(p).lstrip('/'))
            if os.path.exists(q): return q
    return None
def info(p):
    e = ELFFile(open(p, 'rb'))
    need = [t.needed for t in e.get_section_by_name('.dynamic').iter_tags() if t.entry.d_tag == 'DT_NEEDED']
    ds = e.get_section_by_name('.dynsym'); vs = e.get_section_by_name('.gnu.version')
    vd = e.get_section_by_name('.gnu.version_d'); vr = e.get_section_by_name('.gnu.version_r')
    vn = {}
    if vd:
        for v, aux in vd.iter_versions(): vn[v['vd_ndx']] = next(aux).name
    if vr:
        for v, auxs in vr.iter_versions():
            for a in auxs: vn[a['vna_other']] = a.name
    defs, und = {}, []
    for k, s in enumerate(ds.iter_symbols()):
        if not s.name: continue
        ver = None
        if vs:
            ix = vs.get_symbol(k)['ndx']
            if isinstance(ix, int): ver = vn.get(ix & 0x7fff)
        if s['st_shndx'] == 'SHN_UNDEF':
            if s['st_info']['bind'] != 'STB_WEAK': und.append((s.name, ver))
        else: defs.setdefault(s.name, set()).add(ver)
    return need, defs, und
bad = 0
for t in targets:
    seen, order, todo = {}, [], [t]
    while todo:
        p = todo.pop(0)
        if p in seen: continue
        seen[p] = info(p); order.append(p)
        for n in seen[p][0]:
            q = find(n)
            if q is None: print('MISSING library', n, 'needed by', os.path.basename(p)); sys.exit(1)
            todo.append(q)
    alld = {}
    for p in order[1:]:
        for n, v in seen[p][1].items(): alld.setdefault(n, set()).update(v)
    for n, ver in seen[t][2]:
        if n not in alld: print('UNRESOLVED', os.path.basename(t), n); bad += 1
        elif ver and ver not in alld[n]: print('BAD VERSION', os.path.basename(t), n + '@' + ver); bad += 1
    print(os.path.basename(t), 'versions:', ' '.join(sorted({v for _, v in seen[t][2] if v})), '- closure ok' if not bad else '')
sys.exit(1 if bad else 0)
EOF
ls -l "$OUT"
echo "build OK (build machine only; nothing here has run on the radio)"
