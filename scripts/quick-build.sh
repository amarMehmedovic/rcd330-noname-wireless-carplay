#!/bin/bash
# Quick WCPFULL build for car iterations (owner's OK, 16 Dec 2026). Builds only WCPFULL (and the WCPTEST8 intermediate it
# is made from) from the programs already in build/out, rebuilding a program only when its sources changed, runs the
# rehearsal sections asked for, and puts the package in flash/ only if the build number was raised for a new payload.
# The full build (scripts/build-all.sh) stays the reference; see BRIEF.local.md "When a full run is required".
#
# On the Mac, from the repo (it starts the rcd330-build container itself; inside the container it runs directly):
#   scripts/quick-build.sh --check watch,archive,diag   build, rehearse those sections (~70 s in all), then flash/
#   scripts/quick-build.sh --full                  build, the whole rehearsal (~9 min), then flash/
#   scripts/quick-build.sh --check watch --no-flash --out build/quick-try    build and check only
#   scripts/quick-build.sh --status                which programs are up to date, then stop
# Options:
#   --check <sections>  rehearsal sections (package/rehearse.sh, header: install remove lines boot watch archive diag
#                       realbin wifi ssh nodongle length standby phones package full space report; groups run, wcpfull)
#   --full              the whole rehearsal (required when full_after.sh, after_install.sh or the install path change)
#   --no-flash          nothing goes to build/packages or flash/ (package/WCPFULL_BUILD is put back as it was whenever
#                       nothing goes to flash/)
#   --out <dir>         staging folder (default build/quick; in the build volume)
#   --adopt <names|all> record the programs' current sources as matching their current outputs (only when you know
#                       they do, e.g. right after scripts/build-all.sh ran that stage); names below
#   --status            show the programs' state and stop
# Programs (sources -> output in build/out; "rebuilt" = this script rebuilds it, "refused" = run the full stage):
#   wcpd      wcpd/ (not codec/, target/)              -> wcpd-audio               rebuilt (build-all.sh wcpd_audio)
#   codec     wcpd/codec/                              -> build/codecs/arm/lib/libwcpcodec.a   refused (codecs wcpd_audio)
#   vmf       radio/vmf/, glibc213_compat.c            -> wcp-vmf                  rebuilt (build-all.sh radioparts)
#   plugin    plugin/ (not test/)                      -> plugin/wcpdev.so, wcpbind   rebuilt (radioparts)
#   userland  userland/busybox*.config, hostapd.config, tools/wcp-eject, tools/rtk-btfw
#                                                      -> busybox, hostapd, wcp-eject, rtk-btfw   refused (userland)
#   dropbear  userland/dropbear-*                      -> dropbearmulti            refused (dropbear)
#   kernel    kernel/ (config-modules, patches, tools) -> modules/*.ko             refused (radio kernel driver)
# The state is kept in build/quick-stamps.txt: per program a hash of its sources and of its outputs. A program without
# a line there counts as up to date only if no source file is newer than its outputs (then its line is written).
# Markdown files are not counted as sources.
#
# Gate for flash/ (the WCPFULL_BUILD payload logic of package/build_full.py): build_full.py records the payload first
# built under a build number and warns when a later build differs. This script refuses flash/ on that warning (raise
# the number with scripts/bump-build.sh first), and also when flash/ holds a WCPFULL with the same number but other bytes.
# flash/ also needs a rehearsal (--check or --full) with no FAIL. The WCPFULL it replaces is kept in build/packages/old/
# (the volume's). On success WCPFULL + WCPTEST8 also go to build/packages: the volume's and the Mac's own copy.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ "$ROOT" != /work ]; then   # on the Mac: the same command inside the build container
    # (the Mac's own build/packages, which the native emulator kit's "emu.sh state" reads, is mounted as /mac-packages)
    mkdir -p "$ROOT/build/packages"
    exec docker run --rm --tmpfs /small:size=80m,exec -v "$ROOT":/work -v rcd330-build:/work/build -v "$HOME/rcd330":/fw:ro \
        -v "$ROOT/build/packages":/mac-packages -e FW="${FW:-}" -e RDEBUG="${RDEBUG:-}" -w /work rcd330-build bash scripts/quick-build.sh "$@"
fi
cd /work
T0=$(date +%s)
CHECK=; FULL=; FLASH=1; STG=build/quick; ADOPT=; STATUS=
while [ $# -gt 0 ]; do
    case "$1" in
    --check) CHECK=${2:?--check needs sections}; shift ;;
    --full) FULL=1 ;;
    --no-flash) FLASH= ;;
    --out) STG=${2:?--out needs a folder}; shift ;;
    --adopt) ADOPT=${2:?--adopt needs names or all}; shift ;;
    --status) STATUS=1 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "unknown option $1 (--help)" >&2; exit 2 ;;
    esac
    shift
done
[ -z "$CHECK" ] || [ -z "$FULL" ] || { echo "--check or --full, not both" >&2; exit 2; }
STG=$(realpath -m "$STG")   # the staging folder's *.tar are deleted first: never one of these places
case "$STG/" in /work/flash/*|/work/build/packages/*|/mac-packages/*|/fw/*|/work/|/work/build/|/) echo "--out: not $STG" >&2; exit 2 ;; esac
FW=${FW:-$(ls /fw/*5614*.tar 2>/dev/null | head -n1)}
[ -f "$FW" ] || { echo "no 5614 update file (FW=... or ~/rcd330/*5614*.tar)" >&2; exit 1; }
export FW
NAME=std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
N8=std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar
O=build/out
STAMPS=build/quick-stamps.txt
el() { echo "$(( $(date +%s) - T0 )) s"; }
say() { echo "quick-build: $*"; }

# ---- the programs: name | sources | outputs | how to bring it up to date
comp_src() {
    case "$1" in
    wcpd) echo wcpd ;; codec) echo wcpd/codec ;; vmf) echo radio/vmf test/full-emulator/glibc213_compat.c ;;
    plugin) echo plugin ;; userland) echo userland/busybox.config userland/busybox-full-emulator.config userland/hostapd.config tools/wcp-eject tools/rtk-btfw ;;
    dropbear) echo userland/dropbear-localoptions.h userland/dropbear-keydir-perms.patch ;;
    kernel) echo kernel/config-modules kernel/patches kernel/tools kernel/linux-commit.txt kernel/rtl8821cu-commit.txt ;;
    esac
}
comp_out() {
    case "$1" in
    wcpd) echo $O/wcpd-audio ;; codec) echo build/codecs/arm/lib/libwcpcodec.a ;; vmf) echo $O/wcp-vmf ;;
    plugin) echo $O/plugin/wcpdev.so $O/plugin/wcpbind ;;
    userland) echo $O/busybox $O/hostapd $O/wcp-eject $O/rtk-btfw build/busybox-full-emulator/busybox ;;
    dropbear) echo $O/dropbearmulti ;;
    kernel) echo $O/modules/*.ko ;;
    esac
}
comp_fix() {
    case "$1" in
    wcpd) echo "rebuild wcpd_audio" ;; vmf|plugin) echo "rebuild radioparts" ;;
    codec) echo "refuse codecs wcpd_audio" ;; userland) echo "refuse userland" ;; dropbear) echo "refuse dropbear" ;;
    kernel) echo "refuse radio kernel driver" ;;
    esac
}
COMPS="wcpd codec vmf plugin userland dropbear kernel"
srcfiles() { # the program's source files, sorted (no target/, no test/ of the plug-in, no codec/ for wcpd, no .md)
    local excl=; [ "$1" = wcpd ] && excl=wcpd/codec
    { find $(comp_src "$1") -type f ! -path '*/target/*' ! -path 'plugin/test/*' ! -name '*.md' ! -name '.DS_Store' \
        ! -path '*/__pycache__/*' 2>/dev/null || true; } | { if [ -n "$excl" ]; then grep -v "^$excl/" || true; else cat; fi; } | LC_ALL=C sort
}
srchash() { srcfiles "$1" | while IFS= read -r f; do printf '%s  %s\n' "$(sha256sum < "$f" | cut -c1-64)" "$f"; done | sha256sum | cut -c1-64; }
outhash() { local f; for f in $(comp_out "$1"); do [ -f "$f" ] || { echo missing; return; }; done
            sha256sum $(comp_out "$1") | sha256sum | cut -c1-64; }
stampof() { [ -f $STAMPS ] && awk -v n="$1" '$1==n {print $2, $3}' $STAMPS || true; }
record() { local s o; s=$(srchash "$1"); o=$(outhash "$1"); touch $STAMPS
           awk -v n="$1" '$1!=n' $STAMPS > $STAMPS.new; echo "$1 $s $o $(date -u +%Y-%m-%dT%H:%MZ)" >> $STAMPS.new; mv $STAMPS.new $STAMPS; }
# state of one program: ok | adopt (no line yet, nothing newer: line written) | stale:<reason>
state() {
    local c=$1 st s o newer f
    o=$(outhash "$c"); [ "$o" != missing ] || { echo "stale:output missing ($(comp_out "$c"))"; return; }
    st=$(stampof "$c")
    if [ -z "$st" ]; then
        newer=
        for f in $(comp_out "$c"); do newer="$newer$(srcfiles "$c" | while IFS= read -r s; do if [ "$s" -nt "$f" ]; then echo " $s"; fi; done)"; done
        if [ -z "$newer" ]; then record "$c"; echo adopt; else echo "stale:no stamp yet and newer than the output:$(echo $newer | tr ' ' '\n' | sort -u | head -n 5 | tr '\n' ' ')"; fi
        return
    fi
    s=$(srchash "$c")
    [ "$s" = "${st%% *}" ] || { echo "stale:sources changed since the stamp"; return; }
    [ "$o" = "${st##* }" ] || { echo "stale:output changed since the stamp (rebuilt by hand? --adopt $c if it is right)"; return; }
    echo ok
}
if [ -n "$ADOPT" ]; then
    for c in $( [ "$ADOPT" = all ] && echo $COMPS || echo "$ADOPT" | tr ',' ' '); do
        case " $COMPS " in *" $c "*) ;; *) echo "--adopt: unknown program $c ($COMPS)" >&2; exit 2 ;; esac
        [ "$(outhash "$c")" != missing ] || { echo "--adopt $c: its output is missing" >&2; exit 1; }
        record "$c"; say "adopted $c (its current sources recorded as matching build/out)"
    done
fi
say "programs:"
REBUILD=; REFUSE=
for c in $COMPS; do
    st=$(state "$c"); fix=$(comp_fix "$c")
    case "$st" in
    ok) echo "  $c: up to date (reused)" ;;
    adopt) echo "  $c: up to date (no stamp yet; no source newer than the output: stamp written)" ;;
    stale:*) echo "  $c: ${st#stale:} -> ${fix%% *} ${fix#* }"
             case "$fix" in rebuild*) case " $REBUILD " in *" ${fix#rebuild }:"*) ;; *) REBUILD="$REBUILD ${fix#rebuild }:$c" ;; esac ;;
                            *) REFUSE="$REFUSE $c(scripts/build-all.sh ${fix#refuse })" ;; esac ;;
    esac
done
[ -z "$STATUS" ] || exit 0
[ -z "$REFUSE" ] || { echo "quick-build: REFUSED: these need a full stage first (expensive, not done here):$REFUSE" >&2
                      echo "  run it in the container (FW=/fw/<5614 update>.tar scripts/build-all.sh <stage>), then --adopt <name>" >&2; exit 1; }
for r in $REBUILD; do
    stage=${r%%:*}
    say "rebuilding: build-all.sh $stage ($(el))"
    scripts/build-all.sh "$stage"
    case "$stage" in wcpd_audio) record wcpd ;; radioparts) record vmf; record plugin ;; esac
done

# ---- the packages, in the staging folder
# build_full.py records the payload in package/WCPFULL_BUILD at the first build under a new number. That record is kept
# only when this build goes to flash/: on every other exit the file is put back as it was (a failed or trial build
# must not take the number, or the fixed build would be refused as "payload differs").
mkdir -p "$STG"; rm -f "$STG"/std_plus_pss-6.5inch_*.tar "$STG"/build_full.out "$STG"/rehearse.log
cp package/WCPFULL_BUILD "$STG/WCPFULL_BUILD.before"
PROMOTED=
keepbuild() {
    [ -n "$PROMOTED" ] || cmp -s package/WCPFULL_BUILD "$STG/WCPFULL_BUILD.before" || {
        cp "$STG/WCPFULL_BUILD.before" package/WCPFULL_BUILD; say "package/WCPFULL_BUILD put back as it was (nothing went to flash/)"; }
}
trap keepbuild EXIT
say "building WCPTEST8 (intermediate) + WCPFULL in $STG ($(el))"
python3 -I package/build.py "$FW" $O "$STG" > "$STG/build.out" 2>&1 || { cat "$STG/build.out"; exit 1; }
set +e; python3 -I package/build_full.py "$FW" "$STG/$N8" "$STG" > "$STG/build_full.out" 2>&1; brc=$?; set -e
{ grep -v '^!!!!' "$STG/build_full.out" || true; } | sed 's/^/  /'
[ "$brc" = 0 ] || { say "build_full.py failed (status $brc)"; exit 1; }
BN=$(sed -n 1p package/WCPFULL_BUILD)
SHA=$(sha256sum "$STG/$NAME" | cut -c1-64)
if grep -q "^WARNING: the payload differs" "$STG/build_full.out"; then GATE=bump
elif grep -q "^build number W$BN: payload .* recorded" "$STG/build_full.out"; then GATE=new
elif grep -q "^build number W$BN (same payload as first built)" "$STG/build_full.out"; then GATE=same
else GATE=unknown; fi
say "WCPFULL $SHA  build W$BN (mark 5614-W$BN); payload vs package/WCPFULL_BUILD: $(case $GATE in bump) echo "DIFFERS from the one first built as W$BN: run scripts/bump-build.sh before this goes to the car" ;; new) echo "new number, payload recorded" ;; same) echo "the same payload as first built as W$BN" ;; *) echo "not understood" ;; esac) ($(el))"

# ---- the build-number gate for flash/, before the rehearsal (a forgotten bump should not cost a rehearsal)
F=flash/$NAME; FSHA=; FBN=
if [ -n "$FLASH" ]; then
    case "$GATE" in
    new|same) ;;
    bump) say "NOT for flash/: the payload differs from the one first built as W$BN; run scripts/bump-build.sh, then build again"; exit 1 ;;
    *) say "NOT for flash/: build_full.py's build-number line not understood (see $STG/build_full.out)"; exit 1 ;;
    esac
    if [ -f "$F" ]; then
        FSHA=$(sha256sum "$F" | cut -c1-64)
        if [ "$FSHA" = "$SHA" ]; then say "flash/ already holds this WCPFULL ($SHA): nothing to copy, no rehearsal ($(el))"; exit 0; fi
        FBN=$(tar -xOf "$F" script/after_app_update.sh 2>/dev/null | sed -n 's/^BUILD=//p' | head -n 1)
        [ "$FBN" != "$BN" ] || { say "NOT for flash/: it holds another WCPFULL with the same build number W$BN ($FSHA); run scripts/bump-build.sh"; exit 1; }
    fi
fi

# ---- rehearsal (package/rehearse.sh, on the staging folder's packages)
RH=none
if [ -n "$FULL$CHECK" ]; then
    say "rehearsal: ${CHECK:+sections $CHECK}${FULL:+full} ($(el))"
    R0=$(date +%s)
    set +e
    PKG="$STG" RONLY="${CHECK//,/ }" sh package/rehearse.sh > "$STG/rehearse.log" 2>&1; rrc=$?
    set -e
    nf=$(grep -c '^FAIL' "$STG/rehearse.log" || true); np=$(grep -c '^PASS' "$STG/rehearse.log" || true)
    { grep '^FAIL\|^section times\|^PARTIAL\|^ALL REHEARSAL\|CHECK(S) FAILED' "$STG/rehearse.log" || true; } | sed 's/^/  /'
    if [ "$nf" = 0 ] && { [ -n "$CHECK" ] && [ $rrc = 0 ] || grep -q '^ALL REHEARSAL CHECKS PASSED$' "$STG/rehearse.log"; }; then RH=pass; else RH=fail; fi
    say "rehearsal: $RH ($np PASS, $nf FAIL, $(( $(date +%s) - R0 )) s; log $STG/rehearse.log)"
fi

# ---- flash/
if [ -z "$FLASH" ]; then
    say "--no-flash: nothing copied; the package is $STG/$NAME ($(el) in all)"; exit 0
fi
[ "$RH" = pass ] || { say "NOT copied to flash/: needs a rehearsal with no FAIL (--check <sections> or --full)"; exit 1; }
if [ -n "$FSHA" ]; then
    mkdir -p build/packages/old
    K=build/packages/old/WCPFULL-W${FBN:-unknown}-${FSHA:0:8}-was-in-flash.tar
    [ -f "$K" ] || { cp "$F" "$K"; say "the WCPFULL that was in flash/ (W${FBN:-?}, ${FSHA:0:16}...) kept as $K"; }
fi
cp "$STG/$NAME" "$STG/$N8" build/packages/
[ ! -d /mac-packages ] || cp "$STG/$NAME" "$STG/$N8" /mac-packages/   # the Mac's build/packages (native emulator kit)
cp "$STG/$NAME" flash/
touch flash/SHA256SUMS; grep -v "  $NAME\$" flash/SHA256SUMS > flash/SHA256SUMS.new || true
(cd flash && sha256sum "$NAME") >> flash/SHA256SUMS.new; mv flash/SHA256SUMS.new flash/SHA256SUMS
PROMOTED=1
say "flash/$NAME = W$BN, sha256 $SHA (SHA256SUMS updated; WCPFULL + WCPTEST8 also in build/packages, the volume's and the Mac's) ($(el) in all)"
