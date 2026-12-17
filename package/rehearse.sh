#!/bin/sh
# Build-machine rehearsal of WCPFULL (the only install package), WCPPHONES and WCPPHONESREMOVE (no radio,
# no emulator). The wireless install steps are run as WCPFULL's own after_app_update.sh, with a stand-in for the radio's
# after-script that ends with status 0 (the WCPFULL section below also runs the real one). WCPTEST8 is only the build
# intermediate WCPFULL takes opt/wcp and the steps from; it is checked only as that. Run inside the rcd330-build
# container; the scripts run under the package-era busybox sh (ARM, via the container's ARM user-mode emulation):
#
#   docker run --rm --tmpfs /small:size=80m,exec -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro \
#       -w /work rcd330-build sh package/rehearse.sh
#
# The --tmpfs gives a small real file system for the "too little room" checks of WCPFULL (without it they FAIL).
# WCPFULL's after-script takes our files from the package on the USB stick (/sysupdate/mntPoint/<package>, as the
# updater mounts it); here the stick is a folder in each test root holding a link to a small stand-in package with
# WCPFULL's wcp/ members only (all the script takes from it), or to WCPFULL itself.
#
# Uses the launch.sh and stdplus.ini from your update file as the radio's files (never written to the repo).
# Prints PASS/FAIL lines and the package listing and checksums.
#
# Quick mode: RONLY="<section> ..." (spaces or commas) runs only those sections, plus the setup they need from the
# sections before them (never their checks). Without RONLY everything runs, as always. A partial run never prints
# "ALL REHEARSAL CHECKS PASSED": it prints the sections it ran and its own tally, and exits 1 on a FAIL.
#   install   WCPFULL's after-script as the wireless install (fresh radio, failures, manifest checks)
#   lines     the two launch.sh lines
#   boot      boot.sh bind: watchdog, the RAM disk at /tmp/wcp
#   watch     run.sh: the watcher and the card handler, watching over time (marker, history, arming without a restart)
#   archive   run.sh: programs.tar.xz at the test boot's start (damaged, no RAM disk, boot.sh's RAM limit)
#   diag      boot.sh's trace, run.sh's diag lines, free-RAM limits
#   realbin   the package's own ARM busybox unpacking the archive, the real wcpd --load-log
#   wifi      run.sh: Wi-Fi password, stopping wcpd (TERM, 12 s, KILL)
#   ssh       run.sh: SSH (keys only)
#   nodongle  run.sh without the dongle (the full test time, the load log, card writes)
#   length    the test's length (5 minutes, wcp-minutes.txt)
#   standby   the standby grace time
#   dongle    W008: Wi-Fi country, hostapd's country/Apple element and the W007 fallback, the dongle trip log, the
#             driver CD ejected during the test
#   phones    WCPPHONES: install/remove orders, failures, the pwr_agent line, check.sh
#   package   the WCPPHONES package contents, WCPFULL's members
#   full      WCPFULL member by member, its after-script (radio's script first, reflash, marks, failures)
#   space     WCPFULL's space check on a real small file system (needs the --tmpfs /small)
#   report    WCPFULL's read-only system report in wcp-install.txt
# Groups: run = watch archive diag realbin wifi ssh nodongle length standby dongle; wcpfull = install full space report.
#   docker run ... -e RONLY="run boot" ... sh package/rehearse.sh
# PKG=<folder> takes every package from there (default build/packages; scripts/build/quick-build.sh points it at its
# staging folder); P8, PF, PR name single packages. Each section's time is printed at the end.
set -u
FW=${FW:-$(ls /fw/*5614*.tar | head -n1)}
PKG=${PKG:-build/packages}
P8=${P8:-$PKG/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar}      # build intermediate only
PF=${PF:-$PKG/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar}
[ -f $PF ] || { echo "FAIL no $PF (scripts/build/build-all.sh package)"; exit 1; }
# RSHELL=<busybox> (opt-in): our scripts run under that busybox's sh, with its applets as the commands (e.g. the
# radio's own version, 1.20.2, built from source: build/bb120/src/busybox-1.20.2/busybox). The stand-in programs
# keep the default busybox (OBBX). Default: unchanged.
BBX=${RSHELL:-build/busybox-full-emulator/busybox}; OBBX=build/busybox-full-emulator/busybox
[ -z "${RSHELL:-}" ] || echo "== RSHELL: our scripts under $($BBX 2>&1 | head -n 1)"
W=$(mktemp -d /tmp/rehearse8.XXXXXX)
trap 'rm -rf "$W"' EXIT
# the busybox applets as commands; stubs (no-op sleep, insmod, reboot ...) come first where a test asks
mkdir -p $W/bb $W/stubs
for a in $($BBX --list); do ln -s "$PWD/$BBX" $W/bb/$a; done
for c in insmod dmesg reboot; do printf '#!/bin/sh\necho "$0 $*" >> %s/stub-calls\nexit 0\n' "$W" > $W/stubs/$c; done
# mount: "mount -t tmpfs ... <dir>" (our RAM disk) is modelled by a line in <root>/proc/mounts, which is all boot.sh and
# run.sh look at; it also notes whether the folder was empty. With $W/no-mount it does nothing and still exits 0 (as the
# emulator's mount shim can). Also used where the scripts run without the other stubs ($W/mstub).
# "mount -o remount,rw|ro /" (run.sh's write windows on the radio's read-only root file system) is modelled by the "/"
# lines of <root>/proc/mounts, which is all run.sh reads; $W/no-remount: the root cannot be made writable (status 1);
# $W/ro-stuck: it cannot be made read-only again.
cat > $W/stubs/mount <<'EOF'
#!/bin/sh
echo "$0 $*" >> @W@/stub-calls
case " $* " in
*" -o remount,rw / "*|*" -o remount,ro / "*)
    [ -e @W@/no-remount ] && { echo "mount: permission denied" >&2; exit 1; }
    case "$*" in *remount,ro*) o=ro; [ -e @W@/ro-stuck ] && { echo "mount: / is busy" >&2; exit 1; } ;; *) o=rw ;; esac
    sed -i "s#^\([^ ]* / [^ ]* \)r[ow]#\1$o#" $R/proc/mounts ;;
*" -t tmpfs "*)
    for d in "$@"; do :; done
    echo "tmpfs $d empty=$([ -z "$(ls -A "$d" 2>/dev/null)" ] && echo yes || echo no)" >> @W@/mount-calls
    [ -e @W@/no-mount ] || echo "wcp $d tmpfs rw,relatime,size=24576k,mode=755 0 0" >> $R/proc/mounts ;;
esac
exit 0
EOF
sed -i "s#@W@#$W#g" $W/stubs/mount
mkdir -p $W/mstub; ln -s $W/stubs/mount $W/mstub/mount
printf '#!/bin/sh\necho "sleep $*" >> %s/sleep-calls\nexit 0\n' "$W" > $W/stubs/sleep
# (1.36.1's sh has sleep built in, so this stand-in is never reached there; an older busybox (RSHELL, 1.20.2) has
# no built-in sleep: then the stand-in sleeps for real, as the built-in does)
[ -z "${RSHELL:-}" ] || printf '#!/bin/sh\necho "sleep $*" >> %s/sleep-calls\nexec %s sleep "$@"\n' "$W" "$PWD/$OBBX" > $W/stubs/sleep
chmod +x $W/stubs/*
SH="$PWD/$BBX sh"
BBPATH=$W/bb
fails=0
ok() { echo "PASS $*"; passes=$((passes+1)); }
bad() { echo "FAIL $*"; fails=$((fails+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; [ -z "${RDEBUG:-}" ] || { echo "  -- debug: mounts:"; sed 's/^/     /' $W/ra/proc/mounts 2>/dev/null
          echo "  -- stub-calls:"; tail -n 8 $W/stub-calls 2>/dev/null | sed 's/^/     /'; echo "  -- history:"; tail -n 5 $W/ra/opt/wcp/state/history.txt 2>/dev/null | sed 's/^/     /'
          echo "  -- card:"; ls $W/ra/card 2>/dev/null | tr '\n' ' '; echo; tail -n 6 $W/ra/card/wcp-status.txt 2>/dev/null | sed 's/^/     /'; tail -n 6 $W/ra/card/wcp-result.txt 2>/dev/null | sed 's/^/     /'; }; fi; }
sum() { sha256sum "$1" | cut -c1-16; }
# RONLY: the sections to run (see the top); RSEL empty = all of them
SECTIONS="install lines boot watch archive diag realbin wifi ssh nodongle length standby dongle phones package full space report"
RSEL=
for _s in $(echo "${RONLY:-}" | tr ',' ' '); do
    case "$_s" in
    run) RSEL="$RSEL watch archive diag realbin wifi ssh nodongle length standby dongle" ;;
    wcpfull) RSEL="$RSEL install full space report" ;;
    all) RSEL="$RSEL $SECTIONS" ;;
    *) case " $SECTIONS " in *" $_s "*) RSEL="$RSEL $_s" ;; *) echo "FAIL RONLY: unknown section '$_s' (sections: $SECTIONS; groups: run wcpfull all)"; exit 2 ;; esac ;;
    esac
done
[ -z "${RONLY:-}" ] || [ -n "$RSEL" ] || { echo "FAIL RONLY is set but names no section"; exit 2; }
issel() { [ -z "$RSEL" ] && return 0; case " $RSEL " in *" $1 "*) return 0 ;; esac; return 1; }
anysel() { for _x in "$@"; do issel $_x && return 0; done; return 1; }
_cur=; _t0=; STIMES=; passes=0
secend() { [ -z "$_cur" ] || STIMES="$STIMES $_cur=$(( $(date +%s) - _t0 ))s"; _cur=; }
sec() { issel $1 || return 1; secend; _cur=$1; _t0=$(date +%s); return 0; }   # a section starts (if selected)

NAME=std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
BN=$(sed -n 1p package/WCPFULL_BUILD); MKF=5614-W$BN                     # the version mark of this WCPFULL build
# the USB stick as WCPFULL's after-script finds it: <root>/sysupdate/mntPoint/<package> (a link) and the package's
# name in <root>/sysupdate/update_info.ini, as the updater leaves them
stick() { # $1 = root, $2 = package file ("" = a stick without it)
    rm -rf $1/sysupdate; mkdir -p $1/sysupdate/mntPoint
    printf '[Package]\nCURRENT_LANG=0\nPACK_NAME=%s\nPACK_STATUS=NEW\n' $NAME > $1/sysupdate/update_info.ini
    case "$2" in '') ;; /*) ln -s "$2" $1/sysupdate/mntPoint/$NAME ;; *) ln -s "$PWD/$2" $1/sysupdate/mntPoint/$NAME ;; esac
}
# a radio root with the radio's own files, as the updater leaves it before after_app_update.sh runs, with the
# package on its stick
newroot() { # $1 = dir, $2 = package on the stick ("" = none)
    rm -rf $1; mkdir -p $1/opt $1/pss1 $1/pss2 $1/tmp $1/proc/sys/kernel/random
    echo boot-1 > $1/proc/sys/kernel/random/boot_id
    tar -xOf "$FW" opt/launch.sh > $1/opt/launch.sh; chmod 755 $1/opt/launch.sh
    tar -xOf "$FW" opt/stdplus.ini > $1/pss1/stdplus.ini
    stick $1 "$2"
    echo "100.00 90.00" > $1/proc/uptime
    mem $1 600000 100000
}
mem() { printf 'MemTotal:      1000000 kB\nMemFree:        %s kB\nBuffers:           100 kB\nCached:         %s kB\n' $2 $3 > $1/proc/meminfo; }   # free RAM as run.sh/boot.sh read it
wfiles() { tar -xf $PS -C $1/opt wcp; }   # our files in <root>/opt/wcp as an install leaves them (run.sh, boot.sh checks)
# Stand-ins for the programs run.sh unpacks from programs.tar.xz: the archive is hash-checked, so a test that wants its
# own wcpd, hostapd ... puts it in <root>/xsrc and calls repack: a new archive (with its own manifest inside) and the
# matching line in <root>/opt/wcp/MANIFEST.sha256, as build.py makes them. The shipped run.sh has no switch for this.
repack() { # $1 = root
    (cd $1/xsrc && rm -f MANIFEST.sha256 && sha256sum * > ../xman && mv ../xman MANIFEST.sha256 && chmod 755 * && tar --format=ustar -cf - *) | xz -1 --check=crc32 > $1/opt/wcp/programs.tar.xz
    sed -i "s/^[0-9a-f]*  programs.tar.xz\$/$(sha256sum < $1/opt/wcp/programs.tar.xz | cut -c1-64)  programs.tar.xz/" $1/opt/wcp/MANIFEST.sha256
}
# a stand-in package with a damaged copy of our files: $1 runs in the unpacked wcp/ folder; makes $W/bad.tar
badstick() {
    rm -rf $W/bx; mkdir -p $W/bx; tar -xf $PS -C $W/bx; (cd $W/bx/wcp && eval "$1"); tar -cf $W/bad.tar -C $W/bx wcp; rm -rf $W/bx
}
run() { # $1 = root, $2 = script, rest = env
    _root=$1; _script=$2; shift 2
    env -i PATH=$W/mstub:$BBPATH R=$_root "$@" $SH $_script
}
tar -xOf "$FW" opt/launch.sh > $W/launch.orig
tar -xOf "$FW" opt/stdplus.ini > $W/ini.orig
tar -xf $P8 -C $W script/after_app_update.sh && mv $W/script/after_app_update.sh $W/install8.sh   # the intermediate's, compared below
tar -xOf $PF script/after_app_update.sh > $W/installF.sh                     # what the radio runs after a WCPFULL copy
printf '#!/bin/sh\nexit 0\n' > $W/after_app_update.stock.sh                 # stand-in for the radio's own after-script
mkdir -p $W/wx && tar -xf $PF -C $W/wx wcp && tar -cf $W/stick.tar -C $W/wx wcp && rm -rf $W/wx
PS=$W/stick.tar                                                              # stand-in package: WCPFULL's wcp/ members
# the radio's stdplus.ini as WCPFULL leaves it when nothing else changes: AP_VER 7.4.0.5 (W007: the plain VW update,
# 7.4.0.3, and WCPFULL, 7.4.0.4, are both accepted afterwards; the line VIPAP_VER=7.4.0.3 stays)
sed 's/^AP_VER=7\.4\.0\.3\r$/AP_VER=7.4.0.5\r/' $W/ini.orig > $W/ini.ap5

if sec install; then
echo "== install (fresh radio): WCPFULL's after-script, the radio's own one stood in (status 0)"
newroot $W/r1 $PS
run $W/r1 $W/installF.sh
check "launch.sh: exactly two lines of ours" '[ "$(grep -c /opt/wcp/ $W/r1/opt/launch.sh)" = 2 ]'
check "launch.sh: the radio's lines unchanged" '[ "$(grep -v /opt/wcp/ $W/r1/opt/launch.sh)" = "$(cat $W/launch.orig)" ]'
check "launch.sh: boot.sh line first, both end with &" '[ "$(grep /opt/wcp/ $W/r1/opt/launch.sh | cut -c1-22 | tr "\n" "|")" = "[ -f /pss2/wcp/bind-ne|[ -f /opt/wcp/run.sh ]|" ] && [ "$(grep /opt/wcp/ $W/r1/opt/launch.sh | grep -c "&$")" = 2 ]'
check "launch.sh: still executable" '[ -x $W/r1/opt/launch.sh ]'
check "saved copy = the radio's launch.sh, byte for byte" 'cmp -s $W/r1/opt/wcp/launch.sh.orig $W/launch.orig'
check "stdplus.ini: CUSTM_PQ/MQB = $MKF with \\r\\n" 'grep -q "^CUSTM_PQ=$MKF.$" $W/r1/pss1/stdplus.ini && grep -q "^CUSTM_MQB=$MKF.$" $W/r1/pss1/stdplus.ini'
check "stdplus.ini: AP_VER 7.4.0.3 -> 7.4.0.5 (VIPAP_VER kept), \\r\\n kept" 'grep -q "^AP_VER=7.4.0.5.$" $W/r1/pss1/stdplus.ini && grep -q "^VIPAP_VER=7.4.0.3.$" $W/r1/pss1/stdplus.ini'
check "stdplus.ini: only those three lines differ" '[ "$(diff $W/ini.orig $W/r1/pss1/stdplus.ini | grep -c "^[<>]")" = 6 ]'
check "files executable" '[ -x $W/r1/opt/wcp/boot.sh ] && [ -x $W/r1/opt/wcp/busybox ] && [ -x $W/r1/opt/wcp/plugin/wcpbind ]'
a=$(sum $W/r1/opt/launch.sh); b=$(sum $W/r1/pss1/stdplus.ini)
run $W/r1 $W/installF.sh
check "install twice: launch.sh unchanged" '[ "$(sum $W/r1/opt/launch.sh)" = "$a" ]'
check "install twice: stdplus.ini unchanged" '[ "$(sum $W/r1/pss1/stdplus.ini)" = "$b" ]'
echo "  launch.sh after install: ...$(tail -n 4 $W/r1/opt/launch.sh | od -c | tail -n 3 | head -n 2 | tr -s ' ')"

echo "== install failures leave the radio's files untouched"
newroot $W/r3 $PS
printf '#!/bin/sh\nexit 1\n' > $W/stubs/mv; chmod +x $W/stubs/mv
env -i PATH=$W/stubs:$BBPATH R=$W/r3 $SH $W/installF.sh
rm -f $W/stubs/mv
check "mv fails: launch.sh byte-identical" 'cmp -s $W/r3/opt/launch.sh $W/launch.orig'
check "mv fails: stdplus.ini byte-identical" 'cmp -s $W/r3/pss1/stdplus.ini $W/ini.orig'
check "mv fails: no temporary files left" '[ -z "$(ls $W/r3/opt/ | grep -E "\.(new|base)$")" ] && [ ! -f $W/r3/pss1/stdplus.ini.new ]'
newroot $W/r4 $PS
sed -i 1d $W/r4/opt/launch.sh; cp $W/r4/opt/launch.sh $W/launch.noshebang
run $W/r4 $W/installF.sh
check "launch.sh without #!/bin/sh: left alone" 'cmp -s $W/r4/opt/launch.sh $W/launch.noshebang'
newroot $W/r5 $PS
rm $W/r5/opt/launch.sh
run $W/r5 $W/installF.sh
check "no launch.sh: none created" '[ ! -e $W/r5/opt/launch.sh ]'

echo "== install: every file is checked against the manifest first (a full /opt can leave one short)"
check "the manifest lists every file of wcp/ but itself, with its SHA-256" '[ "$(tar -tf $PS | grep "^wcp/.*[^/]$" | grep -v MANIFEST.sha256 | sed "s#^wcp/##" | sort)" = "$(tar -xOf $PS wcp/MANIFEST.sha256 | cut -c67- | sort)" ] && (cd $W/r1/opt/wcp && sha256sum -c --status MANIFEST.sha256)'
check "the install script carries the manifest's own SHA-256" 'grep -q "^MAN_SHA=$(tar -xOf $PS wcp/MANIFEST.sha256 | sha256sum | cut -c1-64)$" $W/installF.sh && grep -q "^P_MAN_SHA=$(tar -xOf $PS wcp/MANIFEST.sha256 | sha256sum | cut -c1-64)$" $W/installF.sh'
unverified() { # $1 = name, $2 = root (with a damaged stick), $3 = expected launch.sh, $4 = expected stdplus.ini
    _r=$2; _l=$3; _i=$4                 # (check's eval sees its own $1, $2)
    run $_r $W/installF.sh > $_r.out 2>&1
    check "$1: no line of ours, launch.sh as expected" 'cmp -s $_r/opt/launch.sh $_l && ! grep -q /opt/wcp/ $_r/opt/launch.sh'
    check "$1: version mark plain 5614, AP_VER 7.4.0.5 (stdplus.ini as expected)" 'cmp -s $_r/pss1/stdplus.ini $_i'
    check "$1: nothing of ours left in /opt (no /opt/wcp), no temporary files" '[ ! -e $_r/opt/wcp ] && [ ! -e $_r/tmp/wcp-install ] && [ -z "$(ls $_r/opt/ | grep -E "\.(new|base)$")" ] && [ ! -f $_r/pss1/stdplus.ini.new ] && grep -q "NOT installed" $_r.out'
}
badstick 'head -c 5000 plugin/wcpdev.so > x; cat x > plugin/wcpdev.so; rm x'; newroot $W/m1 $W/bad.tar
unverified "wcpdev.so truncated" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'head -c 2000000 programs.tar.xz > x; cat x > programs.tar.xz; rm x'; newroot $W/m1 $W/bad.tar
unverified "the archive cut short" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'printf X | dd of=programs.tar.xz bs=1 seek=100000 conv=notrunc 2>/dev/null'; newroot $W/m1 $W/bad.tar
unverified "the archive (programs.tar.xz) one byte changed" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'rm boot.sh'; newroot $W/m1 $W/bad.tar
unverified "a file missing" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'rm MANIFEST.sha256'; newroot $W/m1 $W/bad.tar
unverified "manifest missing" $W/m1 $W/launch.orig $W/ini.ap5
badstick "sed -i '\$d' MANIFEST.sha256"; newroot $W/m1 $W/bad.tar
unverified "manifest short a line" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'head -c 100000 busybox > x; cat x > busybox; rm x'; newroot $W/m1 $W/bad.tar
unverified "our busybox truncated (no sha256sum)" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'rm busybox'; newroot $W/m1 $W/bad.tar
unverified "our busybox missing" $W/m1 $W/launch.orig $W/ini.ap5
newroot $W/m1 ""
unverified "no package on the stick" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'head -c 5000 plugin/wcpdev.so > x; cat x > plugin/wcpdev.so; rm x'
newroot $W/m1 $PS; run $W/m1 $W/installF.sh; stick $W/m1 $W/bad.tar
unverified "installed before, then a damaged install over it: the earlier lines and files come out" $W/m1 $W/launch.orig $W/ini.ap5
badstick 'rm boot.sh'; newroot $W/m1 $W/bad.tar; run $W/m1 $W/installF.sh; stick $W/m1 $PS; run $W/m1 $W/installF.sh
check "a damaged install, then the package again (whole): same as a fresh install" '[ "$(sum $W/m1/opt/launch.sh)" = "$a" ] && [ "$(sum $W/m1/pss1/stdplus.ini)" = "$b" ]'
fi

if sec lines; then
echo "== launch.sh lines (paths moved into the test root)"
newroot $W/r8 $PS
run $W/r8 $W/installF.sh
check "install: run.sh's state folder made (empty) while the root file system is writable" '[ -d $W/r8/opt/wcp/state ] && [ -z "$(ls -A $W/r8/opt/wcp/state)" ]'
grep /opt/wcp/ $W/r8/opt/launch.sh | sed "s#/pss2/#$W/r8/pss2/#g; s#/opt/wcp/#$W/r8/opt/wcp/#g; s#/bin/sh #$SH #g" > $W/lines.sh
printf '#!/bin/sh\necho "$*" >> %s/wcpbind-calls\nexit 0\n' "$W" > $W/r8/opt/wcp/plugin/wcpbind
# run.sh replaced by a marker so the line's effect is visible without its watching
cp $W/r8/opt/wcp/run.sh $W/run.real; printf 'echo ran > %s/runsh-ran\n' "$W" > $W/r8/opt/wcp/run.sh
t0=$(date +%s); env -i PATH=$W/mstub:$BBPATH R=$W/r8 $SH $W/lines.sh; t1=$(date +%s); sleep 2
check "lines return at once" '[ $((t1-t0)) -le 1 ]'
check "L1 (old /pss2 marker place, nothing writes it now) is false: boot.sh not run, wcpbind not run, nothing in /tmp" '[ ! -f $W/wcpbind-calls ] && [ ! -e $W/r8/tmp/wcp ] && [ ! -e $W/r8/tmp/wcp-boot.trace ]'
check "L2 ran run.sh (in the background)" '[ -f $W/runsh-ran ]'
mkdir -p $W/r8/pss2/wcp; echo x > $W/r8/pss2/wcp/bind-next-boot
rm -f $W/mount-calls; env -i PATH=$W/mstub:$BBPATH R=$W/r8 $SH $W/lines.sh; sleep 2
check "an OLD /pss2 marker left over: L1 starts boot.sh without 'bind': the old file removed, nothing bound or mounted, said so in the trace" '[ ! -e $W/r8/pss2/wcp/bind-next-boot ] && [ ! -f $W/wcpbind-calls ] && [ ! -f $W/mount-calls ] && grep -q "started without .bind. (old launch.sh line" $W/r8/tmp/wcp-boot.trace'
cp $W/run.real $W/r8/opt/wcp/run.sh
fi

bs() { _root=$1; shift; env -i PATH=$W/mstub:$BBPATH R=$_root "$@" $SH $_root/opt/wcp/boot.sh bind; }   # boot.sh as run.sh calls it
rbd() { rm -rf $W/rb; newroot $W/rb ""; wfiles $W/rb; rm -f $W/wcpbind-calls $W/mount-calls
        printf '#!/bin/sh\necho "$1 $([ -f %s/rb/proc/mounts ] && grep -c " tmpfs " %s/rb/proc/mounts)" >> %s/wcpbind-calls\n' "$W" "$W" "$W" > $W/rb/opt/wcp/plugin/wcpbind; }
if sec boot; then
echo "== boot.sh bind (called by run.sh after it consumed the marker): watchdog"
newroot $W/r9 ""; wfiles $W/r9
printf '#!/bin/sh\n[ "$1" = on ] && exec sleep 100\nexit 0\n' > $W/r9/opt/wcp/plugin/wcpbind
t0=$(date +%s); bs $W/r9 WAIT=3; t1=$(date +%s)
check "wcpbind hangs: boot.sh ends after the 3 s limit" '[ $((t1-t0)) -ge 2 ] && [ $((t1-t0)) -le 6 ]'
check "wcpbind hangs: killed and logged" 'grep -q "killed" $W/r9/tmp/wcp/boot.log && ! pgrep -f "sleep 100" >/dev/null'
check "trace: wcpbind's watchdog exit in boot.sh's trace (end: wcpbind exit 137)" 'grep -q "^end: wcpbind exit 137 up=" $W/r9/tmp/wcp-boot.trace'
echo "== the RAM disk at /tmp/wcp: order, and what happens without it"
rbd; bs $W/rb
check "boot.sh: the RAM disk is mounted before wcpbind runs and before anything is written there" '[ "$(cat $W/mount-calls)" = "tmpfs $W/rb/tmp/wcp empty=yes" ] && [ "$(head -n 1 $W/wcpbind-calls)" = "on 1" ] && [ -f $W/rb/tmp/wcp/marker-consumed ]'
bs $W/rb; bs $W/rb
check "... already mounted: not mounted a second time" '[ "$(grep -c "" $W/mount-calls)" = 1 ]'
rbd; : > $W/no-mount; bs $W/rb; rm -f $W/no-mount
check "mount does nothing (exit 0, no RAM disk): no bind, nothing left in the radio's /tmp but boot.sh's trace" '[ ! -f $W/wcpbind-calls ] && [ "$(ls -A $W/rb/tmp)" = wcp-boot.trace ]'
rbd; mkdir -p $W/rb/tmp/wcp; echo x > $W/rb/tmp/wcp/somefile; bs $W/rb WAIT=1
check "/tmp/wcp there already with a file, not a RAM disk: never mounted over, no bind, the file untouched" '[ ! -f $W/mount-calls ] && [ ! -f $W/wcpbind-calls ] && [ "$(cat $W/rb/tmp/wcp/somefile)" = x ] && [ "$(ls $W/rb/tmp/wcp)" = somefile ]'
check "trace: /tmp/wcp there already: mkdir failed, waited, exit reason" 'grep -q "^ramdisk: $W/rb/tmp/wcp exists already (mkdir failed)" $W/rb/tmp/wcp-boot.trace && grep -q "^exit: no RAM disk at $W/rb/tmp/wcp: no bind" $W/rb/tmp/wcp-boot.trace'
rbd; bs $W/rb
check "trace: no carplayd in /proc: carplayd before the bind: none" 'grep -q "^carplayd before the bind: none$" $W/rb/tmp/wcp-boot.trace'
rbd; mkdir -p $W/rb/proc/1054; printf '/opt/carplayd\000' > $W/rb/proc/1054/cmdline; echo "b6f00000-b6f10000 r-xp 00000000 1f:02 123 /opt/lib/libCarPlayPlatformDevice.so" > $W/rb/proc/1054/maps; bs $W/rb
check "trace: carplayd already running (NUL-ended cmdline) with its device plug-in: named with its pid (W004 always said none)" 'grep -q "^carplayd before the bind: pid 1054, device plug-in loaded: yes$" $W/rb/tmp/wcp-boot.trace'
fi

# $W/ra: the radio root of every run.sh section (ra_setup); the later sections start from it as the watch section
# leaves it (ra_setup, plus the card's line in /proc/mounts)
ra_setup() {
    newroot $W/ra ""; wfiles $W/ra
    mkdir -p $W/ra/card $W/ra/sys/class/net $W/ra/sys/bus/usb/devices $W/ra/opt/lib
    # the radio's /proc/mounts: rootfs first, then its UBIFS root, READ-ONLY (rcS remounts it so before launch.sh)
    printf 'rootfs / rootfs rw 0 0\nubi0:rootfs / ubifs ro,relatime 0 0\n' > $W/ra/proc/mounts
    printf '#!/bin/sh\necho "$*" >> %s/wcpbind-calls\n' "$W" > $W/ra/opt/wcp/plugin/wcpbind
}
ST=$W/ra/opt/wcp/state; HI=$ST/history.txt
# the watcher, one look at the cards (WPOLLS=1)
rs() { env -i PATH=$W/stubs:$BBPATH R=$W/ra STEP=0 ROUNDS=0 WPOLLS=1 WSTEP=0 "$@" $SH $W/ra/opt/wcp/run.sh; }
# the card handler alone, as the watcher starts it for /card
rsc() { env -i PATH=$W/stubs:$BBPATH R=$W/ra STEP=0 ROUNDS=0 "$@" $SH $W/ra/opt/wcp/run.sh card /card "$(awk '$2=="/card"{print $4}' $W/ra/proc/mounts)"; }
newboot() { rm -rf $W/ra/tmp/*; sed -i '/ tmpfs /d' $W/ra/proc/mounts; echo "$1" > $W/ra/proc/sys/kernel/random/boot_id; echo "20.00 1.00" > $W/ra/proc/uptime; rm -f $W/stub-calls $W/wcpbind-calls $W/sleep-calls; }
rootro() { [ "$(awk '$2=="/"{o=$4} END{print o}' $W/ra/proc/mounts | cut -d, -f1)" = ro ]; }
windows() { echo "$(grep -c "remount,rw /$" $W/stub-calls 2>/dev/null)/$(grep -c "remount,ro /$" $W/stub-calls 2>/dev/null)"; }   # rw/ro remounts of /
mkdir -p $W/wstubs; for c in insmod dmesg mount reboot; do cp $W/stubs/$c $W/wstubs/; done
wrs() { env -i PATH=$W/wstubs:$BBPATH R=$W/ra STEP=0 ROUNDS=0 WSTEP=1 "$@" $SH $W/ra/opt/wcp/run.sh; }
if sec watch; then
echo "== run.sh: the watcher and the card handler (sleep, insmod, mount, reboot, dmesg are stubs here)"
ra_setup
newboot b0; rs
check "start, no card: one write window (root rw, then ro again), start line in the history, last-boot = this boot" '[ "$(windows)" = 1/1 ] && rootro && [ "$(cat $ST/last-boot)" = b0 ] && grep -q "^b0 up=20.00 start: 5614; watcher pid [0-9]*; marker none; launch.sh L1 x0 L2 x0; free RAM 700000 KiB; root ro; /pss2/wcp missing$" $HI'
check "start, no card: nothing on the card, no marker, no restart, the radio's /tmp holds only the watcher's lock" '[ -z "$(ls $W/ra/card)" ] && [ ! -e $ST/bind-next-boot ] && ! grep -q reboot $W/stub-calls && [ "$(ls -A $W/ra/tmp)" = wcp-watch ]'
h0=$(wc -l < $HI); rm -f $W/stub-calls; rs
check "a second start in the same boot (last-boot holds its id): stops at once, writes nothing" '[ "$(wc -l < $HI)" = $h0 ] && [ ! -f $W/stub-calls ]'
echo "/dev/mmcblk0p1 /card vfat ro,relatime 0 0" >> $W/ra/proc/mounts
newboot b1a; rs
check "card without wcp-test: nothing written to the card; the card is in the history (one line)" '[ -z "$(ls $W/ra/card)" ] && grep -q "^b1a up=20.00 cards: /card\[\]$" $HI && [ "$(windows)" = 2/2 ] && rootro'
echo "mypassword1" > $W/ra/card/wcp-test
newboot b1; rm -f $ST/last-boot; rs
check "boot 1: wcp-test -> wcp-test.armed, marker = this boot's id, in /opt/wcp/state (not /pss2)" '[ ! -f $W/ra/card/wcp-test ] && [ -f $W/ra/card/wcp-test.armed ] && [ "$(cat $ST/bind-next-boot)" = b1 ] && [ ! -e $W/ra/pss2/wcp ]'
check "boot 1: armed, NO restart (W006: the owner restarts with the knobs), nothing loaded or unpacked; /tmp: our (empty) RAM disk and the lock; root read-only again" '! grep -q reboot $W/stub-calls && ! grep -q insmod $W/stub-calls && [ "$(ls -A $W/ra/tmp | tr "\n" " ")" = "wcp wcp-watch " ] && [ -z "$(ls -A $W/ra/tmp/wcp)" ] && grep -q "^wcp $W/ra/tmp/wcp tmpfs " $W/ra/proc/mounts && rootro && [ "$(windows)" = "$(grep -c "remount,ro /$" $W/stub-calls)/$(grep -c "remount,rw /$" $W/stub-calls)" ]'
check "boot 1: history: start, cards, armed (marker written: restart with the two knobs), in that order" 'grep -q "^b1 up=20.00 cards: /card\[wcp-test\]$" $HI && grep -q "^b1 up=20.00 armed: wcp-test -> wcp-test.armed on /card; marker written: restart the radio now by holding the two knobs; the next start is the test start$" $HI && [ "$(grep -n "^b1 .*start:" $HI | cut -d: -f1)" -lt "$(grep -n "^b1 .*armed:" $HI | cut -d: -f1)" ]'
check "boot 1: wcp-status.txt on the card: found (first thing, with this boot's history so far), then armed" 'head -n 1 $W/ra/card/wcp-status.txt | grep -q "^== b1 up=20.00: found wcp-test on /card (card remounted rw (status 0); watcher running since up=20.00; free RAM 700000 KiB; root ro)$" && grep -q "^  b1 up=20.00 start: 5614; watcher" $W/ra/card/wcp-status.txt && grep -q "^b1 up=20.00: armed (wcp-test -> wcp-test.armed, marker written): restart the radio now by holding the two knobs; the next start is the test start$" $W/ra/card/wcp-status.txt'
check "card read-only in /proc/mounts: remounted rw, logged with the options" 'grep -q "^-- card: /card options ro,relatime; remounted rw (status 0)$" $W/ra/card/wcp-result.txt && grep -q "remount,rw /card" $W/stub-calls'
check "diag boot 1: the watcher's start, launch.sh line counts, root, free RAM, no trace (normal), the state folder listing with the marker; also in wcp-boot-trace.txt" 'grep -q "^-- diag (boot 1, marker written, before the restart): run.sh (watcher) started at up=20.00, now up=20.00; boot id b1; marker at the watcher.s start: none, now: b1; /opt/launch.sh: L1 x0 L2 x0; root ro; free RAM 700000 KiB (MemFree + Cached); plug-in bound: no; marker-consumed: no; boot.log: no$" $W/ra/card/wcp-result.txt && grep -q "^wcpbind status:" $W/ra/card/wcp-result.txt && grep -q "^(no trace: boot.sh did not run in this boot)$" $W/ra/card/wcp-result.txt && grep -q "^ls -la /opt/wcp/state /pss2 /pss2/wcp:" $W/ra/card/wcp-result.txt && grep -q "bind-next-boot$" $W/ra/card/wcp-result.txt && grep -q "^== boot 1, marker written, before the restart$" $W/ra/card/wcp-boot-trace.txt'
rm -f $W/stub-calls $W/wcpbind-calls
# boot 1's shutdown pass: rcS stop mounts a NEW /tmp and runs launch.sh again (same boot id)
rm -rf $W/ra/tmp/*; sed -i '/ tmpfs /d' $W/ra/proc/mounts; rs
check "boot 1 shutdown pass (new empty /tmp, same boot): nothing runs, marker kept, trigger stays armed, nothing written" '[ -f $ST/bind-next-boot ] && [ -f $W/ra/card/wcp-test.armed ] && [ ! -f $W/ra/card/wcp-test.failed ] && [ ! -f $W/stub-calls ] && [ ! -f $W/wcpbind-calls ] && [ -z "$(ls -A $W/ra/tmp)" ]'
rm -f $ST/last-boot; rs
check "... also with last-boot unreadable (marker = this boot's id): nothing" '[ ! -f $W/stub-calls ] && [ -f $W/ra/card/wcp-test.armed ] && [ -z "$(ls -A $W/ra/tmp)" ]'
mv $ST/bind-next-boot $W/mk.keep; mkdir -p $W/ra/proc/4711; printf '/bin/sh\000/opt/wcp/run.sh\000' > $W/ra/proc/4711/cmdline; rs
check "... also with neither (no last-boot, no marker) while the first watcher is still alive (/proc): nothing" '[ ! -f $W/stub-calls ] && [ -z "$(ls -A $W/ra/tmp)" ] && [ -f $W/ra/card/wcp-test.armed ]'
rm -rf $W/ra/proc/4711; echo "130.00 1.00" > $W/ra/proc/uptime; rs
check "... and with all of that gone but started 130 s after power-on: nothing" '[ ! -f $W/stub-calls ] && [ -z "$(ls -A $W/ra/tmp)" ]'
echo "20.00 1.00" > $W/ra/proc/uptime; mkdir $W/ra/tmp/wcp-watch; rs
check "... and the lock folder alone (same /tmp) stops a second watcher" '[ ! -f $W/stub-calls ] && [ "$(ls -A $W/ra/tmp)" = wcp-watch ]'
mv $W/mk.keep $ST/bind-next-boot; echo b1 > $ST/last-boot
rm $W/ra/proc/uptime; newboot x; rm $W/ra/proc/uptime; rs; echo "20.00 1.00" > $W/ra/proc/uptime
check "uptime unreadable: the watcher does not start" '[ ! -f $W/stub-calls ] && [ -z "$(ls -A $W/ra/tmp)" ]'
newboot b2; rm -f $W/mount-calls
echo "... WCPDEV-WRAPPER-1 /tmp/wcp/stock/libCarPlayPlatformDevice.so ..." > $W/ra/opt/lib/libCarPlayPlatformDevice.so
rs
check "boot 2: the watcher deleted the marker first (one window), then boot.sh bound, then the card was looked at" '[ ! -e $ST/bind-next-boot ] && [ -f $W/ra/tmp/wcp/marker-consumed ] && grep -q "^on" $W/wcpbind-calls && [ "$(grep -n "^b2 .*marker deleted: binding the plug-in (test boot)$" $HI | cut -d: -f1)" -lt "$(grep -n "^b2 .*bind: plug-in bound: yes; boot.sh.s last trace line: end: wcpbind exit 0" $HI | cut -d: -f1)" ] && [ "$(grep -n "^b2 .*bind: " $HI | cut -d: -f1)" -lt "$(grep -n "^b2 .*test: started" $HI | cut -d: -f1)" ] && rootro'
check "boot 2: wcp-test.armed -> wcp-test.used, translator mode, no restart" '[ -f $W/ra/card/wcp-test.used ] && [ ! -f $W/ra/card/wcp-test.armed ] && grep -q "boot 2 (test), mode translator, plug-in in place: yes" $W/ra/card/wcp-result.txt && grep -q insmod $W/stub-calls && ! grep -q reboot $W/stub-calls'
check "boot 2: steps logged on the card (no dongle here)" 'grep -q "no wlan0" $W/ra/card/wcp-result.txt && grep -q "== i2c" $W/ra/card/wcp-result.txt && tail -n 1 $W/ra/card/wcp-result.txt | grep -q "^== DONE$"'
check "boot 2: boot log copied to the card" '[ -s $W/ra/card/wcp-boot.txt ]'
check "boot 2: the real archive unpacked into the RAM disk by the package's own busybox, every file checked, logged with the time; removed again at the end" 'grep -qE "^== programs unpacked into RAM \($W/ra/tmp/wcp/bin\): 17 files, all checked, in [0-9]+ ms" $W/ra/card/wcp-result.txt && [ ! -e $W/ra/tmp/wcp/bin ] && grep -q "^== RAM: radio.s /tmp" $W/ra/card/wcp-result.txt'
check "boot 2: the modules are loaded from the RAM disk, after the unpacking; mounted once (by boot.sh), on an empty folder" 'grep -q "insmod $W/ra/tmp/wcp/bin/8821cu.ko" $W/stub-calls && [ "$(grep -c "" $W/mount-calls)" = 1 ] && grep -q "empty=yes" $W/mount-calls && [ "$(grep -n -m1 "programs unpacked" $W/ra/card/wcp-result.txt | cut -d: -f1)" -lt "$(grep -n -m1 "loading arc4" $W/ra/card/wcp-result.txt | cut -d: -f1)" ]'
check "boot 2: the radio's own /tmp holds only our mount point, one link (/tmp/run/wcp -> our RAM disk), boot.sh's trace and the lock" '[ "$(ls -A $W/ra/tmp | tr "\n" " ")" = "run wcp wcp-boot.trace wcp-watch " ] && [ "$(ls -A $W/ra/tmp/run)" = wcp ] && [ -L $W/ra/tmp/run/wcp ] && [ "$(readlink $W/ra/tmp/run/wcp)" = "$W/ra/tmp/wcp/run" ]'
check "diag boot 2: the watcher's line and boot.sh's trace in wcp-result.txt; wcp-boot-trace.txt keeps boot 1's part and adds boot 2's" 'grep -q "^-- diag (boot 2, the test boot): run.sh (watcher) started at up=20.00, .*marker at the watcher.s start: b1, now: none; .*plug-in bound: yes; marker-consumed: yes; boot.log: yes$" $W/ra/card/wcp-result.txt && grep -q "^-- at run.sh.s end (test boot): plug-in bound: yes; our processes: " $W/ra/card/wcp-result.txt && grep -q "^boot.sh start up=20.00 pid=[0-9]* id=b2 (bind, called by run.sh after it consumed the marker) mem=700000 mounts: none$" $W/ra/card/wcp-result.txt && grep -q "^end: wcpbind exit 0 up=" $W/ra/card/wcp-result.txt && [ "$(grep -n "^== boot 1, marker written" $W/ra/card/wcp-boot-trace.txt | cut -d: -f1)" -lt "$(grep -n "^== boot 2, the test boot$" $W/ra/card/wcp-boot-trace.txt | cut -d: -f1)" ]'
check "boot 2: history and wcp-status.txt: test started and ended" 'grep -q "^b2 up=20.00 test: started; mode translator, plug-in bound: yes, card /card$" $HI && grep -q "^b2 up=20.00 card handler end: test boot$" $HI && grep -q "^b2 up=20.00: test started" $W/ra/card/wcp-status.txt && grep -q "^b2 up=20.00: test ended" $W/ra/card/wcp-status.txt'
check "boot 2: the translator's VMF log goes into RAM (WCP_VMF_LOG), the card only named for wcp-audio.txt" 'grep -q "^WCP_VMF_LOG=$W/ra/tmp/wcp/vmf.log$" $W/ra/tmp/run/wcp/ap.env 2>/dev/null || grep -q "no hci0, pairing skipped" $W/ra/card/wcp-result.txt'
check "boot 2: sound defaults to opus (WCP_AUDIO=opus) when the card has no wcp-audio.txt (W009)" '{ [ -f $W/ra/card/wcp-audio.txt ] || grep -q "^WCP_AUDIO=opus$" $W/ra/tmp/run/wcp/ap.env 2>/dev/null; } || grep -q "no hci0, pairing skipped" $W/ra/card/wcp-result.txt'
echo "pw2" > $W/ra/card/wcp-test; rm -f $W/stub-calls; : > $W/ra/card/wcp-result.txt; rsc
check "a fresh wcp-test later in the test boot (the plug-in is still bound): the test runs again at once, no restart" '[ ! -f $W/ra/card/wcp-test ] && [ -f $W/ra/card/wcp-test.used ] && grep -q "boot 2 (test), mode translator, plug-in in place: yes" $W/ra/card/wcp-result.txt && ! grep -q reboot $W/stub-calls && [ ! -e $ST/bind-next-boot ]'
: > $W/ra/card/wcp-result.txt; rm -f $W/stub-calls; echo "1300.00 1.00" > $W/ra/proc/uptime; rs
check "boot 2 shutdown (late start): nothing runs" '[ ! -s $W/ra/card/wcp-result.txt ] && [ ! -f $W/stub-calls ]'
newboot b3; rs
check "boot 3: only wcp-test.used: nothing runs; the card's state in the history" '[ ! -s $W/ra/card/wcp-result.txt ] && ! grep -qE "reboot|insmod" $W/stub-calls && grep -q "^b3 up=20.00 cards: /card\[wcp-test.used\]$" $HI'
echo "pw" > $W/ra/card/wcp-test.armed
newboot b3a; rs
check "armed but no test boot: renamed to wcp-test.failed, no restart, nothing loaded" '[ -f $W/ra/card/wcp-test.failed ] && [ ! -f $W/ra/card/wcp-test.armed ] && ! grep -qE "reboot|insmod" $W/stub-calls 2>/dev/null && [ ! -e $ST/bind-next-boot ] && grep -q "^b3a up=20.00 card handler end: armed, but no test boot$" $HI'
rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; rm -f $W/ra/opt/lib/libCarPlayPlatformDevice.so
newboot b4; rs; newboot b5; rs
check "plug-in not in place in the test boot: listen test instead, reason logged" '[ -f $W/ra/card/wcp-test.used ] && grep -q "mode listen, plug-in in place: no" $W/ra/card/wcp-result.txt && grep -q "listen test runs instead" $W/ra/card/wcp-result.txt'
rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; rm -rf $ST; mkdir -p $ST/bind-next-boot/x
newboot b6; rs
check "marker cannot be written: no restart, trigger -> wcp-test.failed, said so on the card and in the history" '! grep -q reboot $W/stub-calls 2>/dev/null && grep -q "could not write" $W/ra/card/wcp-result.txt && [ -f $W/ra/card/wcp-test.failed ] && grep -q "^b6 up=20.00 armed: wcp-test -> wcp-test.armed on /card; marker NOT written: not armed$" $HI && grep -q "NOT armed" $W/ra/card/wcp-status.txt && rootro'
rm -rf $ST; rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; : > $W/no-remount
newboot b7; rs; rm -f $W/no-remount
check "root file system cannot be made writable: no history, no marker, no restart; trigger -> wcp-test.failed, the reason and this boot's lines on the card" '[ ! -e $ST/bind-next-boot ] && [ ! -e $HI ] && ! grep -q reboot $W/stub-calls && [ -f $W/ra/card/wcp-test.failed ] && grep -q "NOT armed: the one-boot marker could not be written (the root file system could not be made writable (mount: permission denied))" $W/ra/card/wcp-status.txt && grep -q "^  b7 up=20.00 start: 5614; watcher" $W/ra/card/wcp-status.txt && grep -q "^ *(not written: the root file system could not be made writable" $W/ra/card/wcp-status.txt && rootro'
rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; : > $W/ro-stuck
newboot b8; rs; rm -f $W/ro-stuck
check "root stays writable (remount ro refused): still armed (the marker is written and synced), no restart, the warning in the history and on the card" '[ "$(cat $ST/bind-next-boot)" = b8 ] && ! grep -q reboot $W/stub-calls && grep -q "warning: the root file system stayed writable (mount: / is busy)" $W/ra/card/wcp-status.txt'
sed -i 's#^\(ubi0:rootfs / ubifs \)rw#\1ro#' $W/ra/proc/mounts; : > $W/no-remount; rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test.armed
newboot b9; rs; rm -f $W/no-remount
check "test boot whose marker cannot be deleted (root not writable): no bind, marker kept, trigger -> wcp-test.failed" '[ "$(cat $ST/bind-next-boot)" = b8 ] && ! grep -q "^on" $W/wcpbind-calls 2>/dev/null && [ -f $W/ra/card/wcp-test.failed ] && grep -q "the marker stays, no plug-in this boot" $W/ra/card/wcp-status.txt'
rm -rf $ST; rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; rm -f $W/ra/proc/sys/kernel/random/boot_id
rm -rf $W/ra/tmp/*; rm -f $W/stub-calls; rs
check "no boot id: the watcher does not start: no marker, no restart" '! grep -q reboot $W/stub-calls 2>/dev/null && [ ! -e $ST/bind-next-boot ] && [ -f $W/ra/card/wcp-test ]'
# W006: no restart of our own; the shipped run.sh has no reboot call (comments aside)
check "run.sh never restarts the radio (no reboot outside comments)" '! grep -v "^ *#" $W/ra/opt/wcp/run.sh | grep -qw reboot'
# /pss2/wcp on the start line: present with files at 2 levels
rm -rf $ST $W/ra/card/*; mkdir -p $W/ra/pss2/wcp/ssh; : > $W/ra/pss2/wcp/phones; : > $W/ra/pss2/wcp/ssh/k1; : > $W/ra/pss2/wcp/ssh/k2; newboot bb1; rs; rm -rf $W/ra/pss2/wcp
check "start line names /pss2/wcp: present, its file count (2 levels) and top names" 'grep -q "^bb1 up=20.00 start: .*; root ro; /pss2/wcp present, 3 files (phones ssh)$" $HI'
rm -rf $ST $W/ra/card/*
echo "== run.sh: watching over time (real sleep, 1 s steps here, 10 s on the radio)"
CL="/dev/mmcblk0p1 /card vfat ro,relatime 0 0"
cardout() { sed -i '\# /card #d' $W/ra/proc/mounts; }
cardin() { echo "$CL" >> $W/ra/proc/mounts; }
until_hist() { _i=0; until grep -q "$1" $HI 2>/dev/null || [ $_i -ge 300 ]; do sleep 0.1; _i=$((_i+1)); done; }
# the card is in from the start (empty); the re-look 2 steps after a change is put out of reach here (WRELOOK=100)
newboot ad1; ( wrs WPOLLS=60 WRELOOK=100 ) & WP=$!
until_hist "^ad1 up=20.00 cards: /card\[\]$"; echo pw > $W/ra/card/wcp-test; sleep 3.5
check "a fresh wcp-test on a card that stays in is NOT seen (W005: the card's files are not looked at while idle, only /proc/mounts)" '[ -f $W/ra/card/wcp-test ] && [ ! -f $W/ra/card/wcp-status.txt ] && ! grep -q reboot $W/stub-calls 2>/dev/null && [ ! -e $ST/bind-next-boot ]'
cardout; until_hist "^ad1 up=20.00 cards: none$"; echo "620.00 1.00" > $W/ra/proc/uptime; cardin
until_hist "^ad1 up=620.00 armed:"; sleep 2.5; cardout; sleep 1.5; cardin; sleep 2.5; ps_ad1=$(kill -0 $WP 2>/dev/null && echo alive); rm -rf $W/ra/tmp/wcp-watch; wait $WP
check "the card taken out and put back in (10 minutes after the start): looked at and armed within a step, no restart" '[ -f $W/ra/card/wcp-test.armed ] && [ "$(cat $ST/bind-next-boot)" = ad1 ] && ! grep -q reboot $W/stub-calls && grep -q "^ad1 up=20.00 start:" $HI && grep -q "^ad1 up=620.00 cards: /card\[wcp-test\]$" $HI && grep -q "^ad1 up=620.00 armed: wcp-test -> wcp-test.armed on /card; marker written: restart the radio now by holding the two knobs; the next start is the test start$" $HI'
check "after arming the watcher keeps idling: card out and in again in the same boot: still wcp-test.armed (not .failed), marker kept, one status note, nothing more in the history" '[ "$ps_ad1" = alive ] && [ -f $W/ra/card/wcp-test.armed ] && [ ! -f $W/ra/card/wcp-test.failed ] && [ "$(cat $ST/bind-next-boot)" = ad1 ] && [ "$(grep -c "found wcp-test" $W/ra/card/wcp-status.txt)" = 1 ] && [ "$(grep -c "^ad1 .*armed:" $HI)" = 1 ]'
check "... the watcher wrote only at the start, per look with a new answer (card in, out, in again) and at the arming" '[ "$(grep -c "^ad1 " $HI)" = 5 ] && [ "$(windows)" = 5/5 ]'
# the radio mounts the card before its files can be read: one more look 2 steps after the change
rm -rf $ST $W/ra/card/*; cardout; newboot ad4; ( wrs WPOLLS=60 ) & WP=$!
until_hist "^ad4 up=20.00 start:"; cardin; until_hist "^ad4 up=20.00 cards: /card\[\]$"; echo pw > $W/ra/card/wcp-test; until_hist "^ad4 .*armed:"; rm -rf $W/ra/tmp/wcp-watch; wait $WP
check "card mounted, trigger readable only a moment later: found by the one re-look 2 steps after the change" '[ -f $W/ra/card/wcp-test.armed ] && [ "$(cat $ST/bind-next-boot)" = ad4 ] && grep -q "^ad4 up=20.00 cards: /card\[wcp-test\]$" $HI && [ "$(grep -n "^ad4 .*cards: /card\[\]$" $HI | cut -d: -f1)" -lt "$(grep -n "^ad4 .*cards: /card\[wcp-test\]$" $HI | cut -d: -f1)" ]'
rm -rf $ST $W/ra/card/*; cardin; newboot ad5; ( wrs WPOLLS=7 ) & WP=$!; wait $WP
check "no trigger: one look at the start and one re-look, then nothing (a single history line for the card)" '[ "$(grep -c "^ad5 .*cards:" $HI)" = 1 ] && [ ! -f $W/ra/card/wcp-status.txt ]'
# W006: the test boot (marker from the arming boot, consumed at the start) with no card: one line after the window
rm -rf $ST $W/ra/card/*; cardout; mkdir -p $ST; echo ae0 > $ST/bind-next-boot; newboot ae1; ( wrs WPOLLS=7 WNOCARD=3 ) & WP=$!
until_hist "^ae1 up=20.00 start:"; sleep 1.5; echo "25.00 1.00" > $W/ra/proc/uptime; wait $WP
check "armed boot but no card: marker consumed, bound once, exactly one history line after the window, nothing on the card, no restart" '[ ! -e $ST/bind-next-boot ] && [ "$(grep -c "^on" $W/wcpbind-calls)" = 1 ] && [ "$(grep -c "^ae1 up=25.00 armed boot but no card: " $HI)" = 1 ] && [ "$(grep -c "^ae1 " $HI)" = 4 ] && [ -z "$(ls -A $W/ra/card)" ] && ! grep -q reboot $W/stub-calls 2>/dev/null'
cardin
rm -rf $ST $W/ra/card/*; newboot ad2; ( wrs WPOLLS=30 ) & WP=$!; until_hist "^ad2 up=20.00 start:"
( wrs WPOLLS=2 ); sleep 1; rm -rf $W/ra/tmp/wcp-watch; sleep 1.5; echo pw > $W/ra/card/wcp-test; cardout; sleep 1.5; cardin; wait $WP
check "one watcher only: a second start in the same boot stops at once; the running one stops (writing nothing) when its lock folder is gone (the shutdown's new /tmp), also for a card put in again then" '[ "$(grep -c "^ad2 .*start:" $HI)" = 1 ] && [ -f $W/ra/card/wcp-test ] && [ ! -e $ST/bind-next-boot ] && ! grep -q reboot $W/stub-calls'
mkdir -p $W/mvstub; printf '#!/bin/sh\ncase "$1" in */wcp-test) exit 1 ;; esac\nexec %s/bb/mv "$@"\n' "$W" > $W/mvstub/mv; chmod +x $W/mvstub/mv
rm -rf $ST $W/ra/card/*; echo pw > $W/ra/card/wcp-test; newboot ad3
env -i PATH=$W/mvstub:$W/stubs:$BBPATH R=$W/ra STEP=0 ROUNDS=0 WPOLLS=4 WSTEP=0 $SH $W/ra/opt/wcp/run.sh
check "the trigger cannot be renamed (card stuck read-only): handled once, not again every step (no loop), no restart" '[ "$(grep -c "found wcp-test" $W/ra/card/wcp-status.txt)" = 1 ] && ! grep -q reboot $W/stub-calls && [ ! -e $ST/bind-next-boot ]'
check "... and exactly one history line saying why (W004: a write-locked card showed only cards: ...[wcp-test])" '[ "$(grep -c "^ad3 .*card handler stopped: wcp-test could not be renamed to wcp-test.armed (card read-only or write-locked?): not armed (card /card, options " $HI)" = 1 ] && [ "$(grep -c "card handler" $HI)" = 1 ]'
rm -rf $ST $W/ra/card/*; mkdir -p $ST; i=0; while [ $i -lt 120 ]; do echo "old$i up=1.00 start: an older line of about eighty characters to fill the file up ......" >> $HI; i=$((i+1)); done
newboot ac; rs
check "history capped: past 8 KiB the oldest lines go (whole lines kept), this boot's start line last" '[ "$(wc -c < $HI)" -le 8192 ] && [ "$(wc -c < $HI)" -ge 5000 ] && head -n 1 $HI | grep -q "^old[0-9]* up=1.00 start: " && [ "$(grep -c "^ac up=20.00 start: " $HI)" = 1 ] && tail -n 1 $HI | grep -q "^ac up=20.00 cards: " && ! grep -q "^old0 " $HI'
check "L1 is never made true by run.sh: no /pss2/wcp/bind-next-boot after all of the above" '[ ! -e $W/ra/pss2/wcp/bind-next-boot ]'
rm -rf $ST $W/ra/card/*
elif anysel archive diag realbin wifi ssh nodongle length standby; then
    ra_setup; echo "/dev/mmcblk0p1 /card vfat ro,relatime 0 0" >> $W/ra/proc/mounts
fi

nothing() { ! grep -q insmod $W/stub-calls 2>/dev/null && [ ! -e $W/ra/tmp/wcp/bin ] && [ ! -f $W/ra/card/wcp-load.txt ] && ! pgrep -f "$W/ra/tmp/wcp/bin/" >/dev/null && [ -f $W/ra/card/wcp-test.used ] && ! grep -q "load log started" $W/ra/card/wcp-result.txt; }
tboot() { rm -f $W/ra/card/*; rm -rf $ST; echo pw > $W/ra/card/wcp-test; newboot d1; rs; newboot d2; rm -f $W/stub-calls; rs "$@"; }
if sec archive; then
echo "== run.sh: the archive at the start of the test boot (damaged, cannot be unpacked, no RAM disk)"
echo "... WCPDEV-WRAPPER-1 /tmp/wcp/stock/libCarPlayPlatformDevice.so ..." > $W/ra/opt/lib/libCarPlayPlatformDevice.so
cp $W/ra/opt/wcp/programs.tar.xz $W/arch.real
printf X | dd of=$W/ra/opt/wcp/programs.tar.xz bs=1 seek=100000 conv=notrunc 2>/dev/null; tboot
check "archive damaged on flash (one byte): logged, nothing unpacked, nothing loaded or started, trigger used up" 'grep -q "programs NOT unpacked: .*programs.tar.xz is missing or damaged" $W/ra/card/wcp-result.txt && grep -q "== DONE" $W/ra/card/wcp-result.txt && nothing'
rm $W/ra/opt/wcp/programs.tar.xz; tboot
check "archive missing: the same" 'grep -q "programs NOT unpacked: .*missing or damaged" $W/ra/card/wcp-result.txt && nothing'
cp $W/arch.real $W/ra/opt/wcp/programs.tar.xz
# unpacking itself fails (hash right): a busybox whose tar stops half-way with status 1
mkdir -p $W/bbarm; cp $W/ra/opt/wcp/busybox $W/bbarm/busybox      # (busybox only acts as an applet runner under its own name)
printf '#!%s sh\nif [ "$1" = tar ]; then %s "$@"; rm -f "$5/wcpd"; echo "tar: short read" >&2; exit 1; fi\nexec %s "$@"\n' "$PWD/$OBBX" "$W/bbarm/busybox" "$W/bbarm/busybox" > $W/ra/opt/wcp/busybox
tboot
check "unpacking fails at run time (tar status 1): logged with tar's message, the half-unpacked folder removed, nothing runs" 'grep -q "programs NOT unpacked: unpacking failed: tar: short read" $W/ra/card/wcp-result.txt && grep -q "== DONE" $W/ra/card/wcp-result.txt && nothing'
printf '#!%s sh\nif [ "$1" = tar ]; then %s "$@"; r=$?; echo x >> "$5/hostapd"; exit $r; fi\nexec %s "$@"\n' "$PWD/$OBBX" "$W/bbarm/busybox" "$W/bbarm/busybox" > $W/ra/opt/wcp/busybox
tboot
check "a file comes out of the archive changed (tar status 0): caught by the manifest inside the archive, nothing runs" 'grep -q "programs NOT unpacked: hostapd came out of the archive damaged" $W/ra/card/wcp-result.txt && nothing'
cp $W/bbarm/busybox $W/ra/opt/wcp/busybox
rm -f $W/ra/card/*; rm -rf $ST; echo pw > $W/ra/card/wcp-test; newboot e1; : > $W/no-mount; rs; rm -f $W/no-mount
check "boot 1 without a RAM disk (mount does nothing): not armed, no restart, said so on the card, trigger -> wcp-test.failed, nothing in /tmp but the lock" '[ -f $W/ra/card/wcp-test.failed ] && [ ! -f $W/ra/card/wcp-test ] && [ ! -e $ST/bind-next-boot ] && grep -q "RAM disk could not be mounted at /tmp/wcp" $W/ra/card/wcp-result.txt && ! grep -qE "reboot|insmod" $W/stub-calls && [ "$(ls -A $W/ra/tmp)" = wcp-watch ]'
rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; newboot e2; rs; newboot e3; : > $W/no-mount; rs; rm -f $W/no-mount
check "test boot without a RAM disk: no bind, nothing unpacked or loaded, said so on the card, trigger -> wcp-test.failed, only boot.sh's trace and the lock in /tmp" '[ -f $W/ra/card/wcp-test.failed ] && [ ! -f $W/ra/card/wcp-test.armed ] && grep -q "RAM disk could not be mounted" $W/ra/card/wcp-result.txt && ! grep -q insmod $W/stub-calls && [ "$(ls -A $W/ra/tmp | tr "\n" " ")" = "wcp-boot.trace wcp-watch " ]'
# free RAM (MemFree + Cached) below 24 + 64 MiB = 90112 KiB: nothing mounted, bound, unpacked or started by run.sh;
# boot.sh's own limit is 16384 KiB since 16 Dec 2026 (it only writes a few KiB; first car run)
rbd; mem $W/rb 10000 6383; bs $W/rb
check "boot.sh with too little free RAM (16383 KiB): no RAM disk, no bind, nothing in /tmp but the trace" '[ ! -f $W/mount-calls ] && [ ! -f $W/wcpbind-calls ] && [ "$(ls -A $W/rb/tmp)" = wcp-boot.trace ]'
rbd; mem $W/rb 10000 6384; bs $W/rb
check "boot.sh with just enough (16384 KiB): RAM disk and bind as usual" '[ -f $W/mount-calls ] && grep -q "^on" $W/wcpbind-calls'
elif anysel diag realbin wifi ssh nodongle length standby; then
    echo "... WCPDEV-WRAPPER-1 /tmp/wcp/stock/libCarPlayPlatformDevice.so ..." > $W/ra/opt/lib/libCarPlayPlatformDevice.so
fi
if sec diag; then
echo "== diagnostics (16 Dec 2026): boot.sh's trace in the radio's /tmp on every path; run.sh's diag lines on the card"
TB=$W/rb/tmp/wcp-boot.trace
rbd; bs $W/rb
check "trace: the start line comes first (uptime, pid, boot id, bind, free RAM, our mounts), then each step, last line wcpbind's exit" 'head -n 1 $TB | grep -q "^boot.sh start up=100.00 pid=[0-9]* id=not-an-id(6b) (bind, called by run.sh after it consumed the marker) mem=700000 mounts: none$" && grep -q "^ramdisk: mkdir ok; mount status 0 msg=\[\]$" $TB && grep -q "^ramdisk ok; mounts: /tmp/wcp=tmpfs(rw,relatime,size=24576k,mode=755)$" $TB && grep -q "^marker-consumed written: yes up=100.00$" $TB && tail -n 1 $TB | grep -q "^end: wcpbind exit 0 up=100.00$"'
rbd; echo "130.00 1.00" > $W/rb/proc/uptime; bs $W/rb
check "trace: started at 130 s: the start line, then the reason; nothing bound" '[ "$(grep -c "" $TB)" = 2 ] && sed -n 2p $TB | grep -q "^exit: uptime 130.00 (not < 120 s): not the start-up run$" && [ ! -f $W/wcpbind-calls ]'
rbd; rm $W/rb/proc/uptime; bs $W/rb 2>/dev/null
check "trace: uptime unreadable: reason logged, nothing bound" 'grep -q "^boot.sh start up=? " $TB && grep -q "^exit: uptime unreadable (not < 120 s)" $TB && [ ! -f $W/wcpbind-calls ]'
rbd; rm $W/rb/proc/sys/kernel/random/boot_id; bs $W/rb
check "trace: no boot id: reason logged, nothing bound" 'grep -q " id=empty " $TB && grep -q "^exit: no boot id$" $TB && [ ! -f $W/wcpbind-calls ]'
rbd; mem $W/rb 10000 6000; bs $W/rb
check "trace: too little free RAM: the number in the start line and in the reason" 'grep -q " mem=16000 " $TB && grep -q "^exit: free RAM 16000 KiB (MemFree + Cached) < 16384: no RAM disk, no bind$" $TB'
rbd; : > $W/no-mount; bs $W/rb; rm -f $W/no-mount
check "trace: mount exits 0 but nothing is mounted: status, not in /proc/mounts, folder removed, exit reason" 'grep -q "^ramdisk: mkdir ok; mount status 0 msg=\[\]$" $TB && grep -q "^ramdisk: not in /proc/mounts after mount; folder removed: yes$" $TB && grep -q "^exit: no RAM disk at $W/rb/tmp/wcp: no bind; mounts: none$" $TB'
mkdir -p $W/mfail $W/mlong
printf '#!/bin/sh\necho "mount: mounting wcp on /tmp/wcp failed: Permission denied" >&2\nexit 255\n' > $W/mfail/mount
printf '#!/bin/sh\ni=0; while [ $i -lt 50 ]; do printf eeeeeeeeee >&2; i=$((i+1)); done; exit 1\n' > $W/mlong/mount; chmod +x $W/mfail/mount $W/mlong/mount
rbd; env -i PATH=$W/mfail:$BBPATH R=$W/rb $SH $W/rb/opt/wcp/boot.sh bind
check "trace: mount fails: its exit status and message, exit reason, no bind" 'grep -q "^ramdisk: mkdir ok; mount status 255 msg=\[mount: mounting wcp on /tmp/wcp failed: Permission denied\]$" $TB && grep -q "^exit: no RAM disk" $TB && [ ! -f $W/wcpbind-calls ]'
rbd; env -i PATH=$W/mlong:$BBPATH R=$W/rb $SH $W/rb/opt/wcp/boot.sh bind
check "trace: a 500-byte mount message: the line cut to 200 bytes, no line longer" 'grep -q "^ramdisk: mkdir ok; mount status 1 msg=\[eeee" $TB && [ "$(grep "^ramdisk: mkdir ok" $TB | tr -d "\n" | wc -c)" = 200 ] && ! grep -q ".\{201\}" $TB'
rbd; rm $W/rb/opt/wcp/plugin/wcpdev.so; bs $W/rb
check "trace: plug-in files missing: reason logged" 'grep -q "^exit: plug-in files missing: no bind$" $TB && [ ! -f $W/wcpbind-calls ]'
rbd; i=0; while [ $i -lt 25 ]; do bs $W/rb; i=$((i+1)); done
check "trace: 25 runs in one boot: the file stops at 2048 bytes at most, whole lines only" '[ "$(wc -c < $TB)" -le 2048 ] && [ "$(wc -c < $TB)" -ge 1700 ] && [ "$(tail -c 1 $TB | od -An -c | tr -d " ")" = "\n" ] && [ "$(grep -c "^boot.sh start" $TB)" -ge 3 ]'
rbd; head -c 2040 /dev/zero | tr "\0" a > $TB; bs $W/rb
check "trace: a nearly full trace (2040 bytes) is left as it is; the bind still happens" '[ "$(wc -c < $TB)" = 2040 ] && grep -q "^on" $W/wcpbind-calls'
rbd; rm -rf $W/rb/tmp; : > $W/rb/tmp; bs $W/rb 2>/dev/null
check "trace cannot be written (no /tmp folder): no bind without a RAM disk" '[ ! -f $W/wcpbind-calls ]'
rm -rf $W/rb/tmp; mkdir -p $W/rb/tmp
newroot $W/rl $PS; run $W/rl $W/installF.sh
check "the launch.sh lines run.sh counts are exactly the ones the install writes (L1, L2)" '[ "$(grep -cxF "$(sed -n "s/^L1=.\(.*\).\$/\1/p" $W/ra/opt/wcp/run.sh)" $W/rl/opt/launch.sh)" = 1 ] && [ "$(grep -cxF "$(sed -n "s/^L2=.\(.*\).\$/\1/p" $W/ra/opt/wcp/run.sh)" $W/rl/opt/launch.sh)" = 1 ]'
# the car's case (16 Dec 2026): boot 1 arms; in boot 2 boot.sh stops early (here: free RAM), run.sh then mounts the
# RAM disk itself and lands in "armed, but no test boot"
rm -f $W/ra/card/*; rm -rf $ST; echo pw > $W/ra/card/wcp-test; newboot fa01; rs
newboot fa02; mem $W/ra 10000 6000; rs WPOLLS=0 2>/dev/null; mem $W/ra 600000 100000; rm -f $W/stub-calls
sed -i 's| /card vfat ro,relatime | /card vfat rw,relatime |' $W/ra/proc/mounts; rsc
check "card already rw (as the radio's own mount may be): not remounted, said so; the failure branch syncs once at its end" '! grep -q "remount,rw /card" $W/stub-calls && grep -q "^-- card: /card options rw,relatime; already rw, not remounted$" $W/ra/card/wcp-result.txt'
sed -i 's| /card vfat rw,relatime | /card vfat ro,relatime |' $W/ra/proc/mounts
check "car case: trigger -> wcp-test.failed; boot.sh's reason, run.sh's diag (marker consumed, no boot log), state listing and mounts on the card; boot 1's part kept" '[ -f $W/ra/card/wcp-test.failed ] && grep -q "^exit: free RAM 16000 KiB" $W/ra/card/wcp-result.txt && grep -q "^-- diag (armed, but no test boot): .*boot id fa02; .*free RAM 700000 KiB (MemFree + Cached); plug-in bound: [a-z]*; marker-consumed: no; boot.log: no$" $W/ra/card/wcp-result.txt && grep -q "^-- at run.sh.s end (armed, but no test boot): plug-in bound: [a-z]*; our processes: " $W/ra/card/wcp-result.txt && grep -q "^mounts (/, /tmp, /tmp/wcp, /pss1, /pss2, card):" $W/ra/card/wcp-result.txt && grep -q "^ls -la /opt/wcp/state /pss2 /pss2/wcp:" $W/ra/card/wcp-result.txt && ! grep -q "STILL there" $W/ra/card/wcp-result.txt && grep -q "^== boot 1, marker written" $W/ra/card/wcp-boot-trace.txt && grep -q "^== armed, but no test boot$" $W/ra/card/wcp-boot-trace.txt && grep -q "^exit: free RAM 16000 KiB" $W/ra/card/wcp-boot-trace.txt && ! grep -qE "reboot|insmod" $W/stub-calls'
rm -f $W/ra/card/*; rm -rf $ST; echo pw > $W/ra/card/wcp-test; head -c 16300 /dev/zero | tr "\0" a > $W/ra/card/wcp-boot-trace.txt; newboot fa05; rs
check "card copy of the trace: never past 16 KiB (a full file is left as it is); wcp-result.txt still has the diag" '[ "$(wc -c < $W/ra/card/wcp-boot-trace.txt)" = 16300 ] && grep -q "^-- diag (boot 1" $W/ra/card/wcp-result.txt'
rm -f $W/ra/card/*; rm -rf $ST; echo pw > $W/ra/card/wcp-test; newboot fa08; rs; rm -f $ST/bind-next-boot; newboot fa09; rm -f $W/stub-calls; rs
check "failure branch on a read-only card: remounted rw for the rename and the log, then back to read-only" 'grep -q "remount,rw /card" $W/stub-calls && grep -q "remount,ro /card" $W/stub-calls && [ -f $W/ra/card/wcp-test.failed ]'
rm -rf $ST; rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; newboot fa06; : > $W/no-mount; rs; rm -f $W/no-mount
check "no RAM disk in boot 1: diag and state on the card too; wcpbind not run (it would make /tmp/wcp)" 'grep -q "RAM disk could not be mounted" $W/ra/card/wcp-result.txt && grep -q "^-- diag (no RAM disk): " $W/ra/card/wcp-result.txt && grep -q "^== no RAM disk$" $W/ra/card/wcp-boot-trace.txt && grep -q "^wcpbind status: not run (no RAM disk of ours at /tmp/wcp)$" $W/ra/card/wcp-result.txt && [ "$(ls -A $W/ra/tmp)" = wcp-watch ]'
rm -rf $ST; rm -f $W/ra/card/*
rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; newboot g1; mem $W/ra 50000 30000; rm -f $W/mount-calls; rs
check "boot 1 with too little free RAM: not armed, no RAM disk, both numbers on the card, trigger -> wcp-test.failed" '[ -f $W/ra/card/wcp-test.failed ] && [ ! -e $ST/bind-next-boot ] && grep -q "too little free RAM: 80000 KiB (MemFree + Cached), needed 90112 KiB" $W/ra/card/wcp-result.txt && [ ! -f $W/mount-calls ] && [ "$(ls -A $W/ra/tmp)" = wcp-watch ] && ! grep -qE "reboot|insmod" $W/stub-calls'
mem $W/ra 600000 100000
rm -f $W/ra/card/*; rm -rf $ST; echo pw > $W/ra/card/wcp-test; newboot g2; rs; newboot g3; rs WPOLLS=0; rm -f $W/stub-calls; mem $W/ra 50000 30000; rsc
check "test boot, RAM short by the time run.sh unpacks: logged with the number, nothing unpacked, nothing loaded or started" 'grep -q "free RAM before unpacking: 80000 KiB" $W/ra/card/wcp-result.txt && grep -q "programs NOT unpacked: too little free RAM" $W/ra/card/wcp-result.txt && grep -q "== DONE" $W/ra/card/wcp-result.txt && nothing'
rm -f $W/ra/card/*; rm -rf $ST; echo pw > $W/ra/card/wcp-test; newboot g4; rm $W/ra/proc/meminfo; rs
check "free RAM unreadable (no /proc/meminfo): counts as too little, nothing started" '[ -f $W/ra/card/wcp-test.failed ] && grep -q "too little free RAM: 0 KiB" $W/ra/card/wcp-result.txt && [ "$(ls -A $W/ra/tmp)" = wcp-watch ]'
mem $W/ra 600000 100000
tboot
check "enough RAM: the free RAM is logged before and after the unpacking" 'grep -q "^== free RAM before unpacking: 700000 KiB (MemFree + Cached; at least 90112 needed)" $W/ra/card/wcp-result.txt && grep -q "^== free RAM after unpacking: 700000 KiB" $W/ra/card/wcp-result.txt && grep -q "programs unpacked into RAM" $W/ra/card/wcp-result.txt'
fi
if sec realbin; then
echo "== the archive with the package's own busybox (the real ARM binary under user-mode emulation)"
mkdir -p $W/realbin; t0=$(date +%s); $W/ra/opt/wcp/busybox tar -xJf $W/ra/opt/wcp/programs.tar.xz -C $W/realbin; urc=$?; t1=$(date +%s)
check "our busybox unpacks programs.tar.xz (status 0, $((t1-t0)) s here), every file as its manifest says, the programs executable" '[ $urc = 0 ] && (cd $W/realbin && sha256sum -c --status MANIFEST.sha256) && [ "$(ls $W/realbin | grep -c "")" = 18 ] && [ -x $W/realbin/wcpd ] && [ -x $W/realbin/hostapd ]'
check "the archive is what busybox's small decoder takes: xz, CRC32 check, one LZMA2 filter, 8 MiB dictionary" 'xz -lvv $W/ra/opt/wcp/programs.tar.xz | grep -q "CRC32" && xz -lvv $W/ra/opt/wcp/programs.tar.xz | grep -q -- "--lzma2=dict=8MiB" && ! xz -lvv $W/ra/opt/wcp/programs.tar.xz | grep -qi "arm\|x86\|delta"'
check "on flash only: scripts, busybox, plug-in, the archive, the manifest (no program outside the archive)" '[ "$(tar -tf $PS | grep "[^/]$" | sort | tr "\n" " ")" = "wcp/MANIFEST.sha256 wcp/boot.sh wcp/busybox wcp/plugin/plugin.conf wcp/plugin/wcpbind wcp/plugin/wcpdev.so wcp/programs.tar.xz wcp/run.sh " ]'
echo "== the package's own wcpd --load-log (the real ARM binary under user-mode emulation; it reads this machine's /proc)"
rm -f $W/load-real.log
$W/realbin/wcpd --load-log $W/load-real.log > $W/load-real.out 2>&1 &
LP=$!
sleep 12; t0=$(date +%s); kill $LP
i=0; while kill -0 $LP 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
wait $LP; lrc=$?; t1=$(date +%s)
LR=$W/load-real.log
check "load log: start block: cpuinfo, meminfo, mounts, free space of / /opt /pss1 /pss2 /tmp /tmp/wcp, process list with RSS" 'grep -q "^== wcpd load log, pid " $LR && grep -q "^== cpuinfo: [0-9]* processor(s), .*BogoMIPS" $LR && grep -q "^== meminfo$" $LR && grep -q "^  MemTotal:" $LR && grep -q "^== mounts$" $LR && [ "$(grep -cE "^  /(opt|pss1|pss2|tmp|tmp/wcp)? ([0-9]+ [0-9]+ [0-9]+|-)$" $LR)" = 6 ] && grep -qE "^== processes: [0-9]+ \(zombies not listed\), RSS together [0-9]+ kB" $LR && grep -qE "^  [0-9]+ [0-9]+ [A-Za-z] [0-9]+ [0-9]+ wcpd$" $LR && grep -q "^== samples$" $LR'
check "load log: after 12 s exactly one line: uptime, cpu with usr/sys/io/irq/sirq, procs, load, tasks, memory, wcpram, tmp, top" '[ "$(grep -c "^load " $LR)" = 1 ] && grep -qE "^load up=[0-9.]+ cpu=[0-9.]+% usr=[0-9.]+ sys=[0-9.]+ io=[0-9.]+ irq=[0-9.]+ sirq=[0-9.]+ procs=[0-9.]+% load=[0-9.]+,[0-9.]+,[0-9.]+ tasks=[0-9]+/[0-9]+ mem_kB total=[0-9]+ free=[0-9]+ buf=[0-9]+ cached=[0-9]+( swapfree=[0-9]+/[0-9]+)? wcpram=(-|[0-9]+k/[0-9]+k) tmp=(-|[0-9]+k/[0-9]+k) top=(-|[^ ]+)$" $LR'
check "load log: TERM -> end line and summary (cpu and procs min/avg/max, memory, wcpram and tmp max, busiest processes), exit 0 within 2 s, nothing on stdout" '[ "$lrc" = 0 ] && [ $((t1-t0)) -le 2 ] && grep -q "^== end (stop signal)$" $LR && grep -q "^summary samples=1 over " $LR && grep -qE "^summary cpu min/avg/max=[0-9.]+/[0-9.]+/[0-9.]+% " $LR && grep -qE "^summary procs \(all processes together\) min/avg/max=[0-9.]+/[0-9.]+/[0-9.]+% " $LR && grep -q "^summary mem free_kB min/avg/max=" $LR && grep -qE "^summary wcpram max=([0-9]+k of [0-9]+k|-) " $LR && grep -qE "^summary tmp max=([0-9]+k of [0-9]+k|-) " $LR && grep -q "^summary busiest processes over the log" $LR && [ ! -s $W/load-real.out ]'
check "the package's wcpd carries the audio decoders (FFmpeg aac_fixed, libopus)" 'grep -q "FFmpeg libavcodec %u.%u.%u aac_fixed" $W/realbin/wcpd && grep -q "libopus 1\." $W/realbin/wcpd'
elif anysel wifi ssh nodongle length standby dongle; then
    mkdir -p $W/realbin; xz -dc $W/ra/opt/wcp/programs.tar.xz | tar -xf - -C $W/realbin   # (the files; the section checks the unpacking)
fi

rs2() { env -i PATH=$W/stubs2:$BBPATH R=$W/ra STEP=0 ROUNDS=0 WPOLLS=1 WSTEP=0 "$@" $SH $W/ra/opt/wcp/run.sh; }
testboot() { # $1 = trigger file text; boot 1 arms, boot 2 runs the test
    rm -rf $ST; rm -f $W/ra/card/* $W/wcpd-calls; printf '%s\n' "$1" > $W/ra/card/wcp-test
    newboot c1; rs2; newboot c2; rs2
}
# wcpd stand-ins: TERM ends it (as wcpd's clean stop does) or is ignored; --hci-down and --power-watch (run.sh's
# standby watcher, copying $W/power-in into the power file) as the real one is called
# from here on the programs are small stand-ins (see repack above): every file of the real archive, as an empty
# module/firmware file or a script that does nothing
mkdir -p $W/ra/xsrc
for f in $(ls $W/realbin); do
    case "$f" in MANIFEST.sha256) ;; *.ko|*.bin) : > $W/ra/xsrc/$f ;; *) printf '#!%s sh\nexit 0\n' "$PWD/$OBBX" > $W/ra/xsrc/$f ;; esac
done
mkw() { # $1 = obey|ignore (TERM)
    { printf '#!%s sh\n' "$PWD/$OBBX"
      printf '[ "$1" = --mfi-test ] && exit 0\n'
      printf '[ "$1" = --hci-down ] && { echo "hci-down $2" >> %s/wcpd-calls; echo "$2 down"; exit 0; }\n' "$W"
      printf 'if [ "$1" = --power-watch ]; then echo "watch $2 $3" >> %s/wcpd-calls; trap "exit 0" TERM; while :; do [ -f %s/power-in ] && echo "state=$(cat %s/power-in)" > "$2"; sleep 0.2; done; fi\n' "$W" "$W" "$W"
      printf 'if [ "$1" = --load-log ]; then echo "loadlog $2" >> %s/load-calls; echo "stand-in load log" > "$2"; trap "echo summary-stand-in >> $2; echo loadterm >> %s/load-calls; exit 0" TERM; while :; do sleep 0.2; done; fi\n' "$W" "$W"
      printf 'echo "start $*" >> %s/wcpd-calls\n' "$W"
      [ "$1" = obey ] && printf 'trap "echo term >> %s/wcpd-calls; exit 0" TERM\n' "$W" || printf 'trap "echo term >> %s/wcpd-calls" TERM\n' "$W"
      printf 'while :; do sleep 1; done\n'; } > $W/ra/xsrc/wcpd
    repack $W/ra
}
wifi_setup() {
    mkdir -p $W/ra/dev $W/ra/sys/class/bluetooth/hci0 $W/stubs2
    ln -sf /dev/urandom $W/ra/dev/urandom
    for c in insmod dmesg mount reboot; do cp $W/stubs/$c $W/stubs2/; done
    printf '#!/bin/sh\necho sync >> %s/sync-calls\n' "$W" > $W/stubs2/sync; chmod +x $W/stubs2/sync      # the real sleep here: the 12 s are timed
    echo "... WCPDEV-WRAPPER-1 /tmp/wcp/stock/libCarPlayPlatformDevice.so ..." > $W/ra/opt/lib/libCarPlayPlatformDevice.so
    mkdir -p $W/ra/xsrc
    for f in $(ls $W/realbin); do
        case "$f" in MANIFEST.sha256) ;; *.ko|*.bin) : > $W/ra/xsrc/$f ;; *) printf '#!%s sh\nexit 0\n' "$PWD/$OBBX" > $W/ra/xsrc/$f ;; esac
    done
}
if sec wifi; then
echo "== run.sh: Wi-Fi password and stopping wcpd (TERM, up to 12 s, then KILL)"
wifi_setup
mkw obey
t0=$(date +%s); testboot "mypassword1"; t1=$(date +%s)
check "password from the trigger file: used, logged, no password file" 'grep -q "^WCP_PSK=mypassword1$" $W/ra/tmp/run/wcp/ap.env && grep -q "password: mypassword1 (the first line of the trigger file)" $W/ra/card/wcp-result.txt && [ ! -e $W/ra/card/wcp-wifi-password.txt ]'
check "wcpd got TERM and ended by itself: no KILL, stop logged, run.sh went on at once" 'grep -q "^term$" $W/wcpd-calls && grep -q "wcpd stopped after about" $W/ra/card/wcp-result.txt && ! grep -q "killed" $W/ra/card/wcp-result.txt && grep -q "== DONE" $W/ra/card/wcp-result.txt && [ $((t1-t0)) -le 8 ]'
testboot "pw"
pw=$(cat $W/ra/card/wcp-wifi-password.txt 2>/dev/null)
[ -z "${RDEBUG:-}" ] || echo "  (debug: pw [$pw]; result lines: $(grep "password:" $W/ra/card/wcp-result.txt | head -2); fixed one in: $(grep -rl rcd330test $W/ra/card $W/ra/tmp 2>/dev/null | tr "\n" " "))"
check "trigger without a valid password: a random 12-character one, letters and digits" 'echo "$pw" | grep -qE "^[A-Za-z0-9]{12}$"'
check "... the same in wcp-result.txt and given to hostapd/wcpd, never the old fixed one" 'grep -q "password: $pw (made at random for this test)" $W/ra/card/wcp-result.txt && grep -q "^WCP_PSK=$pw$" $W/ra/tmp/run/wcp/ap.env && ! grep -rq rcd330test $W/ra/card $W/ra/tmp'
pw1=$pw; testboot ""; pw=$(cat $W/ra/card/wcp-wifi-password.txt 2>/dev/null)
check "empty trigger file: random again, a different one" 'echo "$pw" | grep -qE "^[A-Za-z0-9]{12}$" && [ "$pw" != "$pw1" ]'
rm $W/ra/dev/urandom; testboot "pw"
check "no random source: no password, no access point, no wcpd, nothing fixed" 'grep -q "no Wi-Fi password could be made" $W/ra/card/wcp-result.txt && [ ! -e $W/ra/card/wcp-wifi-password.txt ] && [ ! -f $W/wcpd-calls ]'
ln -sf /dev/urandom $W/ra/dev/urandom
# a wcpd stand-in that ignores TERM: killed after 12 s
mkw ignore
t0=$(date +%s); testboot "mypassword1"; t1=$(date +%s)
[ -z "${RDEBUG:-}" ] || echo "  (debug: TERM test took $((t1-t0)) s; $(grep -c "did not stop within 12 s: killed" $W/ra/card/wcp-result.txt) kill lines)"
check "wcpd ignores TERM: killed after 12 s, logged, nothing left running" 'grep -q "did not stop within 12 s: killed" $W/ra/card/wcp-result.txt && [ $((t1-t0)) -ge 12 ] && [ $((t1-t0)) -le 20 ] && ! pgrep -f "$W/ra/tmp/wcp/bin/wcpd" >/dev/null'
elif anysel ssh nodongle length standby dongle; then
    wifi_setup
fi

ED='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAjY+kEWfS6uAR3sBJKIXGkX5ZNIvEzngqc4sJm//rFG me@laptop'
EC='ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEru+RbAr3YsxMUqUlN3d3hikIffkuHADejCAtnQq2wAHlaTNowlPtD+Ax33kqj9kBFtGgtqRt9u+8r5ZnRWc+0='
RSA2K='ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQBAfGTxmgbG3cHiz+6h+ffTFNvJ6xeq+wJ82qwXRLCq2xSfQM/FxqlRWZdt9/haCnY1Ck3qnCCKHGUnHMIKVF1jiRWP4S3SK5zP2K8HjoyszsfRXE98wUmgWz8a/8QizUvO7JTAHzv7JjL+wygm1DOVHCjvEDnBeAyMYfCSeYn1/BWH/2QvVvsJV2r3r+kPDuS6LCEuxAGBabIAnqieGX2Js2csW4QYK3ABSQKid9ak5uXHhrBuWajwj1Utb0FA1WQ9SiiyXK9Wg9TRt3iroXpUlpVieDXsVqEjf8Cz1Ll0ksJ4aqEgKwzNbn6i4MCVsqRIifWcGcM1bMOSCjcj8yH6 laptop'
RSA1K='ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAAAgQB4Tfjm5s7iyr9E0+S8PWc53IsR5WuUJsQqE5atbkaJznVeyrV8L/qfFx5aslDVj85CJ4+1j95idjQ49t2GQBl8FdmLh6RkRLqwFggEzpE0cWfBMQotcKFwXUyW2BsR1NWPQOQPYS/P9v/bLI0WYevJqBTzatsUERPj6Bfscdxi1g== old'
tb() { # $1 = trigger text; then extra settings for the test boot. Card files are set up by the caller.
    # BGJ (optional): shell commands run in the background once the test's standby watcher has started (so its
    # sleeps count from the start of the test, not from boot 1)
    _t=$1; shift
    rm -f $W/ra/card/wcp-test* $W/ra/card/wcp-result.txt $W/ra/card/wcp-load.txt $W/wcpd-calls $W/db-calls $W/net-calls $W/power-in $W/load-calls; rm -rf $ST
    printf '%s\n' "$_t" > $W/ra/card/wcp-test
    if [ -n "${BGJ:-}" ]; then
        ( i=0; until grep -q "^watch " $W/wcpd-calls 2>/dev/null || [ $i -ge 300 ]; do sleep 0.2; i=$((i+1)); done; eval "$BGJ" ) &
    fi
    newboot c1; rs2; newboot c2; rs2 "$@"
    [ -n "${BGJ:-}" ] && wait; BGJ=
}
left() { pgrep -f "$W/ra/(opt/wcp|tmp/wcp/bin)/(wcpd|dropbearmulti|hostapd|busybox)" >/dev/null; }
before() { [ "$(grep -n -m1 "$1" $R1 | cut -d: -f1)" -lt "$(grep -n -m1 "$2" $R1 | cut -d: -f1)" ] 2>/dev/null; }
R1=$W/ra/card/wcp-result.txt
AK=$W/ra/pss2/wcp/ssh/authorized_keys
# stand-ins: wcpd (mkw above), hostapd, the package busybox's ifconfig/route/udhcpd, and dropbearmulti (records how
# it is started; TERM ends it)
ssh_setup() {
    mkw obey
    printf '#!%s sh\necho "hostapd $*" >> %s/net-calls\necho AP-ENABLED\ntrap "exit 0" TERM\nwhile :; do sleep 1; done\n' "$PWD/$OBBX" "$W" > $W/ra/xsrc/hostapd
    cp $W/ra/opt/wcp/busybox $W/bb-real 2>/dev/null
    printf '#!%s sh\ncase "$1" in ifconfig|route) echo "$*" >> %s/net-calls ;; udhcpd) echo "udhcpd" >> %s/net-calls; trap "exit 0" TERM; while :; do sleep 1; done ;; *) exec %s "$@" ;; esac\n' "$PWD/$OBBX" "$W" "$W" "$PWD/$OBBX" > $W/ra/opt/wcp/busybox
    printf '#!%s sh\nif [ "$1" = dropbearkey ]; then echo "key $*" >> %s/db-calls; case "$2" in -t) echo HOSTKEY > "$5" ;; -y) echo "Public key portion is:"; echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHOST root@radio"; echo "Fingerprint: SHA256:testfingerprint" ;; esac; exit 0; fi\necho "dropbear $*" >> %s/db-calls\ntrap "echo dbterm >> %s/db-calls; exit 0" TERM\nwhile :; do sleep 1; done\n' "$PWD/$OBBX" "$W" "$W" "$W" > $W/ra/xsrc/dropbearmulti
    chmod +x $W/ra/opt/wcp/busybox; repack $W/ra
    mkdir -p $W/ra/sys/class/net/wlan0
}
if sec ssh; then
echo "== run.sh: SSH (keys only, on the access point's address) and the standby grace time (sleep is real here)"
ssh_setup
rm -rf $W/ra/pss2/wcp/ssh
printf '%s\r\n# a comment\r\n\r\ncommand="sh" %s\r\nssh-dss AAAAB3NzaC1kc3MAAACBAP x\r\n%s\r\nssh-ed25519 AAAAB3NzaC1yc2EAAAADAQABAAAAgQ x\r\n%s\r\n%s\r\n%s\r\n' "$ED" "$ED" "$EC" "$RSA1K" "$RSA2K" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI$(printf %045d 0) x" > $W/ra/card/wcp-ssh-key.pub
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2
check "SSH: the three good keys installed (ed25519, ecdsa, rsa 2048), CR removed, nothing else" '[ "$(cat $AK)" = "$(printf "%s\n%s\n%s" "$ED" "$EC" "$RSA2K")" ]'
check "SSH: refused with reasons: options before the key, ssh-dss, key not of its type, RSA 1024, bad length" 'grep -q "line 4 refused: characters other than" $R1 && grep -q "line 5 refused: type .ssh-dss. not accepted" $R1 && grep -q "line 7 refused: the key does not belong to type ssh-ed25519" $R1 && grep -q "line 8 refused: wrong key length for ssh-rsa" $R1 && grep -q "line 10 refused: wrong key length for ssh-ed25519" $R1'
check "SSH: key folder 700, authorized_keys 600, host key made once with dropbearkey (ed25519) and kept in /pss2/wcp/ssh" '[ "$(stat -c %a $W/ra/pss2/wcp/ssh)" = 700 ] && [ "$(stat -c %a $AK)" = 600 ] && [ "$(stat -c %a $W/ra/pss2/wcp/ssh/host_ed25519)" = 600 ] && [ "$(grep -c "key dropbearkey -t ed25519 -f $W/ra/pss2/wcp/ssh/host_ed25519" $W/db-calls)" = 1 ]'
check "SSH: the host key fingerprint is on the card" 'grep -q "Fingerprint: SHA256:testfingerprint" $R1 && grep -q "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHOST" $R1'
check "SSH: dropbear on 192.168.43.1:22 only, keys from /pss2/wcp/ssh, no forwarding to the radio's network, 3 tries; after the access point" '[ "$(grep "^dropbear " $W/db-calls)" = "dropbear dropbear -F -E -j -k -T 3 -p 192.168.43.1:22 -r $W/ra/pss2/wcp/ssh/host_ed25519 -D $W/ra/pss2/wcp/ssh -P $W/ra/tmp/wcp/dropbear.pid" ] && grep -n "" $R1 | grep -q "access point up: mode" && [ "$(grep -n "access point up: mode" $R1 | cut -d: -f1)" -lt "$(grep -n "SSH: listening" $R1 | cut -d: -f1)" ]'
check "SSH: stopped at the end with the rest, logged, nothing left running" 'grep -q "^dbterm$" $W/db-calls && grep -q "SSH: stopped (end of the test)" $R1 && ! left'
check "standby watcher started (wcpd --power-watch with wcp-vmf), translator told the power file, stopped at the end" 'grep -q "^watch $W/ra/tmp/wcp/power $W/ra/tmp/wcp/bin/wcp-vmf$" $W/wcpd-calls && grep -q "^WCP_POWER_FILE=$W/ra/tmp/wcp/power$" $W/ra/tmp/run/wcp/ap.env && grep -q "standby watcher stopped (last state: awake)" $R1'
check "end of the test: Bluetooth switched off" 'grep -q "^hci-down hci0$" $W/wcpd-calls && grep -q "bluetooth: hci0 down" $R1'
check "load log: started once in the test boot with /tmp/wcp/load.log, before the modules and the dongle steps" '[ "$(grep -c "^loadlog " $W/load-calls)" = 1 ] && grep -q "^loadlog $W/ra/tmp/wcp/load.log$" $W/load-calls && before "load log started (pid" "== i2c" && before "load log started (pid" "loading arc4"'
check "load log: stopped with TERM after the end of the test (wcpd stopped first), its summary on the card as wcp-load.txt" 'grep -q "^loadterm$" $W/load-calls && before "end of the test" "load log stopped (summary" && before "wcpd stopped after" "load log stopped (summary" && [ "$(cat $W/ra/card/wcp-load.txt)" = "$(printf "stand-in load log\nsummary-stand-in")" ] && ! left'
tb "mypassword1"
check "SSH: second test keeps the host key (no new one)" '[ "$(grep -c "key dropbearkey -t" $W/db-calls)" = 0 ] && grep -q "^dropbear " $W/db-calls'
rm $W/ra/card/wcp-ssh-key.pub; tb "mypassword1"
check "SSH: no wcp-ssh-key.pub: SSH off, old keys removed, no dropbear" '[ ! -e $AK ] && ! grep -q "^dropbear " $W/db-calls 2>/dev/null && grep -q "no wcp-ssh-key.pub on the card, SSH stays off" $R1'
printf '%s\n' "$ED" > $W/ra/card/wcp-ssh-key.pub; : > $W/ra/card/wcp-ssh-off; tb "mypassword1"
check "SSH: wcp-ssh-off on the card: off, no dropbear" '! grep -q "^dropbear " $W/db-calls 2>/dev/null && grep -q "SSH: off (wcp-ssh-off on the card)" $R1'
rm $W/ra/card/wcp-ssh-off; printf '%s\n%s\n' "$RSA1K" 'from="1.2.3.4" ssh-ed25519 AAAA' > $W/ra/card/wcp-ssh-key.pub; tb "mypassword1"
check "SSH: only refused keys: no SSH, no authorized_keys" '! grep -q "^dropbear " $W/db-calls 2>/dev/null && [ ! -e $AK ] && grep -q "no usable key: SSH stays off" $R1'
printf '%s\n' "$ED" > $W/ra/card/wcp-ssh-key.pub
BGJ=': > $W/ra/card/wcp-ssh-off'; tb "mypassword1" STEP=1 TICK=1 ROUNDS=5
check "SSH: wcp-ssh-off put on the card mid-test: stopped within a round" 'grep -q "SSH: stopped (wcp-ssh-off on the card)" $R1 && grep -q "^dbterm$" $W/db-calls && ! left'
rm -f $W/ra/card/wcp-ssh-off
rm -rf $W/ra/sys/class/net/wlan0; tb "mypassword1"
check "SSH: no access point (no wlan0): no SSH, said so" '! grep -q "^dropbear " $W/db-calls 2>/dev/null && grep -q "SSH: needs the access point" $R1'
mkdir -p $W/ra/sys/class/net/wlan0
elif anysel nodongle length standby dongle; then
    ssh_setup; rm -rf $W/ra/pss2/wcp/ssh; printf '%s\n' "$ED" > $W/ra/card/wcp-ssh-key.pub
fi
if sec nodongle; then
echo "== run.sh without the dongle (no wlan0, no hci0): the test still runs its full time, with the load log"
rm -rf $W/ra/sys/class/net/wlan0 $W/ra/sys/class/bluetooth/hci0
rm -f $W/load-calls $R1 $W/ra/card/wcp-load.txt $W/load-mid.txt $W/res-mid.txt $W/np-time $W/sync-calls
# in the background: note when the test boot's rounds begin (run.sh's log in RAM), take a copy of the card's
# wcp-load.txt 2.5 s later and of its wcp-result.txt in the middle of the rounds
( i=0; until grep -q "nothing to pair" $W/ra/tmp/wcp/result.log 2>/dev/null || [ $i -ge 600 ]; do sleep 0.1; i=$((i+1)); done; date +%s > $W/np-time
  sleep 2.5; cp $W/ra/card/wcp-load.txt $W/load-mid.txt 2>/dev/null; sleep 3; cp $R1 $W/res-mid.txt 2>/dev/null ) &
tb "mypassword1" STEP=1 TICK=1 ROUNDS=8; t1=$(date +%s); wait
check "no dongle: said so, no wcpd, no watcher, no access point, no SSH" 'grep -q "no Wi-Fi access point and no Bluetooth (no dongle?): nothing to pair" $R1 && [ ! -f $W/wcpd-calls ] && ! grep -q "standby watcher" $R1 && [ ! -f $W/net-calls ] && [ ! -f $W/db-calls ]'
check "no dongle: the rounds still run (8 x 1 s here; 40 x 30 s on the radio), then the normal end" '[ $((t1-$(cat $W/np-time))) -ge 8 ] && before "nothing to pair" "end of the test" && grep -q "== DONE" $R1'
check "no dongle: load log started, stopped with TERM after the end, summary copied to the card, nothing left running" '[ "$(grep -c "^loadlog $W/ra/tmp/wcp/load.log$" $W/load-calls)" = 1 ] && grep -q "^loadterm$" $W/load-calls && before "end of the test" "load log stopped (summary" && grep -q "^summary-stand-in$" $W/ra/card/wcp-load.txt && ! left'
check "no dongle: wcp-load.txt is on the card already during the rounds, not only at the end" 'grep -q "^stand-in load log$" $W/load-mid.txt && ! grep -q summary-stand-in $W/load-mid.txt'
check "fewer card writes: run.sh's log in RAM, on the card after the first round (about 30 s on the radio), every 2nd round (60 s) and at the end, not line by line" '[ -s $W/ra/tmp/wcp/result.log ] && grep -q "nothing to pair" $W/res-mid.txt && ! grep -q "end of the test" $W/res-mid.txt && cmp -s $W/ra/tmp/wcp/result.log $R1'
check "fewer card writes: a whole no-dongle test boot (8 rounds) syncs $(grep -c "" $W/sync-calls) times (status notes, history windows, copies at rounds 4 and 8 and the end), not once per line (about 100 lines logged)" '[ "$(grep -c "" $W/sync-calls)" -le 40 ] && [ "$(grep -c "" $R1)" -ge 60 ]'
check "W005 logging: wait for wlan0/hci0 and the kernel log tail after the modules, card copy times, two thread tables (wcp-threads.txt), status note: no dongle" 'grep -q "^== waited [0-9]* s for wlan0 and hci0: wlan0 no, hci0 no$" $R1 && grep -q "^== kernel log, last 40 lines after loading the modules$" $R1 && grep -qE "^\(card copy at up=[0-9]+: [0-9]+ ms\)$" $R1 && [ "$(grep -c "^== the main loop.s start, uptime \|^== the end of the test, uptime " $W/ra/card/wcp-threads.txt)" = 2 ] && grep -q "no dongle seen (no wlan0, no hci0)" $W/ra/card/wcp-status.txt'
fi
lenrun() { # $1 = wcp-minutes.txt text or "-" for none; $2 = uptime the radio jumps to 3 s into the test
    rm -f $W/load-calls $W/ra/card/wcp-minutes.txt; [ "$1" = - ] || printf '%s\n' "$1" > $W/ra/card/wcp-minutes.txt
    rm -f $W/ra/tmp/wcp/result.log
    ( i=0; until grep -q "nothing to pair" $W/ra/tmp/wcp/result.log 2>/dev/null || [ $i -ge 900 ]; do sleep 0.1; i=$((i+1)); done
      sleep 2; echo "$2 1.00" > $W/ra/proc/uptime ) &
    tb "mypassword1" STEP=1 TICK=1 ROUNDS=; wait; echo "20.00 1.00" > $W/ra/proc/uptime; }
if sec length; then
echo "== the test's length: 5 minutes from the test boot's start (uptime), wcp-minutes.txt changes it (no ROUNDS here)"
issel nodongle || rm -rf $W/ra/sys/class/net/wlan0 $W/ra/sys/class/bluetooth/hci0   # (without the dongle, as nodongle leaves it)
lenrun - 330.00
check "default: 5 minutes from the test boot's start (uptime 20 -> 320), ends once the uptime is past it; load summary and the last copy at that end" 'grep -q "^test length: 5 minutes (default), from uptime 20 s to 320 s$" $R1 && grep -q "this test runs 5 minutes from the test boot.s start (until uptime 320 s)\|The test still runs 5 minutes from the test boot.s start (until uptime 320 s)" $R1 && grep -q "^== 330.00 1.00 end of the test$" $R1 && grep -q "^summary-stand-in$" $W/ra/card/wcp-load.txt && tail -n 1 $R1 | grep -q "^== DONE$" && grep -q "test ended" $W/ra/card/wcp-status.txt && grep -q "5 minutes, until uptime 320 s" $W/ra/card/wcp-status.txt'
lenrun 2 150.00
check "wcp-minutes.txt 2: 2 minutes (uptime 20 -> 140)" 'grep -q "^test length: 2 minutes (from wcp-minutes.txt), from uptime 20 s to 140 s$" $R1 && grep -q "^== 150.00 1.00 end of the test$" $R1'
lenrun 61 330.00
check "wcp-minutes.txt 61: not 1 to 60, so the default, said why" 'grep -q "^test length: 5 minutes (wcp-minutes.txt not a number 1 to 60: the default), from uptime 20 s to 320 s$" $R1'
lenrun "3x" 330.00
check "wcp-minutes.txt 3x: the default" 'grep -q "^test length: 5 minutes (wcp-minutes.txt not a number 1 to 60: the default)" $R1'
rm -f $W/ra/card/wcp-minutes.txt
fi
if anysel nodongle length standby dongle; then
mkdir -p $W/ra/sys/class/net/wlan0 $W/ra/sys/class/bluetooth/hci0
fi

if sec standby; then
# standby: the watcher stand-in copies $W/power-in into run.sh's power file; times in whole seconds (TICK=1)
BGJ='sleep 1; echo standby > $W/power-in'; t0=$(date +%s); tb "mypassword1" STEP=1 TICK=1 ROUNDS=9 WCP_STANDBY_GRACE=3; t1=$(date +%s)
check "standby, no wake: logged at once, Wi-Fi/SSH/Bluetooth stay on for the grace time" 'grep -q "standby: the radio went to standby" $R1 && grep -q "stay on for 3 s" $R1'
check "... then after 3 s: SSH stopped, wcpd stopped (TERM), Bluetooth off, access point and address server stopped, logged" 'grep -q "still in standby after 3 s: Wi-Fi access point, SSH and Bluetooth off" $R1 && grep -q "SSH: stopped (standby)" $R1 && grep -q "^term$" $W/wcpd-calls && grep -q "^hci-down hci0$" $W/wcpd-calls && grep -q "wlan0 down" $W/net-calls'
check "... the order: standby, grace, off; the test still ends on time, nothing left running" '[ "$(grep -n "went to standby" $R1 | cut -d: -f1)" -lt "$(grep -n "still in standby after" $R1 | cut -d: -f1)" ] && grep -q "== DONE" $R1 && [ $((t1-t0)) -le 30 ] && ! left && grep -q "last state: standby" $R1'
BGJ='sleep 1; echo standby > $W/power-in; sleep 2; echo awake > $W/power-in'; tb "mypassword1" STEP=1 TICK=1 ROUNDS=8 WCP_STANDBY_GRACE=6
check "standby, awake again within the grace time: nothing switched off, logged" 'grep -q "awake again after about [0-9]* s (within the grace time): nothing was switched off" $R1 && ! grep -q "still in standby after" $R1 && [ "$(grep -c "^term$" $W/wcpd-calls)" = 1 ] && [ "$(grep -c "^start " $W/wcpd-calls)" = 1 ] && [ "$(grep -c "^hostapd" $W/net-calls)" = 1 ]'
BGJ='sleep 1; echo standby > $W/power-in; sleep 5; echo awake > $W/power-in'; tb "mypassword1" STEP=1 TICK=1 ROUNDS=11 WCP_STANDBY_GRACE=2
check "standby longer than the grace time, then awake within the test: all three come back" 'grep -q "still in standby after 2 s" $R1 && grep -q "awake again after about [0-9]* s: Wi-Fi, SSH and Bluetooth come back" $R1 && grep -q "wcpd started again" $R1'
check "... wcpd started twice with the same settings, hostapd twice (same mode and channel), dropbear twice, ended cleanly" '[ "$(grep -c "^start $W/ra/tmp/run/wcp/ap.env$" $W/wcpd-calls)" = 2 ] && [ "$(grep -c "^hostapd" $W/net-calls)" = 2 ] && [ "$(grep -c "^dropbear " $W/db-calls)" = 2 ] && [ "$(grep -c "^term$" $W/wcpd-calls)" = 2 ] && ! left'
printf '0\n' > $W/ra/card/wcp-standby.txt
BGJ='sleep 1; echo standby > $W/power-in'; tb "mypassword1" STEP=1 TICK=1 ROUNDS=6
check "wcp-standby.txt 0: off at the first look after standby" 'grep -q "stay on for 0 s" $R1 && grep -q "still in standby after 0 s" $R1'
printf 'soon\n' > $W/ra/card/wcp-standby.txt; tb "mypassword1"
check "wcp-standby.txt not a number: ignored, said so, 120 s" 'grep -q "wcp-standby.txt: .soon. is not a number" $R1 && grep -q "grace time 120 s" $R1'
rm -f $W/ra/card/wcp-standby.txt
mkw ignore
BGJ='sleep 1; echo standby > $W/power-in'; tb "mypassword1" STEP=1 TICK=1 ROUNDS=4 WCP_STANDBY_GRACE=1
check "standby with a wcpd that ignores TERM: killed after 12 s, watcher killed too, nothing left running" 'grep -q "did not stop within 12 s: killed" $R1 && grep -q "== DONE" $R1 && ! left'
touch $W/ra/card/wcp-listen; mkw obey; tb "mypassword1"
check "listen test: no power file for wcpd (it has no session to end), the watcher still runs" '! grep -q WCP_POWER_FILE $W/ra/tmp/run/wcp/ap.env && grep -q "^watch " $W/wcpd-calls'
rm -f $W/ra/card/wcp-listen $W/ra/card/wcp-ssh-key.pub
fi
if sec dongle; then
echo "== W008: Wi-Fi country, the access point's country/Apple element (W007 settings as the last try), dongle trip log, driver CD"
mkw obey
HC=$W/ra/tmp/wcp/hostapd.conf
cp $W/stubs2/dmesg $W/dmesg.keep
printf '#!/bin/sh\necho "$0 $*" >> %s/stub-calls\n[ -f %s/dmesg-out ] && cat %s/dmesg-out\nexit 0\n' "$W" "$W" "$W" > $W/stubs2/dmesg; chmod +x $W/stubs2/dmesg
printf '[   12.000001] mmc0: before wait_for_completion\n[   58.072617] usb 1-1: new high speed USB device number 2 using fsl-ehci\n[   58.902561] usb 1-1: USB disconnect, device number 2\n[   59.013313] RoleSwitch test line: mode 1\n' > $W/dmesg-out
# the driver's view (as its proc files print it) and its parameter
mkdir -p $W/ra/sys/module/8821cu/parameters $W/ra/proc/net/rtl8821cu/wlan0
echo GB > $W/ra/sys/module/8821cu/parameters/rtw_country_code
echo '"GB", 0x26 ac' > $W/ra/proc/net/rtl8821cu/wlan0/country_code
printf '"GB", 0x26 ac\nch:  1, freq:2412, scan_type:0\nch:  6, freq:2437, scan_type:0\nch: 36, freq:5180, scan_type:0\nch: 52, freq:5260, scan_type:1\ntotal ch number:32\n' > $W/ra/proc/net/rtl8821cu/wlan0/chan_plan
# USB: the radio's root hub and the dongle; the eject stand-in records each call and "ejects" with $W/eject-works
U=$W/ra/sys/bus/usb/devices
usbdev() { mkdir -p "${U:?}/$1"; echo $2 > "$U/$1/idVendor"; echo $3 > "$U/$1/idProduct"; echo 480 > "$U/$1/speed"; echo $4 > "$U/$1/devnum"; }
rm -rf "${U:?}"/usb1 "${U:?}"/1-1; usbdev usb1 1d6b 0002 1; usbdev 1-1 0bda c820 2; mkdir -p "$U/1-1/power"; echo active > "$U/1-1/power/runtime_status"
printf '#!%s sh\necho "eject $1" >> %s/eject-calls\n[ -f %s/eject-works ] && echo c820 > "$1/idProduct"\necho ejected\nexit 0\n' "$PWD/$OBBX" "$W" "$W" > $W/ra/xsrc/wcp-eject
repack $W/ra
rm -f $W/eject-calls $W/eject-works $W/ra/card/wcp-country.txt
tb "mypassword1" STEP=1 TICK=1 ROUNDS=3
check "country: default GB, given to the driver at insmod (rtw_country_code=GB), logged" 'grep -q "8821cu.ko rtw_country_code=GB$" $W/stub-calls && grep -q "^== Wi-Fi country: GB (default)$" $R1 && grep -q "^  result 0 (rtw_country_code=GB)" $R1 && [ "$(grep -c "rtw_country_code" $W/stub-calls)" = 1 ]'
check "the driver's view logged after loading it and once the access point is up (its parameter, its country, the lines for channels 36 and 6)" 'grep -q "^== Wi-Fi country in the driver (after loading the driver): parameter .GB.; country \"GB\", 0x26 ac" $R1 && grep -q "^== Wi-Fi country in the driver (access point up)" $R1 && grep -q "ch:  6, freq:2437, scan_type:0;ch: 36, freq:5180, scan_type:0;total ch number:32;" $R1 && ! grep -q "ch: 52" $R1'
check "access point: 5 GHz channel 36 first, with the country (802.11d) and Apple's element for 5 GHz in beacons and association answers" 'grep -qx "country_code=GB" $HC && grep -qx "ieee80211d=1" $HC && grep -qx "hw_mode=a" $HC && grep -qx "channel=36" $HC && grep -qx "vendor_elements=dd0800a0400000020021" $HC && grep -qx "assocresp_elements=dd0800a0400000020021" $HC && grep -q "^access point up: mode a channel 36, country GB + Apple element$" $R1'
check "the Apple element: Apple's OUI 00:A0:40, 8 bytes, as mofman's mod sends it" 'v=$(sed -n "s/^vendor_elements=//p" $HC); [ "${v#dd08}" != "$v" ] && [ "$(printf %s "$v" | cut -c5-10)" = 00a040 ] && [ ${#v} = 20 ]'
check "dongle trip log after loading the drivers: USB devices with speed and power state, wlan0/hci0/usb0, the last role switch, the kernel's USB lines (not the card's)" 'grep -q "^== dongle (after loading the drivers) up=[0-9.]*: usb: 1-1=0bda:c820/480/active usb1=1d6b:0002/480/?; wlan0 yes (?); hci0 yes; usb0 no; last role switch: \[   59.013313\] RoleSwitch test line: mode 1; USB disks: none$" $R1 && grep -q "^  k: \[   58.902561\] usb 1-1: USB disconnect, device number 2$" $R1 && ! grep -q "k: .*mmc0" $R1'
check "... and at the end of the test, with no kernel lines repeated; nothing about the CD (none there)" 'grep -q "^== dongle (end of the test)" $R1 && [ "$(grep -c "k: \[   58.902561\]" $R1)" = 1 ] && grep -q "^  k: no new USB lines in the kernel log$" $R1 && ! grep -q "driver CD" $R1 && [ ! -f $W/eject-calls ]'
# country from the card; hostapd refuses the 5 GHz band (as without channel 36): 2.4 GHz channel 6 with the 2.4 GHz element
printf ' de \r\n' > $W/ra/card/wcp-country.txt
printf '#!%s sh\necho "hostapd $*" >> %s/net-calls\ngrep -q "^hw_mode=a" "$1" && { echo "channel 36 not allowed"; exit 1; }\necho AP-ENABLED\ntrap "exit 0" TERM\nwhile :; do sleep 1; done\n' "$PWD/$OBBX" "$W" > $W/ra/xsrc/hostapd; repack $W/ra
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2
check "wcp-country.txt ' de ': DE (spaces and CR taken off, upper case), to the driver and hostapd" 'grep -q "8821cu.ko rtw_country_code=DE$" $W/stub-calls && grep -q "^== Wi-Fi country: DE (from wcp-country.txt)$" $R1 && grep -qx "country_code=DE" $HC'
check "5 GHz refused: 2.4 GHz channel 6, with the 2.4 GHz Apple element; the 5 GHz try logged as failed" 'grep -qx "hw_mode=g" $HC && grep -qx "channel=6" $HC && grep -qx "vendor_elements=dd0800a0400000020022" $HC && grep -q "^access point failed: mode a channel 36, country DE + Apple element$" $R1 && grep -q "^access point up: mode g channel 6, country DE + Apple element$" $R1 && grep -q "^WCP_CHANNEL=6$" $W/ra/tmp/run/wcp/ap.env'
for bad in Germany 1D "D E" ""; do
    printf '%s\n' "$bad" > $W/ra/card/wcp-country.txt; tb "mypassword1"
    check "wcp-country.txt '$bad': not two letters, so the default GB, said why" 'grep -q "^== Wi-Fi country: GB (wcp-country.txt is not two letters: the default)$" $R1 && grep -q "8821cu.ko rtw_country_code=GB$" $W/stub-calls'
done
rm -f $W/ra/card/wcp-country.txt
# hostapd refuses any country/element: the last tries are exactly W007's settings
printf '#!%s sh\necho "hostapd $*" >> %s/net-calls\ngrep -q "^country_code=" "$1" && { echo "Line 4: unknown"; exit 1; }\necho AP-ENABLED\ntrap "exit 0" TERM\nwhile :; do sleep 1; done\n' "$PWD/$OBBX" "$W" > $W/ra/xsrc/hostapd; repack $W/ra
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2
check "hostapd refuses the new settings on both bands: then 5 GHz channel 36 with W007's settings, the conf exactly as W007 wrote it" '[ "$(grep -c "^hostapd " $W/net-calls)" = 3 ] && grep -q "^access point up: mode a channel 36, W007 settings: no country, no Apple element$" $R1 && [ "$(cat $HC)" = "$(printf "interface=wlan0\ndriver=nl80211\nssid=RCD330-TEST\nhw_mode=a\nchannel=36\nieee80211n=1\nwmm_enabled=1\nwpa=2\nwpa_key_mgmt=WPA-PSK\nrsn_pairwise=CCMP\nwpa_passphrase=mypassword1")" ]'
printf '#!%s sh\necho "hostapd $*" >> %s/net-calls\necho AP-ENABLED\ntrap "exit 0" TERM\nwhile :; do sleep 1; done\n' "$PWD/$OBBX" "$W" > $W/ra/xsrc/hostapd; repack $W/ra
# Wi-Fi diagnostics (17 Dec 2026): wcp-hostapd-debug (hostapd -dd -t) and wcp-ap.txt "open"; without them nothing changes
rm -f $W/ra/card/wcp-hostapd-debug $W/ra/card/wcp-ap.txt
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2
check "no diagnostic card files: hostapd's command line is only the conf, the conf has the WPA2 lines, nothing said" '[ "$(grep "^hostapd " $W/net-calls)" = "hostapd $W/ra/tmp/wcp/hostapd.conf" ] && grep -qx wpa=2 $HC && grep -qx "wpa_passphrase=mypassword1" $HC && ! grep -q "hostapd debug\|wcp-ap.txt\|OPEN" $R1'
: > $W/ra/card/wcp-hostapd-debug; printf 'open\r\n' > $W/ra/card/wcp-ap.txt
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2
check "wcp-hostapd-debug: hostapd -dd -t (never -K); wcp-ap.txt 'open' (CR taken off): no wpa lines at all, both logged" '[ "$(grep "^hostapd " $W/net-calls)" = "hostapd -dd -t $W/ra/tmp/wcp/hostapd.conf" ] && ! grep -q "^wpa" $HC && grep -qx "ssid=RCD330-TEST" $HC && grep -qx "hw_mode=a" $HC && grep -q "^== hostapd debug output on (wcp-hostapd-debug)$" $R1 && grep -q "^== access point OPEN, no password (wcp-ap.txt)" $R1 && grep -q "^access point up: mode a channel 36, country GB + Apple element, OPEN (no password)$" $R1'
rm -f $W/ra/card/wcp-hostapd-debug; echo wpa3 > $W/ra/card/wcp-ap.txt
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2
check "wcp-ap.txt with an unknown word: the normal WPA2 access point, said why; no debug without the file" '[ "$(grep "^hostapd " $W/net-calls)" = "hostapd $W/ra/tmp/wcp/hostapd.conf" ] && grep -qx wpa=2 $HC && grep -q "^== wcp-ap.txt: \"wpa3\" is not known (only \"open\"): the normal WPA2 access point$" $R1'
rm -f $W/ra/card/wcp-ap.txt
# a wireless session (the translator's flag file) and the dongle going and coming during the test
BGJ='sleep 1; echo x > $W/ra/tmp/wcp/wireless-session; sleep 2; rm -f $W/ra/tmp/wcp/wireless-session; sleep 1; echo "[   80.100000] usb 1-1: USB disconnect, device number 2" >> $W/dmesg-out; rm -rf $W/ra/sys/class/net/wlan0 "${U:?}/1-1"; sleep 2; mkdir -p $W/ra/sys/class/net/wlan0; usbdev 1-1 0bda c820 3'
tb "mypassword1" STEP=1 TICK=1 ROUNDS=9
check "wireless session start and end (the flag file) each logged once with the dongle's state" '[ "$(grep -c "^== dongle (wireless session start)" $R1)" = 1 ] && [ "$(grep -c "^== dongle (wireless session end)" $R1)" = 1 ] && before "dongle (wireless session start)" "dongle (wireless session end)"'
check "dongle loss logged (wlan0 gone, the USB device gone, the new kernel line), then its return; nothing restarted" 'grep -q "^== dongle (dongle LOST: wlan0 y->n, hci0 y->y) up=[0-9.]*: usb: usb1=1d6b:0002/480/?; wlan0 no; hci0 yes;" $R1 && grep -q "^  k: \[   80.100000\] usb 1-1: USB disconnect, device number 2$" $R1 && grep -q "^== dongle (dongle came: wlan0 n->y, hci0 y->y)" $R1 && ! grep -q "Wi-Fi and Bluetooth are started only at" $R1 && [ "$(grep -c "^hostapd " $W/net-calls)" = 1 ] && [ "$(grep -c "^start " $W/wcpd-calls)" = 1 ] && ! left'
# the driver CD: at the start (ejected), then one that stays a CD (3 tries), re-plugged (3 new), the cap of 12
usbdev 1-1 0bda 1a2b 2; : > $W/eject-works
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2 CDSTEP=1
check "driver CD at the test's start: ejected once (try 1 of 3), before the drivers load" '[ "$(grep -c "" $W/eject-calls)" = 1 ] && grep -q "^eject $U/1-1$" $W/eject-calls && grep -q "^== [0-9.]* driver CD (test start): 1-1 is 0bda:1a2b (device 2): eject, try 1 of 3$" $R1 && grep -q "^  eject exit 0 ejected; USB disks mounted by the radio: none$" $R1 && before "driver CD (test start)" "loading arc4"'
rm -f $W/eject-calls $W/eject-works; usbdev 1-1 0bda c820 2
BGJ='sleep 1; usbdev 1-1 0bda 1a2b 4; sleep 6; usbdev 1-1 0bda 1a2b 5'
tb "mypassword1" STEP=1 TICK=1 ROUNDS=12 CDSTEP=1
check "a driver CD appearing during the test is ejected, at most 3 tries per device (port + device number), a re-plugged one 3 more" '[ "$(grep -c "" $W/eject-calls)" = 6 ] && [ "$(grep -c "driver CD (during the test): 1-1 is 0bda:1a2b (device 4): eject, try [123] of 3" $R1)" = 3 ] && [ "$(grep -c "driver CD (during the test): 1-1 is 0bda:1a2b (device 5): eject, try [123] of 3" $R1)" = 3 ] && ! grep -q "try 4 of 3" $R1 && grep -q "== DONE" $R1'
rm -f $W/eject-calls; usbdev 1-1 0bda c820 2
BGJ='for d in 11 12 13 14 15; do usbdev 1-1 0bda 1a2b $d; sleep 3.2; done'
tb "mypassword1" STEP=1 TICK=1 ROUNDS=18 CDSTEP=1
check "at most 12 eject tries in one test, said once" '[ "$(grep -c "" $W/eject-calls)" = 12 ] && [ "$(grep -c "12 eject tries in this test already: no more" $R1)" = 1 ]'
rm -f $W/eject-calls; usbdev 1-1 0bda c820 2
# no dongle at the start; it comes during the test (a late plug-in)
rm -rf $W/ra/sys/class/net/wlan0 $W/ra/sys/class/bluetooth/hci0
( i=0; until grep -q "nothing to pair" $W/ra/tmp/wcp/result.log 2>/dev/null || [ $i -ge 600 ]; do sleep 0.1; i=$((i+1)); done; sleep 1; mkdir -p $W/ra/sys/class/net/wlan0 $W/ra/sys/class/bluetooth/hci0 ) &
tb "mypassword1" STEP=1 TICK=1 ROUNDS=4; wait
check "no dongle at the start, then it comes (a late plug-in): logged, said that this test does not start it" 'grep -q "^== dongle (dongle came: wlan0 n->y, hci0 n->y)" $R1 && grep -q "Wi-Fi and Bluetooth are started only at the test.s start: not in this test" $R1 && [ ! -f $W/wcpd-calls ] && ! left'
mkdir -p $W/ra/sys/class/net/wlan0 $W/ra/sys/class/bluetooth/hci0
cp $W/dmesg.keep $W/stubs2/dmesg; rm -f $W/dmesg-out
rm -rf $W/ra/sys/module/8821cu $W/ra/proc/net/rtl8821cu "${U:?}/1-1" "${U:?}/usb1"
fi

PP=$PKG/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONES.tar
PPR=$PKG/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONESREMOVE.tar
if anysel phones package; then
tar -xOf $PP script/after_app_update.sh > $W/pinstall.sh
tar -xOf $PPR script/after_app_update.sh > $W/premove.sh
fi
if sec phones; then
echo "== WCPPHONES (the Phones button; its own folder /opt/wcpui)"
ui() { tar -xf $PP -C $1 opt/wcpui; }                   # as the updater does: tar -xvf <pkg> opt/wcpui -C /
# (WCPREMOVE is gone since W007: back to stock = a flash of the plain VW update, modelled nowhere here; the emulator ran it)
stock() { cmp -s $1/opt/launch.sh $W/launch.orig && cmp -s $1/pss1/stdplus.ini $W/ini.orig; }
gone() { [ ! -e $1/opt/wcp ] && [ ! -e $1/opt/wcpui ] && [ ! -e $1/pss2/wcp ] && [ ! -e $1/pss2/wcpui ]; }
# A WCPFULL flash over an installed radio: the updater unpacks the update file's own opt/launch.sh (so every line we
# added is gone), the radio's own after-script runs (stood in), then ours (old /opt/wcp out, our files from the stick
# back in, the wireless steps). /opt/wcpui and
# /pss2/wcpui stay (the updater never deletes them), so the Phones button is off until WCPPHONES goes on again.
# /pss1/stdplus.ini: rcS copies the reflashed /opt/stdplus.ini over it at the next start (modelled as the stock file).
i8() { cp $W/launch.orig $1/opt/launch.sh; chmod 755 $1/opt/launch.sh; cp $W/ini.orig $1/pss1/stdplus.ini
       stick $1 $PS; run $1 $W/installF.sh; }
ip() { ui $1; run $1 $W/pinstall.sh "WCPUI_SH=$SH"; }
rp() { tar -xf $PPR -C $1 opt/wcpui; run $1 $W/premove.sh; }

newroot $W/p1 $PS; run $W/p1 $W/installF.sh
cp $W/p1/opt/launch.sh $W/launch.8; cp $W/p1/pss1/stdplus.ini $W/ini.8
ip $W/p1
check "FULL then PHONES: exactly two lines of ours" '[ "$(grep -c /opt/wcpui/ $W/p1/opt/launch.sh)" = 2 ]'
check "FULL then PHONES: our first line sits where the pwr_agent line was, check.sh line is the last" '[ "$(grep -n /opt/wcpui/ $W/p1/opt/launch.sh | cut -d: -f1 | tr "\n" " ")" = "$(grep -n "^./pwr_agent -o -v &$" $W/launch.orig | cut -d: -f1) $(grep -c "" $W/p1/opt/launch.sh) " ]'
check "FULL then PHONES: every other line as before (the wireless lines too)" '[ "$(grep -v /opt/wcpui/ $W/p1/opt/launch.sh)" = "$(grep -v "^./pwr_agent -o -v &$" $W/launch.8)" ]'
check "FULL then PHONES: no bare pwr_agent line left, the new line starts it in the background both ways" '! grep -q "^./pwr_agent" $W/p1/opt/launch.sh && grep -q "libwcpui.so.* ./pwr_agent -o -v & else ./pwr_agent -o -v & fi$" $W/p1/opt/launch.sh'
check "FULL then PHONES: saved copy = launch.sh of before, byte for byte" 'cmp -s $W/p1/opt/wcpui/launch.sh.before $W/launch.8'
check "FULL then PHONES: stdplus.ini not touched (version mark stays $MKF)" 'cmp -s $W/p1/pss1/stdplus.ini $W/ini.8'
check "FULL then PHONES: switched on, files executable, launch.sh executable" '[ -f $W/p1/pss2/wcpui/enabled ] && [ -x $W/p1/opt/wcpui/libwcpui.so ] && [ -x $W/p1/opt/wcpui/check.sh ] && [ -x $W/p1/opt/launch.sh ]'
check "FULL then PHONES: no temporary files left" '[ -z "$(ls $W/p1/opt/ | grep wcpui-)" ]'
pa=$(sum $W/p1/opt/launch.sh)
echo "signal 11 pc 0" > $W/p1/pss2/wcpui/disabled; echo 2 > $W/p1/pss2/wcpui/start-fails
ip $W/p1
check "PHONES again: launch.sh unchanged, switched on again (disabled note and counters cleared)" '[ "$(sum $W/p1/opt/launch.sh)" = "$pa" ] && [ -f $W/p1/pss2/wcpui/enabled ] && [ ! -e $W/p1/pss2/wcpui/disabled ] && [ ! -e $W/p1/pss2/wcpui/start-fails ]'
i8 $W/p1
check "FULL again over both: the Phones lines are gone (button off), launch.sh and stdplus.ini = a fresh WCPFULL install" 'cmp -s $W/p1/opt/launch.sh $W/launch.8 && cmp -s $W/p1/pss1/stdplus.ini $W/ini.8 && [ -d $W/p1/opt/wcpui ]'
ip $W/p1
check "... then PHONES again: both sets of lines back, saved copy = the fresh WCPFULL launch.sh" '[ "$(grep -c /opt/wcpui/ $W/p1/opt/launch.sh)" = 2 ] && [ "$(grep -c /opt/wcp/ $W/p1/opt/launch.sh)" = 2 ] && [ "$(grep -v /opt/wcpui/ $W/p1/opt/launch.sh)" = "$(grep -v "^./pwr_agent -o -v &$" $W/launch.8)" ] && cmp -s $W/p1/opt/wcpui/launch.sh.before $W/launch.8 && [ -f $W/p1/pss2/wcpui/enabled ]'

newroot $W/p7 $PS; run $W/p7 $W/installF.sh; ip $W/p7; i8 $W/p7; rp $W/p7
check "FULL, PHONES, FULL again, then WCPPHONESREMOVE: launch.sh and stdplus.ini = a fresh WCPFULL install, Phones folders gone" 'cmp -s $W/p7/opt/launch.sh $W/launch.8 && cmp -s $W/p7/pss1/stdplus.ini $W/ini.8 && [ ! -e $W/p7/opt/wcpui ] && [ ! -e $W/p7/pss2/wcpui ] && [ -f $W/p7/opt/wcp/run.sh ]'
newroot $W/p9 $PS; run $W/p9 $W/installF.sh; ip $W/p9; i8 $W/p9; ip $W/p9; rp $W/p9
check "FULL, PHONES, FULL again, PHONES again, then WCPPHONESREMOVE: = a fresh WCPFULL install" 'cmp -s $W/p9/opt/launch.sh $W/launch.8 && cmp -s $W/p9/pss1/stdplus.ini $W/ini.8 && [ ! -e $W/p9/opt/wcpui ]'

newroot $W/p3 ""; ip $W/p3; cp $W/p3/opt/launch.sh $W/p3i
check "PHONES without FULL: two lines of ours, stdplus.ini untouched" '[ "$(grep -c /opt/wcpui/ $W/p3/opt/launch.sh)" = 2 ] && cmp -s $W/p3/pss1/stdplus.ini $W/ini.orig'
check "PHONES without FULL: saved copy = the radio's launch.sh" 'cmp -s $W/p3/opt/wcpui/launch.sh.before $W/launch.orig'
rp $W/p3
check "PHONES without FULL, then WCPPHONESREMOVE: byte-identical, folders gone" 'stock $W/p3 && gone $W/p3'

newroot $W/p4 ""; ip $W/p4; i8 $W/p4
check "PHONES then FULL: the Phones lines are gone (button off), launch.sh = a fresh WCPFULL install" 'cmp -s $W/p4/opt/launch.sh $W/launch.8 && [ "$(grep -c /opt/wcpui/ $W/p4/opt/launch.sh)" = 0 ]'
rp $W/p4
check "PHONES then FULL, then WCPPHONESREMOVE: launch.sh = a fresh WCPFULL install, stdplus.ini too" 'cmp -s $W/p4/opt/launch.sh $W/launch.8 && cmp -s $W/p4/pss1/stdplus.ini $W/ini.8'
check "... the wireless package's saved copy is the radio's launch.sh again; /opt/wcp kept" 'cmp -s $W/p4/opt/wcp/launch.sh.orig $W/launch.orig && [ -f $W/p4/opt/wcp/run.sh ] && [ ! -e $W/p4/opt/wcpui ] && [ ! -e $W/p4/pss2/wcpui ]'

newroot $W/p8 ""; rp $W/p8
check "WCPPHONESREMOVE on a stock radio: nothing changes" 'stock $W/p8'

echo "== WCPPHONES: failures leave launch.sh untouched and the add-on off"
newroot $W/q1 ""; ui $W/q1
printf '#!/bin/sh\nexit 1\n' > $W/stubs/mv; chmod +x $W/stubs/mv
env -i PATH=$W/stubs:$BBPATH R=$W/q1 "WCPUI_SH=$SH" $SH $W/pinstall.sh
rm -f $W/stubs/mv
check "mv fails: launch.sh byte-identical, not switched on, no temporary files" 'cmp -s $W/q1/opt/launch.sh $W/launch.orig && [ ! -e $W/q1/pss2/wcpui/enabled ] && [ -z "$(ls $W/q1/opt/ | grep wcpui-)" ]'
untouched() { # $1 = name, launch.sh already changed in $W/q2
    cp $W/q2/opt/launch.sh $W/launch.odd; ui $W/q2; run $W/q2 $W/pinstall.sh "WCPUI_SH=$SH"
    check "$1: left alone, not switched on" 'cmp -s $W/q2/opt/launch.sh $W/launch.odd && [ ! -e $W/q2/pss2/wcpui/enabled ]'
}
newroot $W/q2 ""; sed -i 1d $W/q2/opt/launch.sh; untouched "launch.sh without #!/bin/sh"
newroot $W/q2 ""; echo './pwr_agent -o -v &' >> $W/q2/opt/launch.sh; untouched "two pwr_agent lines"
newroot $W/q2 ""; sed -i 's#^./pwr_agent -o -v &$#./pwr_agent -o -v -x \&#' $W/q2/opt/launch.sh; untouched "pwr_agent line not the known one"
newroot $W/q2 ""; printf '# no line end' >> $W/q2/opt/launch.sh; untouched "launch.sh without a final line end"
newroot $W/q2 ""; ui $W/q2; rm $W/q2/opt/wcpui/libwcpui-hmi.so; cp $W/q2/opt/launch.sh $W/launch.odd; run $W/q2 $W/pinstall.sh "WCPUI_SH=$SH"
check "a file of ours missing: left alone, not switched on" 'cmp -s $W/q2/opt/launch.sh $W/launch.odd && [ ! -e $W/q2/pss2/wcpui/enabled ]'
newroot $W/q2 ""; rm $W/q2/opt/launch.sh; ui $W/q2; run $W/q2 $W/pinstall.sh
check "no launch.sh: none created, not switched on" '[ ! -e $W/q2/opt/launch.sh ] && [ ! -e $W/q2/pss2/wcpui/enabled ]'
newroot $W/q2 ""; ui $W/q2; cp $W/q2/opt/launch.sh $W/launch.odd; run $W/q2 $W/pinstall.sh "WCPUI_SH=$W/bb/false"
check "the shell does not accept the new launch.sh (sh -n fails): left alone, not switched on" 'cmp -s $W/q2/opt/launch.sh $W/launch.odd && [ ! -e $W/q2/pss2/wcpui/enabled ] && [ -z "$(ls $W/q2/opt/ | grep wcpui-)" ]'
newroot $W/q2 ""; ui $W/q2; run $W/q2 $W/pinstall.sh
check "with the build machine's own /bin/sh as the checking shell: installs the same" '[ "$(sum $W/q2/opt/launch.sh)" = "$(sum $W/p3i)" ]'
newroot $W/q2 ""; echo 'if true; then' >> $W/q2/opt/launch.sh; untouched "launch.sh the shell itself refuses (an if without fi; real sh -n)"
newroot $W/q3 ""; ip $W/q3; cp $W/q3/opt/launch.sh $W/launch.p
printf '#!/bin/sh\nexit 1\n' > $W/stubs/mv; chmod +x $W/stubs/mv
tar -xf $PPR -C $W/q3 opt/wcpui; env -i PATH=$W/stubs:$BBPATH R=$W/q3 $SH $W/premove.sh
rm -f $W/stubs/mv
check "remove, mv fails: launch.sh unchanged, our files kept (the line still finds them), switched off" 'cmp -s $W/q3/opt/launch.sh $W/launch.p && [ -f $W/q3/opt/wcpui/libwcpui.so ] && [ ! -e $W/q3/pss2/wcpui/enabled ]'

echo "== WCPPHONES: the pwr_agent line itself (paths moved into the test root; pwr_agent is a stand-in)"
newroot $W/g ""; ip $W/g; mkdir -p $W/g/run
printf '#!%s sh\necho "args=$* preload=$LD_PRELOAD" >> %s/pwr-calls\nsleep 3\n' "$PWD/$OBBX" "$W" > $W/g/run/pwr_agent; chmod +x $W/g/run/pwr_agent
grep '/opt/wcpui/.*pwr_agent' $W/g/opt/launch.sh | sed "s#/pss2/#$W/g/pss2/#g; s#/opt/wcpui/#$W/g/opt/wcpui/#g; s#/proc/#$W/g/proc/#g" > $W/gate.sh
check "the line is one line" '[ "$(grep -c "" $W/gate.sh)" = 1 ]'
gate() { rm -f $W/pwr-calls; t0=$(date +%s); (cd $W/g/run && env -i PATH=$BBPATH "$@" $SH $W/gate.sh); t1=$(date +%s); sleep 1; }
echo "20.00 1.00" > $W/g/proc/uptime
gate
check "all checks hold: pwr_agent started with our library in front, same arguments, in the background" '[ "$(cat $W/pwr-calls)" = "args=-o -v preload=$W/g/opt/wcpui/libwcpui.so " ] && [ $((t1-t0)) -le 1 ]'
check "... and the start marker holds this boot" '[ "$(cat $W/g/pss2/wcpui/attempt)" = "start boot-1" ]'
gate
check "marker left from before: pwr_agent started as stock" '[ "$(cat $W/pwr-calls)" = "args=-o -v preload=" ] && [ $((t1-t0)) -le 1 ]'
rm $W/g/pss2/wcpui/attempt; gate LD_PRELOAD=/lib/other.so
check "a preload already set is kept behind ours" '[ "$(cat $W/pwr-calls)" = "args=-o -v preload=$W/g/opt/wcpui/libwcpui.so /lib/other.so" ]'
stockstart() { check "$1: pwr_agent started as stock, no marker written" '[ "$(cat $W/pwr-calls)" = "args=-o -v preload=" ] && [ ! -e $W/g/pss2/wcpui/attempt ] && [ $((t1-t0)) -le 1 ]'; }
rm $W/g/pss2/wcpui/attempt; echo x > $W/g/pss2/wcpui/disabled; gate; stockstart "disabled"; rm $W/g/pss2/wcpui/disabled
rm $W/g/pss2/wcpui/enabled; gate; stockstart "not switched on"; : > $W/g/pss2/wcpui/enabled
echo "300.00 1.00" > $W/g/proc/uptime; gate; stockstart "300 s after power-on (launch.sh run at shutdown)"
echo "30.00 1.00" > $W/g/proc/uptime; gate; stockstart "30 s after power-on"; echo "20.00 1.00" > $W/g/proc/uptime
mv $W/g/opt/wcpui/libwcpui-hmi.so $W/g/x; gate; stockstart "a library file missing"; mv $W/g/x $W/g/opt/wcpui/libwcpui-hmi.so
rm $W/g/proc/uptime; gate; stockstart "no /proc/uptime"; echo "20.00 1.00" > $W/g/proc/uptime
rm $W/g/proc/sys/kernel/random/boot_id; gate; stockstart "no boot id"; echo boot-1 > $W/g/proc/sys/kernel/random/boot_id
ln -s $W/g/nowhere/x $W/g/pss2/wcpui/attempt; gate
check "marker cannot be written: pwr_agent started as stock" '[ "$(cat $W/pwr-calls)" = "args=-o -v preload=" ] && [ $((t1-t0)) -le 1 ]'
rm -f $W/g/pss2/wcpui/attempt
mv $W/g/pss2/wcpui $W/g/pss2/x; gate; check "no /pss2/wcpui at all: pwr_agent started as stock" '[ "$(cat $W/pwr-calls)" = "args=-o -v preload=" ]'; mv $W/g/pss2/x $W/g/pss2/wcpui
# the wireless package's one-boot marker (written just before its planned restart)
GK=$W/g/pss2/wcp/bind-next-boot; mkdir -p $W/g/pss2/wcp
loads() { check "$1: add-on loaded, pwr_agent started once, marker written" '[ "$(cat $W/pwr-calls)" = "args=-o -v preload=$W/g/opt/wcpui/libwcpui.so " ] && [ "$(cat $W/g/pss2/wcpui/attempt)" = "start boot-1" ] && [ $((t1-t0)) -le 1 ]'; rm -f $W/g/pss2/wcpui/attempt; }
echo boot-1 > $GK; gate; stockstart "wireless marker holds this boot's id (its restart is under way)"
check "... pwr_agent started exactly once" '[ "$(grep -c "" $W/pwr-calls)" = 1 ]'
echo boot-0 > $GK; gate; loads "wireless marker holds another boot's id (the test boot)"
: > $GK; gate; loads "wireless marker empty"
printf 'boot-1' > $GK; gate; stockstart "wireless marker with this boot's id but no line end"
rm -f $GK; mkdir $GK; gate; loads "wireless marker is a folder (not readable as a file)"
rmdir $GK; ln -s $W/g/nowhere/x $GK; gate; loads "wireless marker is a dangling link"
rm -f $GK; gate; loads "no wireless marker"
echo boot-1 > $GK; rm $W/g/proc/sys/kernel/random/boot_id; gate; stockstart "wireless marker there, boot id unreadable"
: > $W/g/proc/sys/kernel/random/boot_id; : > $GK; gate; stockstart "boot id empty and wireless marker empty"
echo boot-1 > $W/g/proc/sys/kernel/random/boot_id; rm -f $GK
env -i PATH=$BBPATH $SH -n $W/g/opt/launch.sh; check "launch.sh with our lines: the shell accepts it" '[ $? = 0 ]'
if command -v bash >/dev/null; then bash -n $W/g/opt/launch.sh; check "... bash too" '[ $? = 0 ]'; fi

echo "== WCPPHONES: check.sh (paths moved into the test root; sleep is a stand-in that returns at once)"
newroot $W/c ""; ip $W/c
# (this busybox sh has sleep built in, so the stand-in is named by its path)
sed "s#/pss2/#$W/c/pss2/#g; s#/proc/#$W/c/proc/#g; s#sleep \\([0-9]\\)#$W/stubs/sleep \\1#" $W/c/opt/wcpui/check.sh > $W/chk.sh
check "check.sh for the test: both sleep lines found" '[ "$(grep -c "stubs/sleep " $W/chk.sh)" = 2 ]'
CD=$W/c/pss2/wcpui; CK=$W/c/pss2/wcp/bind-next-boot
creset() { # $1 = attempt text or "", $2 = bind-next-boot text or "", $3 = hmi|nohmi
    rm -rf $CD/attempt $CD/disabled $CD/start-fails $CD/draw-fails $W/c/pss2/wcp $W/c/proc/[0-9]* $W/sleeps
    mkdir -p $W/c/pss2/wcp $W/c/proc/1 $W/c/proc/642; echo init > $W/c/proc/1/comm; echo pwr_agent > $W/c/proc/642/comm
    [ -z "$1" ] || echo "$1" > $CD/attempt
    [ -z "$2" ] || echo "$2" > $CK
    [ "$3" != hmi ] || { mkdir -p $W/c/proc/728; echo hmi > $W/c/proc/728/comm; }
    echo "20.00 1.00" > $W/c/proc/uptime
}
chk() { env -i PATH=$W/stubs:$BBPATH "$@" $SH $W/chk.sh; }
none() { [ ! -e $CD/start-fails ] && [ ! -e $CD/draw-fails ] && [ ! -e $CD/disabled ]; }
creset "start boot-1" boot-1 hmi; chk
check "planned restart (wireless marker holds this boot, hmi running): start marker removed, nothing counted" '[ ! -e $CD/attempt ] && none'
creset "start boot-1" "" hmi
printf '#!/bin/sh\necho x >> %s/sleeps\n[ "$(grep -c "" %s/sleeps)" = 3 ] && echo boot-1 > %s\nexit 0\n' "$W" "$W" "$CK" > $W/stubs/sleep; chk
printf '#!/bin/sh\nexit 0\n' > $W/stubs/sleep
check "... also when the wireless marker appears a few seconds in (removed after the 3rd wait, then no more waits)" '[ ! -e $CD/attempt ] && none && [ "$(grep -c "" $W/sleeps)" = 3 ]'
creset "start boot-1" boot-1 nohmi; chk
check "wireless marker but hmi not running (crashed): marker kept" '[ "$(cat $CD/attempt)" = "start boot-1" ] && none'
creset "start boot-1" boot-1 hmi; echo x > $CD/disabled; chk
check "wireless marker but the add-on is disabled: marker kept" '[ "$(cat $CD/attempt)" = "start boot-1" ]'
creset "start boot-1" boot-0 hmi; chk
check "wireless marker from another boot: marker kept" '[ "$(cat $CD/attempt)" = "start boot-1" ] && none'
creset "start boot-1" "" hmi; chk
check "no wireless marker: marker kept (the add-on removes it itself), nothing counted" '[ "$(cat $CD/attempt)" = "start boot-1" ] && none'
creset "draw boot-1" boot-1 hmi; chk
check "wireless marker during the first drawing: draw marker kept" '[ "$(cat $CD/attempt)" = "draw boot-1" ] && none'
creset "start boot-0" "" hmi; chk
check "start marker left by an earlier boot (hmi hung, power cycled): counted once, marker removed" '[ ! -e $CD/attempt ] && [ "$(cat $CD/start-fails)" = 1 ] && [ ! -e $CD/disabled ]'
echo "start boot-0" > $CD/attempt; echo boot-1 > $CK; chk
check "... again, with a wireless marker of this boot there: still counted" '[ ! -e $CD/attempt ] && [ "$(cat $CD/start-fails)" = 2 ] && [ ! -e $CD/disabled ]'
echo "start boot-0" > $CD/attempt; chk
check "... third time: disabled" '[ "$(cat $CD/start-fails)" = 3 ] && [ "$(cat $CD/disabled)" = "start failed 3 times" ]'
creset "draw boot-0" "" hmi; chk; echo "draw boot-0" > $CD/attempt; chk
check "draw marker left twice: disabled" '[ "$(cat $CD/draw-fails)" = 2 ] && [ "$(cat $CD/disabled)" = "draw failed 2 times" ]'
creset "start boot-0" "" hmi; echo "300.00 1.00" > $W/c/proc/uptime; chk
check "300 s after power-on (shutdown run): nothing touched" '[ "$(cat $CD/attempt)" = "start boot-0" ] && none'
creset "" boot-1 hmi; chk
check "no marker at all: nothing happens" '[ ! -e $CD/attempt ] && none'

# the planned restart end to end: the line in boot 1, check.sh, the shutdown run of launch.sh (the line again,
# then a second check.sh), then the line in the next boot
gatec() { rm -f $W/pwr-calls; (cd $W/g/run && env -i PATH=$BBPATH $SH $W/gate.sh); sleep 1; }
sed "s#/pss2/#$W/g/pss2/#g; s#/proc/#$W/g/proc/#g; s#sleep \\([0-9]\\)#$W/stubs/sleep \\1#" $W/g/opt/wcpui/check.sh > $W/chk2.sh
chk2() { env -i PATH=$W/stubs:$BBPATH $SH $W/chk2.sh; }
rm -rf $W/g/pss2/wcpui/attempt $W/g/pss2/wcpui/start-fails $W/g/pss2/wcp; mkdir -p $W/g/pss2/wcp $W/g/proc/728; echo hmi > $W/g/proc/728/comm
echo boot-1 > $W/g/proc/sys/kernel/random/boot_id; echo "5.00 1.00" > $W/g/proc/uptime; gatec
check "restart, boot 1: the line loads the add-on and writes the marker" '[ "$(cat $W/g/pss2/wcpui/attempt)" = "start boot-1" ] && grep -q "libwcpui.so" $W/pwr-calls'
echo "12.00 1.00" > $W/g/proc/uptime; echo boot-1 > $W/g/pss2/wcp/bind-next-boot; chk2
check "restart, boot 1: check.sh removes the marker when the wireless marker appears" '[ ! -e $W/g/pss2/wcpui/attempt ]'
echo "15.00 1.00" > $W/g/proc/uptime; gatec
check "restart, shutdown run of launch.sh: the line stands down (stock start, once, no marker)" '[ ! -e $W/g/pss2/wcpui/attempt ] && [ "$(cat $W/pwr-calls)" = "args=-o -v preload=" ]'
echo "start boot-1" > $W/g/pss2/wcpui/attempt     # second layer: a marker there all the same
: > $W/sleeps; printf '#!/bin/sh\necho x >> %s/sleeps\nexit 0\n' "$W" > $W/stubs/sleep; chk2; printf '#!/bin/sh\nexit 0\n' > $W/stubs/sleep
check "restart, shutdown run: its check.sh removes that one too, at once (no sleep first)" '[ ! -e $W/g/pss2/wcpui/attempt ] && [ ! -s $W/sleeps ] && [ ! -e $W/g/pss2/wcpui/start-fails ]'
echo boot-2 > $W/g/proc/sys/kernel/random/boot_id; echo "5.00 1.00" > $W/g/proc/uptime; gatec
check "restart, next boot (the test drive): the line loads the add-on, nothing counted" '[ "$(cat $W/g/pss2/wcpui/attempt)" = "start boot-2" ] && grep -q "libwcpui.so" $W/pwr-calls && [ ! -e $W/g/pss2/wcpui/start-fails ]'
chk2
check "... and the old wireless marker (boot 1's id) does not clear boot 2's marker" '[ "$(cat $W/g/pss2/wcpui/attempt)" = "start boot-2" ]'
fi

if sec package; then
echo "== WCPPHONES packages"
echo "WCPPHONES listing:"; tar -tvf $PP | awk '{print "  " $3, $6}'
for p in $PP $PPR; do
    check "$(basename $p | sed 's/.*ROW_//'): only config.txt, opt/stdplus.ini, script/, opt/wcpui/" '[ -z "$(tar -tf $p | grep -vE "^(config.txt|opt/stdplus.ini|script/(before|after)_app_update.sh|script/|opt/|opt/wcpui/.*)$")" ]'
    check "... config.txt: every flag 0 but middleware, only opt/wcpui" '[ "$(tar -xOf $p config.txt)" = "$(printf "kernel_update:0\nbootloader_update:0\nvip_update:0\nbt_update:0\nmiddleware_update:1\n[file]:[opt/wcpui]")" ]'
    check "... stdplus.ini = the update file's with only AP_VER changed (7.4.9.9); before-script does nothing" '[ "$(tar -xOf $p opt/stdplus.ini | diff - $W/ini.orig | grep -c "^[<>]")" = 2 ] && tar -xOf $p opt/stdplus.ini | grep -q "^AP_VER=7.4.9.9" && [ "$(tar -xOf $p script/before_app_update.sh)" = "$(printf "#!/bin/sh\necho before: nothing to do")" ]'
done
check "WCPPHONES holds exactly libwcpui.so, libwcpui-hmi.so, check.sh" '[ "$(tar -tf $PP | grep "^opt/wcpui/." | sort | tr "\n" " ")" = "opt/wcpui/check.sh opt/wcpui/libwcpui-hmi.so opt/wcpui/libwcpui.so " ]'
check "WCPFULL holds the manifest under wcp/ and no opt/wcp member; no placeholder left in its install script (nor the intermediate's)" 'tar -tf $PF | grep -qx wcp/MANIFEST.sha256 && ! tar -tf $PF | grep -q "^opt/wcp" && ! grep -q "@[A-Z0-9_]*@" $W/installF.sh && ! grep -q "@MANIFEST" $W/install8.sh'
fi
if anysel full space report; then
echo "== WCPFULL (the whole 5614 update plus the wireless files; the radio's own scripts unchanged)"
if [ ! -f $PF ]; then echo "  (no $PF: package/build_full.py; WCPFULL checks skipped)"; else
mkdir -p $W/f
tar -xOf "$FW" opt/stdplus.ini > $W/f/ini.stock; tar -xOf $PF opt/stdplus.ini > $W/f/ini.full
tar -xOf "$FW" script/after_app_update.sh > $W/f/after.stock; tar -xOf "$FW" script/before_app_update.sh > $W/f/before.stock
tar -xOf $PF script/after_app_update.sh > $W/f/after.sh
# a radio root as the updater leaves it before after_app_update.sh: the update file's /opt/launch.sh and
# /opt/stdplus.ini (the package's), the package on its stick (stand-in), no /pss1/stdplus.ini (deleted because "opt" is listed), the radio's
# other /pss1 and /pss2 files (stand-ins), and script/ with the wrapper next to a stand-in for the radio's script
fullroot() { # $1 = dir, $2 = stand-in's exit status
    rm -rf $1; mkdir -p $1/opt $1/pss1/config $1/pss2/app_data $1/pss2/wcp $1/script $1/tmp
    tar -xOf $PF opt/launch.sh > $1/opt/launch.sh; chmod 755 $1/opt/launch.sh
    cp $W/f/ini.full $1/opt/stdplus.ini
    stick $1 $PS
    echo coding > $1/pss1/DIAG_PSS_CODING.pss; echo conf > $1/pss1/config/conf; echo paired > $1/pss2/app_data/x; echo key > $1/pss2/wcp/keep
    cp $W/f/after.sh $1/script/after_app_update.sh
    printf '#!/bin/sh\necho ran > %s/stock-ran\ngrep -c /opt/wcp/ %s/opt/launch.sh > %s/stock-saw-lines\nexit %s\n' $1 $1 $1 $2 > $1/script/after_app_update.stock.sh
    (cd $1 && find pss1 pss2 -type f | sort | xargs md5sum) > $1.pss.md5
}
fullrun() { env -i PATH=$BBPATH R=$1 $SH $1/script/after_app_update.sh > $1.out 2>&1; echo $? > $1.rc; }
pssok() { [ "$( (cd $1 && find pss1 pss2 -type f | grep -v "^pss1/stdplus.ini$" | sort | xargs md5sum) )" = "$(cat $1.pss.md5)" ]; }
if sec full; then
python3 package/build_full.py --compare "$FW" $PF > $W/f/compare.txt 2>&1; cmprc=$?
check "member by member: every stock member, same order, end-of-archive the same" '[ $cmprc = 0 ] && grep -q "^stock members in the same order: yes; stock members missing: 0" $W/f/compare.txt'
check "... only opt/stdplus.ini (data) and script/after_app_update.sh (size, data) changed" '[ "$(grep "^changed" $W/f/compare.txt | awk "{print \$2}" | tr "\n" " ")" = "opt/stdplus.ini script/after_app_update.sh " ] && grep "^changed  opt/stdplus.ini" $W/f/compare.txt | grep -qv "header"'
check "... added: wcp/ (WCPTEST8's opt/wcp) and script/after_app_update.stock.sh, nothing else" '[ -z "$(grep "^added" $W/f/compare.txt | awk "{print \$2}" | grep -vE "^(wcp/.*|script/after_app_update.stock.sh)$")" ] && [ "$(grep -c "^added    wcp/" $W/f/compare.txt)" = "$(tar -tf $P8 | grep -c "^opt/wcp/")" ]'
check "... the wcp/ files are WCPTEST8s opt/wcp files, byte for byte" 'for n in $(tar -tf $P8 | grep "^opt/wcp/.*[^/]$"); do [ "$(tar -xOf $P8 $n | sha256sum)" = "$(tar -xOf $PF ${n#opt/} | sha256sum)" ] || exit 1; done'
check "the updater's own steps write nothing of ours: each [file] item (opt etc usr mirrorlink lib/firmware) and each file it takes into /sysupdate/system holds the same members as in the update file" '[ "$(tar -tf $PF | grep -E "^(opt|etc|usr|mirrorlink|lib/firmware|script|bt_ac_firm)(/|$)|^(config.txt|vipImage.bin|kernelImage|u-boot.bin|compatlist.ini)$" | grep -vx script/after_app_update.stock.sh)" = "$(tar -tf "$FW" | grep -E "^(opt|etc|usr|mirrorlink|lib/firmware|script|bt_ac_firm)(/|$)|^(config.txt|vipImage.bin|kernelImage|u-boot.bin|compatlist.ini)$")" ]'
check "config.txt, before_app_update.sh: the update file's, byte for byte (all five flags 1; opt etc usr mirrorlink lib/firmware)" '[ "$(tar -xOf $PF config.txt | sha256sum)" = "$(tar -xOf "$FW" config.txt | sha256sum)" ] && [ "$(tar -xOf $PF script/before_app_update.sh | sha256sum)" = "$(sha256sum < $W/f/before.stock)" ] && [ "$(tar -xOf $PF config.txt | grep -c "_update:1")" = 5 ]'
check "after_app_update.stock.sh = the update file's after_app_update.sh, byte for byte" '[ "$(tar -xOf $PF script/after_app_update.stock.sh | sha256sum)" = "$(sha256sum < $W/f/after.stock)" ]'
check "opt/stdplus.ini: only AP_VER 7.4.0.3 -> 7.4.0.4" '[ "$(diff $W/f/ini.stock $W/f/ini.full | grep -c "^[<>]")" = 2 ] && grep -q "^AP_VER=7.4.0.4.$" $W/f/ini.full && [ "$(wc -c < $W/f/ini.stock)" = "$(wc -c < $W/f/ini.full)" ]'
sed -n '/^F=${R}\/opt\/launch.sh$/,/^# Marks the radio/p' $W/install8.sh | sed '$d' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > $W/f/steps8
sed -n '/^F=${R}\/opt\/launch.sh$/,/^# --- end of the WCPTEST8 steps/p' $W/f/after.sh | sed '$d' > $W/f/stepsF
check "the wrapper: the radio's script first (own process, status checked), then the WCPTEST8 steps word for word" 'grep -q "^/bin/sh \"\$D/after_app_update.stock.sh\"$" $W/f/after.sh && grep -q "^ST=\$?$" $W/f/after.sh && [ "$(grep -n "after_app_update.stock.sh\"$" $W/f/after.sh | cut -d: -f1)" -lt "$(grep -n "^F=" $W/f/after.sh | cut -d: -f1)" ] && [ -s $W/f/steps8 ] && cmp -s $W/f/steps8 $W/f/stepsF'
fullroot $W/f1 0; fullrun $W/f1
check "full install: the radio's script ran first (before any line of ours), exit status 0" '[ -f $W/f1/stock-ran ] && [ "$(cat $W/f1/stock-saw-lines)" = 0 ] && [ "$(cat $W/f1.rc)" = 0 ]'
check "full install: launch.sh = the update file's + exactly the two lines; launch.sh.orig = the update file's" '[ "$(grep -c /opt/wcp/ $W/f1/opt/launch.sh)" = 2 ] && [ "$(grep -v /opt/wcp/ $W/f1/opt/launch.sh)" = "$(cat $W/launch.orig)" ] && cmp -s $W/f1/opt/wcp/launch.sh.orig $W/launch.orig'
check "full install: /opt/stdplus.ini CUSTM_PQ/MQB $MKF, AP_VER 7.4.0.5, CRLF line ends kept, nothing else" 'grep -q "^CUSTM_PQ=$MKF.$" $W/f1/opt/stdplus.ini && grep -q "^CUSTM_MQB=$MKF.$" $W/f1/opt/stdplus.ini && grep -q "^AP_VER=7.4.0.5.$" $W/f1/opt/stdplus.ini && grep -q "^VIPAP_VER=7.4.0.3.$" $W/f1/opt/stdplus.ini && [ "$(diff $W/f/ini.stock $W/f1/opt/stdplus.ini | grep -c "^[<>]")" = 6 ] && [ "$(grep -c "$(printf "\r")$" $W/f1/opt/stdplus.ini)" = "$(grep -c "" $W/f1/opt/stdplus.ini)" ]'
check "full install: /pss1 and /pss2 untouched (no /pss1/stdplus.ini made; /pss2/wcp kept)" '[ ! -e $W/f1/pss1/stdplus.ini ] && pssok $W/f1'
check "full install: run.sh's state folder there, empty; the build number in the log" '[ -d $W/f1/opt/wcp/state ] && [ -z "$(ls -A $W/f1/opt/wcp/state)" ] && grep -q "^WCPFULL: WCPFULL build W$BN (version mark $MKF when installed)$" $W/f1.out'
a=$(sum $W/f1/opt/launch.sh); b=$(sum $W/f1/opt/stdplus.ini)
# what the watcher left since: history, last-boot, a marker
printf 'b1 up=12.00 start: 5614-W003; watcher pid 1\nb1 up=600.00 armed: wcp-test -> wcp-test.armed on /card; marker written: restarting\n' > $W/f1/opt/wcp/state/history.txt; echo b1 > $W/f1/opt/wcp/state/last-boot; echo b1 > $W/f1/opt/wcp/state/bind-next-boot
fullrun $W/f1
check "reflash: wcp-install.txt shows run.sh's state (history, last-boot, marker) from before, then the old /opt/wcp and its state are gone" 'N1=$W/f1/sysupdate/mntPoint/wcp-install.txt; grep -q "^-- /opt/wcp/state (run.sh.s history since the last install" $N1 && grep -q "^b1 up=600.00 armed: wcp-test -> wcp-test.armed on /card; marker written: restarting$" $N1 && grep -q "^- last-boot:$" $N1 && grep -q "^- bind-next-boot:$" $N1 && [ -d $W/f1/opt/wcp/state ] && [ -z "$(ls -A $W/f1/opt/wcp/state)" ]'
check "back to stock and reflash both accepted afterwards: AP_VER on the radio (7.4.0.5) differs from the plain VW update's (7.4.0.3) and from WCPFULL's (7.4.0.4)" 'ap=$(sed -n "s/^AP_VER=\(.*\)$(printf "\r")$/\1/p" $W/f1/opt/stdplus.ini); [ "$ap" = 7.4.0.5 ] && [ "$ap" != "$(sed -n "s/^AP_VER=\(.*\)$(printf "\r")$/\1/p" $W/f/ini.stock)" ] && [ "$ap" != "$(sed -n "s/^AP_VER=\(.*\)$(printf "\r")$/\1/p" $W/f/ini.full)" ]'
check "full install twice: launch.sh and stdplus.ini unchanged" '[ "$(sum $W/f1/opt/launch.sh)" = "$a" ] && [ "$(sum $W/f1/opt/stdplus.ini)" = "$b" ]'
for om in 5614 5614-WCPT 5614-WCP8 5614-WCPF 5614-W003; do
    fullroot $W/fm 0; sed -i "s/^CUSTM_PQ=5614\r/CUSTM_PQ=$om\r/; s/^CUSTM_MQB=5614\r/CUSTM_MQB=$om\r/" $W/fm/opt/stdplus.ini; fullrun $W/fm
    check "install over the mark $om: both CUSTM lines -> $MKF, AP_VER 7.4.0.5, nothing else changed" 'grep -q "^CUSTM_PQ=$MKF.$" $W/fm/opt/stdplus.ini && grep -q "^CUSTM_MQB=$MKF.$" $W/fm/opt/stdplus.ini && grep -q "^AP_VER=7.4.0.5.$" $W/fm/opt/stdplus.ini && [ "$(diff $W/f/ini.stock $W/fm/opt/stdplus.ini | grep -c "^[<>]")" = 6 ]'
done
fullroot $W/fm 0; sed -i "s/^CUSTM_PQ=5614\r/CUSTM_PQ=5614-W003\r/; s/^CUSTM_MQB=5614\r/CUSTM_MQB=5614-W003\r/" $W/fm/opt/stdplus.ini; badstick 'rm boot.sh'; stick $W/fm $W/bad.tar; fullrun $W/fm
check "not installed over 5614-W003: plain 5614 (System information shows the install did not take)" 'grep -q "^CUSTM_PQ=5614.$" $W/fm/opt/stdplus.ini && grep -q "^CUSTM_MQB=5614.$" $W/fm/opt/stdplus.ini'
fullroot $W/f2 1; fullrun $W/f2
check "radio's script fails (status 1): our steps skipped, launch.sh as the update file has it, stdplus.ini too but AP_VER 7.4.0.5, status 1 passed on" '[ -f $W/f2/stock-ran ] && [ "$(cat $W/f2.rc)" = 1 ] && cmp -s $W/f2/opt/launch.sh $W/launch.orig && [ "$(diff $W/f/ini.full $W/f2/opt/stdplus.ini | grep -c "^[<>]")" = 2 ] && grep -q "^AP_VER=7.4.0.5.$" $W/f2/opt/stdplus.ini && [ ! -e $W/f2/opt/wcp/launch.sh.orig ] && pssok $W/f2'
badstick 'printf x >> programs.tar.xz'; fullroot $W/f3 0; stick $W/f3 $W/bad.tar; fullrun $W/f3
check "a damaged file of ours: nothing of ours in /opt, no line of ours, mark plain 5614 (AP_VER still 7.4.0.5)" '[ ! -e $W/f3/opt/wcp ] && [ "$(grep -c /opt/wcp/ $W/f3/opt/launch.sh)" = 0 ] && grep -q "^CUSTM_PQ=5614.$" $W/f3/opt/stdplus.ini && grep -q "^AP_VER=7.4.0.5.$" $W/f3/opt/stdplus.ini && pssok $W/f3'
fullroot $W/f4 0; cp $W/ini.orig $W/f4/pss1/stdplus.ini; (cd $W/f4 && find pss1 pss2 -type f | grep -v "^pss1/stdplus.ini$" | sort | xargs md5sum) > $W/f4.pss.md5; fullrun $W/f4
check "/pss1/stdplus.ini still there (the updater could not delete it): only its CUSTM lines and AP_VER (7.4.0.3 -> 7.4.0.5) change" '[ "$(diff $W/ini.orig $W/f4/pss1/stdplus.ini | grep -c "^[<>]")" = 6 ] && grep -q "^AP_VER=7.4.0.5.$" $W/f4/pss1/stdplus.ini && grep -q "^CUSTM_PQ=$MKF.$" $W/f4/pss1/stdplus.ini && pssok $W/f4'
fullroot $W/f5 0; tar -xOf "$FW" script/after_app_update.sh | sed "s#/pss2/#$W/f5/pss2/#g; s#/race/#$W/f5/race/#g" > $W/f5/script/after_app_update.stock.sh
mkdir -p $W/f5/race/database; tar -xOf "$FW" script/before_app_update.sh | sed "s#/opt/gresfiles/#$W/f5/opt/gresfiles/#; s#of=/dev/mtdblock5#of=$W/f5/logo#; s#/sysupdate/system/script/logo.bin#/dev/null#" > $W/f5/before.sh
mkdir -p $W/f5/opt/gresfiles; env -i PATH=$W/stubs:$BBPATH $SH $W/f5/before.sh > /dev/null 2>&1; fullrun $W/f5
check "the radio's own scripts (paths moved into the test root): /opt/gresfiles and /pss2/app_data emptied, /opt/wcp and /pss2/wcp kept, our steps after them" '[ ! -e $W/f5/opt/gresfiles ] && [ -z "$(ls $W/f5/pss2/app_data)" ] && [ -f $W/f5/pss2/wcp/keep ] && [ -f $W/f5/opt/wcp/programs.tar.xz ] && [ "$(grep -c /opt/wcp/ $W/f5/opt/launch.sh)" = 2 ] && grep -q "status 0" $W/f5.out'
fi

if sec space; then
echo "== WCPFULL: our files only after a space check (root file system), all or nothing"
fullroot $W/f6 0; stick $W/f6 $PF; fullrun $W/f6
check "the real WCPFULL on the stick: our files unpacked from it, all of them byte for byte, the two lines, mark $MKF" '[ "$(grep -c /opt/wcp/ $W/f6/opt/launch.sh)" = 2 ] && grep -q "^CUSTM_PQ=$MKF.$" $W/f6/opt/stdplus.ini && (cd $W/f6/opt/wcp && sha256sum -c --status MANIFEST.sha256) && [ "$(cd $W/f6/opt/wcp && find . -type f | grep -v "^./launch.sh.orig$" | sort)" = "$(tar -tf $PF | grep "^wcp/.*[^/]$" | sed "s#^wcp/#./#" | sort)" ]'
check "... busybox taken into /tmp and removed again; the free space and the decision logged; note on the stick" '[ ! -e $W/f6/tmp/wcp-install ] && grep -q "free on the root file system: [0-9]* KiB; needed" $W/f6.out && grep -q "installed: /opt/wcp" $W/f6.out && grep -q "^installed: /opt/wcp" $W/f6/sysupdate/mntPoint/wcp-install.txt'
fullroot $W/f7 0; mkdir -p $W/f7/sysupdate/mntPoint/sub; mv $W/f7/sysupdate/mntPoint/$NAME $W/f7/sysupdate/mntPoint/sub/; fullrun $W/f7
check "package in a folder of the stick (the updater looks two levels deep): found and installed" '[ "$(grep -c /opt/wcp/ $W/f7/opt/launch.sh)" = 2 ] && [ -f $W/f7/sysupdate/mntPoint/sub/wcp-install.txt ]'
fullroot $W/f8 0; rm -rf $W/f8/sysupdate; fullrun $W/f8
check "no stick at all: nothing of ours, launch.sh the update file's, mark 5614, AP_VER 7.4.0.5" '[ ! -e $W/f8/opt/wcp ] && cmp -s $W/f8/opt/launch.sh $W/launch.orig && grep -q "^CUSTM_PQ=5614.$" $W/f8/opt/stdplus.ini && grep -q "^AP_VER=7.4.0.5.$" $W/f8/opt/stdplus.ini && grep -q "NOT installed: no package" $W/f8.out'
fullroot $W/f9 0; tar -xf $PS -C $W/f9/opt wcp; printf x >> $W/f9/opt/wcp/programs.tar.xz; echo old > $W/f9/opt/wcp/old-file; badstick 'rm boot.sh'; stick $W/f9 $W/bad.tar; fullrun $W/f9
check "reflash over an earlier install whose new files are damaged: the old /opt/wcp goes too (no old file counts as ours)" '[ ! -e $W/f9/opt/wcp ] && cmp -s $W/f9/opt/launch.sh $W/launch.orig && grep -q "^CUSTM_PQ=5614.$" $W/f9/opt/stdplus.ini'
mkdir -p $W/tarfail; printf '#!/bin/sh\ncase " $* " in *" wcp -C "*) %s/bb/tar "$@"; exit 1 ;; esac\nexec %s/bb/tar "$@"\n' $W $W > $W/tarfail/tar; chmod +x $W/tarfail/tar
fullroot $W/fa 0; env -i PATH=$W/tarfail:$BBPATH R=$W/fa $SH $W/fa/script/after_app_update.sh > $W/fa.out 2>&1
check "unpacking our files fails half-way (tar status 1): /opt/wcp removed again, launch.sh the update file's, mark 5614" '[ ! -e $W/fa/opt/wcp ] && cmp -s $W/fa/opt/launch.sh $W/launch.orig && grep -q "^CUSTM_PQ=5614.$" $W/fa/opt/stdplus.ini && grep -q "NOT installed: unpacking" $W/fa.out'
# Too little room: a real small file system (docker run --tmpfs /small:size=80m,exec, see the top), filled so that the
# script measures just below or just above what it needs (our busybox also lands on it here, in <root>/tmp).
need=$(( $(sed -n 's/^PAYLOAD_KB=//p' $W/f/after.sh) + $(sed -n 's/^MARGIN_KB=//p' $W/f/after.sh) ))
pay=$(sed -n 's/^PAYLOAD_KB=//p' $W/f/after.sh)
check "space rule: needs our files (PAYLOAD_KB $pay, at least the files' real size) + MARGIN_KB 24576" '[ "$(sed -n "s/^MARGIN_KB=//p" $W/f/after.sh)" = 24576 ] && [ "$pay" -ge $(( $(tar -tvf $PF | grep " wcp/" | awk "{s+=\$3} END {print int(s/1024)}") )) ]'
if [ -d /small ] && [ "$(df -P -k /small | awk 'NR==2 {print $2}')" -ge $((need + 16384)) ]; then
    avail() { df -P -k /small | awk 'NR==2 {print $4}'; }
    lowroot() { # $1 = root on /small, $2 = KiB the script should find above (+) or below (-) what it needs
        rm -rf /small/*; fullroot $1 0
        dd if=/dev/zero of=/small/fill bs=1024 count=$(( $(avail) - need - $2 - 300 )) 2>/dev/null
        fullrun $1
    }
    lowroot /small/r -2048
    check "too little room (2 MiB short of files + margin, the files alone would fit): nothing of ours, launch.sh the update file's, mark 5614, AP_VER 7.4.0.5" '[ ! -e /small/r/opt/wcp ] && [ ! -e /small/r/tmp/wcp-install ] && cmp -s /small/r/opt/launch.sh $W/launch.orig && grep -q "^CUSTM_PQ=5614.$" /small/r/opt/stdplus.ini && grep -q "^CUSTM_MQB=5614.$" /small/r/opt/stdplus.ini && grep -q "^AP_VER=7.4.0.5.$" /small/r/opt/stdplus.ini && [ "$(cat /small/r.rc)" = 0 ]'
    check "... the reason and both numbers logged and on the stick" 'grep -q "free on the root file system: [0-9]* KiB; needed: $need KiB" /small/r.out && grep -q "NOT installed: too little room" /small/r.out && grep -q "NOT installed: too little room" /small/r/sysupdate/mntPoint/wcp-install.txt'
    lowroot /small/r 2048
    check "just enough room (2 MiB over): installed, the two lines, mark $MKF" '[ "$(grep -c /opt/wcp/ /small/r/opt/launch.sh)" = 2 ] && grep -q "^CUSTM_PQ=$MKF.$" /small/r/opt/stdplus.ini && (cd /small/r/opt/wcp && sha256sum -c --status MANIFEST.sha256)'
    # exactly what the owner's radio had free after a whole 5614 update (15 Dec 2026): 31452 KiB. This root's /tmp and
    # the script's output are kept off /small, and the stand-in's two note files are there before the filling, so
    # the number the script reads is exact.
    rm -rf /small/* $W/xtmp; fullroot /small/r 0; rm -rf /small/r/tmp; mkdir -p $W/xtmp; ln -s $W/xtmp /small/r/tmp
    echo ran > /small/r/stock-ran; echo 0 > /small/r/stock-saw-lines
    dd if=/dev/zero of=/small/fill bs=1024 count=$(( $(avail) - 31452 - 64 )) 2>/dev/null
    i=0; while [ "$(avail)" -gt 31452 ] && [ $i -lt 100 ]; do dd if=/dev/zero of=/small/pad$i bs=1024 count=4 2>/dev/null; i=$((i+1)); done
    env -i PATH=$BBPATH R=/small/r $SH /small/r/script/after_app_update.sh > $W/exact.out 2>&1
    check "exactly 31452 KiB free (the owner's radio after a whole 5614 update): installed, the two lines, mark $MKF, every file whole" 'grep -q "free on the root file system: 31452 KiB; needed: $need KiB" $W/exact.out && [ $need -le 31452 ] && [ "$(grep -c /opt/wcp/ /small/r/opt/launch.sh)" = 2 ] && grep -q "^CUSTM_PQ=$MKF.$" /small/r/opt/stdplus.ini && (cd /small/r/opt/wcp && sha256sum -c --status MANIFEST.sha256)'
    left=$(avail)
    check "... our files took $((31452 - left)) KiB there (at most PAYLOAD_KB $pay), $left KiB stay free: at least the 24 MiB kept for the updater" '[ $((31452 - left)) -le $pay ] && [ $left -ge 24576 ]'
    check "flash budget: our files at most 6 MiB (PAYLOAD_KB $pay)" '[ $pay -le 6144 ]'
    rm -rf /small/*
else
    bad "too-little-room checks: no /small of at least $((need + 16384)) KiB (docker run --tmpfs /small:size=80m,exec, see the top)"
fi
fi
if sec report; then
echo "== WCPFULL: the read-only system report in wcp-install.txt (every path; never changes the outcome)"
sysroot() { # $1 = dir, $2 = the radio's script's status: a radio root with the files the report looks at
    fullroot $1 $2
    mkdir -p $1/proc $1/bin $1/dev/pts $1/sys/class/ubi/ubi0 $1/sys/class/ubi/ubi0_0 $1/sys/bus/usb/devices/1-1 $1/sysupdate/system
    echo "Linux version 3.0.35-rehearsal" > $1/proc/version; echo "console=ttymxc0 root=ubi0:rootfs" > $1/proc/cmdline
    printf 'MemTotal:  1000000 kB\nMemFree:  650000 kB\n' > $1/proc/meminfo; echo "Processor : ARMv7 rehearsal" > $1/proc/cpuinfo
    echo 'mtd2: 0d000000 00020000 "rootfs"' > $1/proc/mtd; echo "ubi0:rootfs / ubifs rw 0 0" > $1/proc/mounts
    echo "ubifs 200000 2 - Live 0x7f000000" > $1/proc/modules; echo "33.50 1.00" > $1/proc/uptime
    echo 1651 > $1/sys/class/ubi/ubi0/total_eraseblocks; echo 12 > $1/sys/class/ubi/ubi0/avail_eraseblocks; echo rootfs > $1/sys/class/ubi/ubi0_0/name
    echo 1005 > $1/sys/bus/usb/devices/1-1/idVendor; echo b113 > $1/sys/bus/usb/devices/1-1/idProduct; echo 480 > $1/sys/bus/usb/devices/1-1/speed
    cp $W/ini.orig $1/pss1/stdplus.ini; printf 'BT_VER = TESTSPACED\r\nSECRETKEY = x\r\n' >> $1/pss1/stdplus.ini; printf 'FLAG_UPDATE_HOST' > $1/sysupdate/flag.ini; echo x > $1/sysupdate/system/f
    : > $1/dev/i2c-2; : > $1/dev/ttyp0; ln -s busybox $1/bin/tar; printf '#!/bin/sh\nprintf "[\\ntar\\nsh\\n"\n' > $1/bin/busybox; chmod +x $1/bin/busybox
}
mkdir -p $W/sstub $W/hstub
printf '#!/bin/sh\ni=0; while [ $i -lt 100 ]; do echo "kernel line $i"; i=$((i+1)); done\n' > $W/sstub/dmesg
printf '#!/bin/sh\nexec sleep 100\n' > $W/hstub/dmesg; cp $W/hstub/dmesg $W/hstub/date; chmod +x $W/sstub/* $W/hstub/*
sysrun() { _r=$1; _p=$2; t0=$(date +%s); env -i PATH=$_p:$BBPATH R=$_r $SH $_r/script/after_app_update.sh > $_r.out 2>&1; echo $? > $_r.rc; t1=$(date +%s); N=$_r/sysupdate/mntPoint/wcp-install.txt; }
isin() { [ "$(grep -c /opt/wcp/ $1/opt/launch.sh)" = 2 ] && grep -q "^CUSTM_PQ=$MKF.$" $1/opt/stdplus.ini && grep -q "^installed: /opt/wcp" $1/sysupdate/mntPoint/wcp-install.txt; }
sysroot $W/s1 0; sysrun $W/s1 $W/sstub
check "installed, and the note has the system part after the install lines: times, kernel, memory, CPU, flash layout, mounts, modules" 'isin $W/s1 && [ "$(grep -n "^installed: /opt/wcp" $N | cut -d: -f1)" -lt "$(grep -n "^== system" $N | cut -d: -f1)" ] && grep -q "^uptime: script start 33.50 s, after the radio.s own script (status 0) 33.50 s" $N && grep -q "^uptime at the end: 33.50 s" $N && grep -q "3.0.35-rehearsal" $N && grep -q "root=ubi0:rootfs" $N && grep -q "^MemTotal:  1000000 kB" $N && grep -q "ARMv7 rehearsal" $N && grep -q "^mtd2: 0d000000" $N && grep -q "^ubi0:rootfs / ubifs" $N && grep -q "^ubifs 200000" $N'
check "... free space of the six folders, UBI numbers, du of /sysupdate/system (backup: not there)" '[ "$(sed -n "/^-- df -k/,/^-- ubi/p" $N | grep -cE "^/(opt|pss1|pss2|tmp|sysupdate)?: ")" = 6 ] && grep -qE "^/opt: .* [0-9]+ +[0-9]+ +[0-9]+ +[0-9]+%" $N && grep -q "^ubi0: total_eraseblocks=1651 avail_eraseblocks=12" $N && grep -q "^ubi0_0: name=rootfs" $N && grep -qE "^[0-9]+[[:space:]]+$W/s1/sysupdate/system$" $N && grep -q "^/sysupdate/backup: not there" $N'
check "... versions: only the listed stdplus.ini keys (both files), flag.ini and update_info.ini" 'grep -q "^AP_VER=7.4.0.4$" $N && grep -q "^CUSTM_PQ=5614$" $N && grep -q "^VIPAP_VER=" $N && grep -q "^UIMAGE_VER=" $N && ! grep -q "^PACK_TYPE=" $N && [ -z "$(sed -n "/stdplus.ini (listed keys only)/,/flag.ini/p" $N | grep "=" | grep -vE "^(AP_VER|CUSTM_PQ|CUSTM_MQB|UIMAGE_VER|UBOOT_VER|BT_VER|VIPBL_VER|VIPAP_VER|PLAT|BRAND|CANSPEED|PARTSTR|BT|CODINGS|RVC) ?=")" ] && grep -q "^BT_VER = TESTSPACED$" $N && grep -q "^FLAG_UPDATE_HOST$" $N && grep -q "^PACK_NAME=$NAME$" $N'
check "... tools (path, busybox link, the radio busybox's own list on one line), device nodes (not opened), USB speed, the last 60 kernel lines" 'grep -q "^tar: /bin/tar -> busybox$" $N && grep -q "^xz:$" $N && grep -q "^/bin/busybox --list: \[ tar sh" $N && grep -q "i2c-2$" $N && grep -q "ttyp0$" $N && grep -q "/dev/pts$" $N && grep -q "^1-1: 1005:b113 speed 480" $N && [ "$(grep -c "^kernel line " $N)" = 60 ] && grep -q "^kernel line 99$" $N && grep -q "^-- report done at" $N'
check "... /pss2 part (the marker's old place): listing and the old marker (none here); run.sh's state (none on a fresh radio), read only" 'grep -q "^-- /pss2 (the one-boot marker.s place until the watch build)$" $N && grep -q "^marker: none$" $N && grep -q "^-- /opt/wcp/state" $N'
check "... at most 64 KiB + the install lines; nothing left in /tmp; said to be the owner's file" '[ "$(wc -c < $N)" -le 67000 ] && [ ! -e $W/s1/tmp/wcp-install ] && grep -q "this file is yours" $N'
cp $W/s1/opt/launch.sh $W/s.launch; cp $W/s1/opt/stdplus.ini $W/s.ini
sysroot $W/s2 0; sysrun $W/s2 $W/hstub
check "two commands hang (date, dmesg): each killed after 3 s ($((t1-t0)) s in all), the rest of the report is there, the install is the same" '[ $((t1-t0)) -ge 5 ] && [ $((t1-t0)) -le 12 ] && grep -q "^-- report done at" $N && grep -q "^-- usb" $N && isin $W/s2 && cmp -s $W/s2/opt/launch.sh $W/s.launch && cmp -s $W/s2/opt/stdplus.ini $W/s.ini && ! pgrep -f "sleep 100" > /dev/null'
sysroot $W/s3 0; rm $W/s3/proc/version; mkfifo $W/s3/proc/version; sysrun $W/s3 $W/sstub
check "a read that never returns (a pipe in place of /proc/version): the whole report is killed after 10 s ($((t1-t0)) s in all), the install is the same, the note says what it has" '[ $((t1-t0)) -ge 9 ] && [ $((t1-t0)) -le 16 ] && isin $W/s3 && cmp -s $W/s3/opt/launch.sh $W/s.launch && cmp -s $W/s3/opt/stdplus.ini $W/s.ini && grep -q "^uptime: script start" $N && ! grep -q "report done" $N && [ ! -e $W/s3/tmp/wcp-install ]'
sysroot $W/s4 1; sysrun $W/s4 $W/sstub
check "the radio's own script fails (status 1): the report is still written, nothing of ours installed, AP_VER 7.4.0.5, status 1 passed on" '[ "$(cat $W/s4.rc)" = 1 ] && grep -q "ended with status 1: wireless steps skipped" $N && grep -q "^== system" $N && grep -q "(status 1)" $N && grep -q "^-- report done" $N && cmp -s $W/s4/opt/launch.sh $W/launch.orig && [ "$(diff $W/f/ini.full $W/s4/opt/stdplus.ini | grep -c "^[<>]")" = 2 ] && grep -q "^AP_VER=7.4.0.5.$" $W/s4/opt/stdplus.ini && [ ! -e $W/s4/opt/wcp ] && [ ! -e $W/s4/tmp/wcp-install ]'
sysroot $W/s5 0; badstick 'rm boot.sh'; stick $W/s5 $W/bad.tar; printf 'FLAG_UPDATE_HOST' > $W/s5/sysupdate/flag.ini; sysrun $W/s5 $W/sstub
check "a damaged package: not installed, and the report is in the note all the same" 'grep -q "^NOT installed" $N && grep -q "^== system" $N && grep -q "^-- report done" $N && [ ! -e $W/s5/opt/wcp ]'
sysroot $W/s6 0; rm -rf $W/s6/sysupdate/mntPoint/*; sysrun $W/s6 $W/sstub
check "no package on the stick (so no busybox of ours, no note): the short report runs no command, nothing installed, ends at once" '[ $((t1-t0)) -le 3 ] && grep -q "NOT installed: no package" $W/s6.out && [ ! -e $W/s6/opt/wcp ] && cmp -s $W/s6/opt/launch.sh $W/launch.orig'
grep -n "sysreport\|lim \|show \|one " $W/f/after.sh | grep -v "^[0-9]*:#" > $W/f/report-lines
check "the report part writes nothing but its own two files in /tmp/wcp-install (no rm, mv, cp, dd, mount, redirect elsewhere)" '! sed -n "/^sysreport() {/,/^}/p" $W/f/after.sh | grep -qE "(^|[ ;(])(rm|mv|cp|dd|mount|umount|chmod|mkdir|sync|insmod|reboot) " | grep -v "rm -f \"\$T/dm.txt\"" && [ "$(sed -n "/^sysreport() {/,/^}/p" $W/f/after.sh | grep -c ">")" = "$(sed -n "/^sysreport() {/,/^}/p" $W/f/after.sh | grep -c "> \"\$T/dm.txt\"\|->\|2>/dev/null")" ]'
# The shipped script reads no setting from outside but R (the test root): every other name it uses is set in it.
grep -v '^ *#' $W/f/after.sh | grep -o '\$[{]*[A-Za-z_][A-Za-z_0-9]*' | sed 's/^\$[{]*//' | sort -u > $W/f/used
{ grep -v '^ *#' $W/f/after.sh | grep -oE '(^|[^A-Za-z_0-9$])[A-Za-z_][A-Za-z_0-9]*=' | sed -E 's/^[^A-Za-z_]//; s/=$//'
  grep -v '^ *#' $W/f/after.sh | grep -oE '(for|read( -r)?) [A-Za-z_][A-Za-z_0-9 ]*' | sed -E 's/^(for|read( -r)?) //' | tr ' ' '\n'; } | sort -u > $W/f/set
check "the shipped after-script takes no setting from outside but R (no test switch in it)" '[ "$(comm -23 $W/f/used $W/f/set | tr "\n" " ")" = "R " ]'
fi
fi
fi

secend
if [ -n "$RSEL" ]; then
    echo "section times:$STIMES"
    echo "PARTIAL REHEARSAL (RONLY=$RONLY: sections$RSEL): $passes passed, $fails failed (not the full rehearsal)"
    [ "$fails" = 0 ] && exit 0 || exit 1
fi
echo "section times:$STIMES"
sha256sum $PKG/*.tar
[ "$fails" = 0 ] && echo "ALL REHEARSAL CHECKS PASSED" || echo "$fails CHECK(S) FAILED"
