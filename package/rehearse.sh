#!/bin/sh
# Build-machine rehearsal of WCPFULL (the only install package), WCPREMOVE, WCPPHONES and WCPPHONESREMOVE (no radio,
# no emulator). The wireless install steps are run as WCPFULL's own after_app_update.sh, with a stand-in for the radio's
# after-script that ends with status 0 (the WCPFULL section below also runs the real one). WCPTEST8 is only the build
# intermediate WCPFULL takes opt/wcp and the steps from; it is checked only as that. Run inside the rcd330-build
# container; the scripts run under the package-era busybox sh (ARM, via the container's ARM user-mode emulation):
#
#   docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro -w /work rcd330-build \
#       sh package/rehearse.sh
#
# Uses the launch.sh and stdplus.ini from your update file as the radio's files (never written to the repo).
# Prints PASS/FAIL lines and the package listing and checksums.
set -u
FW=${FW:-$(ls /fw/*5614*.tar | head -n1)}
P8=build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar      # build intermediate only
PF=build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
[ -f $PF ] || { echo "FAIL no $PF (scripts/build-all.sh package)"; exit 1; }
PR=build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPREMOVE.tar
BBX=build/busybox-full-emulator/busybox
W=$(mktemp -d /tmp/rehearse8.XXXXXX)
trap 'rm -rf "$W"' EXIT
# the busybox applets as commands; stubs (no-op sleep, insmod, reboot ...) come first where a test asks
mkdir -p $W/bb $W/stubs
for a in $($BBX --list); do ln -s "$PWD/$BBX" $W/bb/$a; done
for c in insmod dmesg mount reboot; do printf '#!/bin/sh\necho "$0 $*" >> %s/stub-calls\nexit 0\n' "$W" > $W/stubs/$c; done
printf '#!/bin/sh\nexit 0\n' > $W/stubs/sleep
chmod +x $W/stubs/*
SH="$PWD/$BBX sh"
BBPATH=$W/bb
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fails=$((fails+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
sum() { sha256sum "$1" | cut -c1-16; }

# a radio root with the radio's own files and the package's opt/wcp, as the updater leaves it before
# after_app_update.sh runs (tar -xvf <pkg> opt/wcp -C /)
newroot() { # $1 = dir, $2 = package
    rm -rf $1; mkdir -p $1/opt $1/pss1 $1/pss2 $1/tmp $1/proc/sys/kernel/random
    echo boot-1 > $1/proc/sys/kernel/random/boot_id
    tar -xOf "$FW" opt/launch.sh > $1/opt/launch.sh; chmod 755 $1/opt/launch.sh
    tar -xOf "$FW" opt/stdplus.ini > $1/pss1/stdplus.ini
    [ -n "$2" ] && tar -xf "$2" -C $1 opt/wcp
    echo "100.00 90.00" > $1/proc/uptime
}
run() { # $1 = root, $2 = script, rest = env
    _root=$1; _script=$2; shift 2
    env -i PATH=$BBPATH R=$_root "$@" $SH $_script
}
tar -xOf "$FW" opt/launch.sh > $W/launch.orig
tar -xOf "$FW" opt/stdplus.ini > $W/ini.orig
tar -xf $P8 -C $W script/after_app_update.sh && mv $W/script/after_app_update.sh $W/install8.sh   # the intermediate's, compared below
tar -xOf $PF script/after_app_update.sh > $W/installF.sh                     # what the radio runs after a WCPFULL copy
printf '#!/bin/sh\nexit 0\n' > $W/after_app_update.stock.sh                 # stand-in for the radio's own after-script
mkdir -p $W/wx && tar -xf $PF -C $W/wx opt/wcp && tar -cf $W/wcpF.tar -C $W/wx opt && rm -rf $W/wx
PW=$W/wcpF.tar                                                               # WCPFULL's opt/wcp, as the updater unpacks it
tar -xf $PR -C $W script/after_app_update.sh && mv $W/script/after_app_update.sh $W/remove.sh

echo "== install (fresh radio): WCPFULL's after-script, the radio's own one stood in (status 0)"
newroot $W/r1 $PW
run $W/r1 $W/installF.sh
check "launch.sh: exactly two lines of ours" '[ "$(grep -c /opt/wcp/ $W/r1/opt/launch.sh)" = 2 ]'
check "launch.sh: the radio's lines unchanged" '[ "$(grep -v /opt/wcp/ $W/r1/opt/launch.sh)" = "$(cat $W/launch.orig)" ]'
check "launch.sh: boot.sh line first, both end with &" '[ "$(grep /opt/wcp/ $W/r1/opt/launch.sh | cut -c1-22 | tr "\n" "|")" = "[ -f /pss2/wcp/bind-ne|[ -f /opt/wcp/run.sh ]|" ] && [ "$(grep /opt/wcp/ $W/r1/opt/launch.sh | grep -c "&$")" = 2 ]'
check "launch.sh: still executable" '[ -x $W/r1/opt/launch.sh ]'
check "saved copy = the radio's launch.sh, byte for byte" 'cmp -s $W/r1/opt/wcp/launch.sh.orig $W/launch.orig'
check "stdplus.ini: CUSTM_PQ/MQB = 5614-WCPF with \\r\\n" 'grep -q "^CUSTM_PQ=5614-WCPF.$" $W/r1/pss1/stdplus.ini && grep -q "^CUSTM_MQB=5614-WCPF.$" $W/r1/pss1/stdplus.ini'
check "stdplus.ini: only those two lines differ" '[ "$(diff $W/ini.orig $W/r1/pss1/stdplus.ini | grep -c "^[<>]")" = 4 ]'
check "files executable" '[ -x $W/r1/opt/wcp/boot.sh ] && [ -x $W/r1/opt/wcp/wcp-vmf ] && [ -x $W/r1/opt/wcp/plugin/wcpbind ]'
a=$(sum $W/r1/opt/launch.sh); b=$(sum $W/r1/pss1/stdplus.ini)
run $W/r1 $W/installF.sh
check "install twice: launch.sh unchanged" '[ "$(sum $W/r1/opt/launch.sh)" = "$a" ]'
check "install twice: stdplus.ini unchanged" '[ "$(sum $W/r1/pss1/stdplus.ini)" = "$b" ]'
echo "  launch.sh after install: ...$(tail -n 4 $W/r1/opt/launch.sh | od -c | tail -n 3 | head -n 2 | tr -s ' ')"

echo "== install failures leave the radio's files untouched"
newroot $W/r3 $PW
printf '#!/bin/sh\nexit 1\n' > $W/stubs/mv; chmod +x $W/stubs/mv
env -i PATH=$W/stubs:$BBPATH R=$W/r3 $SH $W/installF.sh
rm -f $W/stubs/mv
check "mv fails: launch.sh byte-identical" 'cmp -s $W/r3/opt/launch.sh $W/launch.orig'
check "mv fails: stdplus.ini byte-identical" 'cmp -s $W/r3/pss1/stdplus.ini $W/ini.orig'
check "mv fails: no temporary files left" '[ -z "$(ls $W/r3/opt/ | grep -E "\.(new|base)$")" ] && [ ! -f $W/r3/pss1/stdplus.ini.new ]'
newroot $W/r4 $PW
sed -i 1d $W/r4/opt/launch.sh; cp $W/r4/opt/launch.sh $W/launch.noshebang
run $W/r4 $W/installF.sh
check "launch.sh without #!/bin/sh: left alone" 'cmp -s $W/r4/opt/launch.sh $W/launch.noshebang'
newroot $W/r5 $PW
rm $W/r5/opt/launch.sh
run $W/r5 $W/installF.sh
check "no launch.sh: none created" '[ ! -e $W/r5/opt/launch.sh ]'

echo "== install: every file is checked against the manifest first (a full /opt can leave one short)"
check "the manifest lists every file of opt/wcp but itself, with its SHA-256" '[ "$(tar -tf $PW | grep "^opt/wcp/.*[^/]$" | grep -v MANIFEST.sha256 | sed "s#^opt/wcp/##" | sort)" = "$(tar -xOf $PW opt/wcp/MANIFEST.sha256 | cut -c67- | sort)" ] && (cd $W/r1/opt/wcp && sha256sum -c --status MANIFEST.sha256)'
check "the install script carries the manifest's own SHA-256" 'grep -q "^MAN_SHA=$(tar -xOf $PW opt/wcp/MANIFEST.sha256 | sha256sum | cut -c1-64)$" $W/installF.sh'
unverified() { # $1 = name, $2 = root (damaged before the run), $3 = expected launch.sh, $4 = expected stdplus.ini
    _r=$2; _l=$3; _i=$4                 # (check's eval sees its own $1, $2)
    run $_r $W/installF.sh
    check "$1: no line of ours, launch.sh as expected" 'cmp -s $_r/opt/launch.sh $_l && ! grep -q /opt/wcp/ $_r/opt/launch.sh'
    check "$1: version mark plain 5614 (stdplus.ini as expected)" 'cmp -s $_r/pss1/stdplus.ini $_i'
    check "$1: no temporary files left" '[ -z "$(ls $_r/opt/ | grep -E "\.(new|base)$")" ] && [ ! -f $_r/pss1/stdplus.ini.new ]'
}
newroot $W/m1 $PW; head -c 5000 $W/m1/opt/wcp/plugin/wcpdev.so > $W/x; cat $W/x > $W/m1/opt/wcp/plugin/wcpdev.so
unverified "wcpdev.so truncated" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; printf 'X' | dd of=$W/m1/opt/wcp/wcpd bs=1 seek=1000 conv=notrunc 2>/dev/null
unverified "wcpd one byte changed" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; rm $W/m1/opt/wcp/rtk-btfw
unverified "a file missing" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; rm $W/m1/opt/wcp/MANIFEST.sha256
unverified "manifest missing" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; sed -i '$d' $W/m1/opt/wcp/MANIFEST.sha256
unverified "manifest short a line" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; head -c 100000 $W/m1/opt/wcp/busybox > $W/x; cat $W/x > $W/m1/opt/wcp/busybox
unverified "our busybox truncated (no sha256sum)" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; rm $W/m1/opt/wcp/busybox
unverified "our busybox missing" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; run $W/m1 $W/installF.sh; tar -xf $PW -C $W/m1 opt/wcp
head -c 5000 $W/m1/opt/wcp/plugin/wcpdev.so > $W/x; cat $W/x > $W/m1/opt/wcp/plugin/wcpdev.so
unverified "installed before, then a damaged install over it: the earlier lines come out" $W/m1 $W/launch.orig $W/ini.orig
newroot $W/m1 $PW; rm $W/m1/opt/wcp/rtk-btfw; run $W/m1 $W/installF.sh; tar -xf $PW -C $W/m1 opt/wcp; run $W/m1 $W/installF.sh
check "a damaged install, then the package again (whole): same as a fresh install" '[ "$(sum $W/m1/opt/launch.sh)" = "$a" ] && [ "$(sum $W/m1/pss1/stdplus.ini)" = "$b" ]'

echo "== WCPREMOVE"
for r in r1; do
    tar -xf $PR -C $W/$r opt/wcp
    mkdir -p $W/$r/pss2/wcp; echo x > $W/$r/pss2/wcp/bind-next-boot
    # what an SSH test leaves (run.sh): /pss2/wcp/ssh, 700, with the host key and the card's keys
    mkdir -p $W/$r/pss2/wcp/ssh; echo k > $W/$r/pss2/wcp/ssh/host_ed25519; echo a > $W/$r/pss2/wcp/ssh/authorized_keys; chmod 700 $W/$r/pss2/wcp/ssh
    run $W/$r $W/remove.sh
    check "$r: launch.sh byte-identical to the radio's" 'cmp -s $W/$r/opt/launch.sh $W/launch.orig'
    check "$r: stdplus.ini byte-identical to the radio's" 'cmp -s $W/$r/pss1/stdplus.ini $W/ini.orig'
    check "$r: /opt/wcp and /pss2/wcp (marker, SSH keys in /pss2/wcp/ssh) gone" '[ ! -e $W/$r/opt/wcp ] && [ ! -e $W/$r/pss2/wcp ]'
done
newroot $W/r7 ""
run $W/r7 $W/remove.sh
check "WCPREMOVE on a stock radio: nothing changes" 'cmp -s $W/r7/opt/launch.sh $W/launch.orig && cmp -s $W/r7/pss1/stdplus.ini $W/ini.orig'

echo "== launch.sh lines (paths moved into the test root)"
newroot $W/r8 $PW
run $W/r8 $W/installF.sh
grep /opt/wcp/ $W/r8/opt/launch.sh | sed "s#/pss2/#$W/r8/pss2/#g; s#/opt/wcp/#$W/r8/opt/wcp/#g; s#/bin/sh #$SH #g" > $W/lines.sh
printf '#!/bin/sh\necho "$*" >> %s/wcpbind-calls\nexit 0\n' "$W" > $W/r8/opt/wcp/plugin/wcpbind
# run.sh replaced by a marker so the line's effect is visible without its 5-minute card search
printf 'echo ran > %s/runsh-ran\n' "$W" > $W/r8/opt/wcp/run.sh
t0=$(date +%s); env -i PATH=$BBPATH R=$W/r8 $SH $W/lines.sh; t1=$(date +%s); sleep 2
check "no marker: lines return at once" '[ $((t1-t0)) -le 1 ]'
check "no marker: wcpbind not run, nothing in /tmp/wcp" '[ ! -f $W/wcpbind-calls ] && [ ! -e $W/r8/tmp/wcp ]'
check "no marker: run.sh line ran (in the background)" '[ -f $W/runsh-ran ]'
mkdir -p $W/r8/pss2/wcp; echo x > $W/r8/pss2/wcp/bind-next-boot
env -i PATH=$BBPATH R=$W/r8 $SH $W/lines.sh; sleep 3
check "marker: deleted, wcpbind on + status run" '[ ! -e $W/r8/pss2/wcp/bind-next-boot ] && [ "$(cat $W/wcpbind-calls | tr "\n" " ")" = "on status " ]'
check "marker: test boot noted in RAM" '[ -f $W/r8/tmp/wcp/marker-consumed ]'
rm -f $W/wcpbind-calls; env -i PATH=$BBPATH R=$W/r8 $SH $W/lines.sh; sleep 2
check "next boot: marker gone, wcpbind not run again" '[ ! -f $W/wcpbind-calls ]'
cat $W/r8/proc/sys/kernel/random/boot_id > $W/r8/pss2/wcp/bind-next-boot; rm -rf $W/r8/tmp/wcp
env -i PATH=$BBPATH R=$W/r8 $SH $W/lines.sh; sleep 2
check "marker from this same boot (shutdown run of launch.sh): kept, no bind" '[ -f $W/r8/pss2/wcp/bind-next-boot ] && [ ! -f $W/wcpbind-calls ] && [ ! -e $W/r8/tmp/wcp ]'
echo x > $W/r8/pss2/wcp/bind-next-boot; echo "300.00 1.00" > $W/r8/proc/uptime
env -i PATH=$BBPATH R=$W/r8 $SH $W/lines.sh; sleep 2
check "started 300 s after power-on: marker kept, no bind" '[ -f $W/r8/pss2/wcp/bind-next-boot ] && [ ! -f $W/wcpbind-calls ]'

echo "== boot.sh watchdog and marker that cannot be deleted"
newroot $W/r9 $PW
printf '#!/bin/sh\n[ "$1" = on ] && exec sleep 100\nexit 0\n' > $W/r9/opt/wcp/plugin/wcpbind
mkdir -p $W/r9/pss2/wcp; echo x > $W/r9/pss2/wcp/bind-next-boot
t0=$(date +%s); run $W/r9 $W/r9/opt/wcp/boot.sh WAIT=3; t1=$(date +%s)
check "wcpbind hangs: boot.sh ends after the 3 s limit" '[ $((t1-t0)) -ge 2 ] && [ $((t1-t0)) -le 6 ]'
check "wcpbind hangs: killed and logged" 'grep -q "killed" $W/r9/tmp/wcp/boot.log && ! pgrep -f "sleep 100" >/dev/null'
mkdir -p $W/r9/pss2/wcp/bind-next-boot/x; rm -f $W/wcpbind-calls
printf '#!/bin/sh\necho "$*" >> %s/wcpbind-calls\n' "$W" > $W/r9/opt/wcp/plugin/wcpbind
run $W/r9 $W/r9/opt/wcp/boot.sh
check "marker cannot be deleted: no bind, logged" '[ ! -f $W/wcpbind-calls ] && grep -q "could not be deleted" $W/r9/tmp/wcp/boot.log'

echo "== run.sh gate (sleep, insmod, mount, reboot, dmesg are stubs here)"
newroot $W/ra $PW
mkdir -p $W/ra/card $W/ra/sys/class/net $W/ra/sys/bus/usb/devices $W/ra/opt/lib
echo "rootfs / rootfs rw 0 0" > $W/ra/proc/mounts
rs() { env -i PATH=$W/stubs:$BBPATH R=$W/ra STEP=0 ROUNDS=0 "$@" $SH $W/ra/opt/wcp/run.sh; }
newboot() { rm -rf $W/ra/tmp/*; echo "$1" > $W/ra/proc/sys/kernel/random/boot_id; echo "20.00 1.00" > $W/ra/proc/uptime; rm -f $W/stub-calls $W/wcpbind-calls; }
printf '#!/bin/sh\necho "$*" >> %s/wcpbind-calls\n' "$W" > $W/ra/opt/wcp/plugin/wcpbind
newboot b1; rs
check "no card: nothing written, no marker, no restart, nothing in /tmp" '[ -z "$(ls $W/ra/card)" ] && [ ! -e $W/ra/pss2/wcp ] && [ ! -f $W/stub-calls ] && [ -z "$(ls $W/ra/tmp)" ]'
echo "/dev/mmcblk0p1 /card vfat ro,relatime 0 0" >> $W/ra/proc/mounts
rs
check "card without wcp-test: nothing written" '[ -z "$(ls $W/ra/card)" ] && [ ! -e $W/ra/pss2/wcp ] && [ -z "$(ls $W/ra/tmp)" ]'
echo "mypassword1" > $W/ra/card/wcp-test
rs
check "boot 1: wcp-test -> wcp-test.armed, marker = this boot's id" '[ ! -f $W/ra/card/wcp-test ] && [ -f $W/ra/card/wcp-test.armed ] && [ "$(cat $W/ra/pss2/wcp/bind-next-boot)" = b1 ]'
check "boot 1: radio restarted once, nothing loaded" '[ "$(grep -c reboot $W/stub-calls)" = 1 ] && ! grep -q insmod $W/stub-calls'
rm -f $W/stub-calls
run $W/ra $W/ra/opt/wcp/boot.sh; rs
rm -rf $W/ra/tmp/*; run $W/ra $W/ra/opt/wcp/boot.sh; rs
check "boot 1 shutdown (launch.sh runs again, also with an empty /tmp): marker kept, trigger stays armed, nothing runs" '[ -f $W/ra/pss2/wcp/bind-next-boot ] && [ -f $W/ra/card/wcp-test.armed ] && [ ! -f $W/ra/card/wcp-test.failed ] && [ ! -f $W/stub-calls ] && [ ! -f $W/wcpbind-calls ]'
newboot b2
echo "... WCPDEV-WRAPPER-1 /tmp/wcp/stock/libCarPlayPlatformDevice.so ..." > $W/ra/opt/lib/libCarPlayPlatformDevice.so
run $W/ra $W/ra/opt/wcp/boot.sh
check "boot 2: boot.sh consumed the marker and bound" '[ ! -e $W/ra/pss2/wcp/bind-next-boot ] && [ -f $W/ra/tmp/wcp/marker-consumed ] && grep -q "^on" $W/wcpbind-calls'
rs
check "boot 2: wcp-test.armed -> wcp-test.used, translator mode, no restart" '[ -f $W/ra/card/wcp-test.used ] && [ ! -f $W/ra/card/wcp-test.armed ] && grep -q "boot 2 (test), mode translator, plug-in in place: yes" $W/ra/card/wcp-result.txt && grep -q insmod $W/stub-calls && ! grep -q reboot $W/stub-calls'
check "boot 2: steps logged on the card (no dongle here)" 'grep -q "no wlan0" $W/ra/card/wcp-result.txt && grep -q "== i2c" $W/ra/card/wcp-result.txt'
check "boot 2: boot log copied to the card" '[ -s $W/ra/card/wcp-boot.txt ]'
: > $W/ra/card/wcp-result.txt; rm -f $W/stub-calls; echo "1300.00 1.00" > $W/ra/proc/uptime; rs
check "boot 2 shutdown (late start): nothing runs" '[ ! -s $W/ra/card/wcp-result.txt ] && [ ! -f $W/stub-calls ]'
newboot b3; rs
check "boot 3: only wcp-test.used: nothing runs" '[ ! -s $W/ra/card/wcp-result.txt ] && [ ! -f $W/stub-calls ]'
echo "pw" > $W/ra/card/wcp-test.armed
rs
check "armed but no test boot: renamed to wcp-test.failed, no restart, nothing loaded" '[ -f $W/ra/card/wcp-test.failed ] && [ ! -f $W/ra/card/wcp-test.armed ] && ! grep -qE "reboot|insmod" $W/stub-calls 2>/dev/null && [ ! -e $W/ra/pss2/wcp/bind-next-boot ]'
rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; rm -f $W/ra/opt/lib/libCarPlayPlatformDevice.so
newboot b4; rs; newboot b5; run $W/ra $W/ra/opt/wcp/boot.sh; rs
check "plug-in not in place in the test boot: listen test instead, reason logged" '[ -f $W/ra/card/wcp-test.used ] && grep -q "mode listen, plug-in in place: no" $W/ra/card/wcp-result.txt && grep -q "listen test runs instead" $W/ra/card/wcp-result.txt'
rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; rm -rf $W/ra/pss2/wcp; mkdir -p $W/ra/pss2/wcp/bind-next-boot/x
newboot b6; rs
check "marker cannot be written: no restart" '! grep -q reboot $W/stub-calls 2>/dev/null && grep -q "could not write" $W/ra/card/wcp-result.txt'
rm -rf $W/ra/pss2/wcp; rm -f $W/ra/card/*; echo pw > $W/ra/card/wcp-test; rm -f $W/ra/proc/sys/kernel/random/boot_id
rm -rf $W/ra/tmp/*; rm -f $W/stub-calls; rs
check "no boot id: no marker, no restart" '! grep -q reboot $W/stub-calls 2>/dev/null && [ ! -e $W/ra/pss2/wcp/bind-next-boot ]'

echo "== run.sh: Wi-Fi password and stopping wcpd (TERM, up to 12 s, then KILL)"
mkdir -p $W/ra/dev $W/ra/sys/class/bluetooth/hci0 $W/stubs2
ln -sf /dev/urandom $W/ra/dev/urandom
for c in insmod dmesg mount reboot; do cp $W/stubs/$c $W/stubs2/; done      # the real sleep here: the 12 s are timed
rs2() { env -i PATH=$W/stubs2:$BBPATH R=$W/ra STEP=0 ROUNDS=0 "$@" $SH $W/ra/opt/wcp/run.sh; }
testboot() { # $1 = trigger file text; boot 1 arms, boot 2 runs the test
    rm -rf $W/ra/pss2/wcp; rm -f $W/ra/card/* $W/wcpd-calls; printf '%s\n' "$1" > $W/ra/card/wcp-test
    newboot c1; rs2 NOREBOOT=1; newboot c2; run $W/ra $W/ra/opt/wcp/boot.sh; rs2
}
echo "... WCPDEV-WRAPPER-1 /tmp/wcp/stock/libCarPlayPlatformDevice.so ..." > $W/ra/opt/lib/libCarPlayPlatformDevice.so
# wcpd stand-ins: TERM ends it (as wcpd's clean stop does) or is ignored; --hci-down and --power-watch (run.sh's
# standby watcher, copying $W/power-in into the power file) as the real one is called
mkw() { # $1 = obey|ignore (TERM)
    { printf '#!%s sh\n' "$PWD/$BBX"
      printf '[ "$1" = --mfi-test ] && exit 0\n'
      printf '[ "$1" = --hci-down ] && { echo "hci-down $2" >> %s/wcpd-calls; echo "$2 down"; exit 0; }\n' "$W"
      printf 'if [ "$1" = --power-watch ]; then echo "watch $2 $3" >> %s/wcpd-calls; trap "exit 0" TERM; while :; do [ -f %s/power-in ] && echo "state=$(cat %s/power-in)" > "$2"; sleep 0.2; done; fi\n' "$W" "$W" "$W"
      printf 'echo "start $*" >> %s/wcpd-calls\n' "$W"
      [ "$1" = obey ] && printf 'trap "echo term >> %s/wcpd-calls; exit 0" TERM\n' "$W" || printf 'trap "echo term >> %s/wcpd-calls" TERM\n' "$W"
      printf 'while :; do sleep 1; done\n'; } > $W/ra/opt/wcp/wcpd
    chmod +x $W/ra/opt/wcp/wcpd
}
mkw obey
t0=$(date +%s); testboot "mypassword1"; t1=$(date +%s)
check "password from the trigger file: used, logged, no password file" 'grep -q "^WCP_PSK=mypassword1$" $W/ra/tmp/run/wcp/ap.env && grep -q "password: mypassword1 (the first line of the trigger file)" $W/ra/card/wcp-result.txt && [ ! -e $W/ra/card/wcp-wifi-password.txt ]'
check "wcpd got TERM and ended by itself: no KILL, stop logged, run.sh went on at once" 'grep -q "^term$" $W/wcpd-calls && grep -q "wcpd stopped after about" $W/ra/card/wcp-result.txt && ! grep -q "killed" $W/ra/card/wcp-result.txt && grep -q "== DONE" $W/ra/card/wcp-result.txt && [ $((t1-t0)) -le 8 ]'
testboot "pw"
pw=$(cat $W/ra/card/wcp-wifi-password.txt 2>/dev/null)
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
check "wcpd ignores TERM: killed after 12 s, logged, nothing left running" 'grep -q "did not stop within 12 s: killed" $W/ra/card/wcp-result.txt && [ $((t1-t0)) -ge 12 ] && [ $((t1-t0)) -le 20 ] && ! pgrep -f "$W/ra/opt/wcp/wcpd" >/dev/null'

echo "== run.sh: SSH (keys only, on the access point's address) and the standby grace time (sleep is real here)"
# stand-ins: wcpd (mkw above), hostapd, the package busybox's ifconfig/route/udhcpd, and dropbearmulti (records how
# it is started; TERM ends it)
mkw obey
printf '#!%s sh\necho "hostapd $*" >> %s/net-calls\necho AP-ENABLED\ntrap "exit 0" TERM\nwhile :; do sleep 1; done\n' "$PWD/$BBX" "$W" > $W/ra/opt/wcp/hostapd
cp $W/ra/opt/wcp/busybox $W/bb-real 2>/dev/null
printf '#!%s sh\ncase "$1" in ifconfig|route) echo "$*" >> %s/net-calls ;; udhcpd) echo "udhcpd" >> %s/net-calls; trap "exit 0" TERM; while :; do sleep 1; done ;; *) exec %s "$@" ;; esac\n' "$PWD/$BBX" "$W" "$W" "$PWD/$BBX" > $W/ra/opt/wcp/busybox
printf '#!%s sh\nif [ "$1" = dropbearkey ]; then echo "key $*" >> %s/db-calls; case "$2" in -t) echo HOSTKEY > "$5" ;; -y) echo "Public key portion is:"; echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHOST root@radio"; echo "Fingerprint: SHA256:testfingerprint" ;; esac; exit 0; fi\necho "dropbear $*" >> %s/db-calls\ntrap "echo dbterm >> %s/db-calls; exit 0" TERM\nwhile :; do sleep 1; done\n' "$PWD/$BBX" "$W" "$W" "$W" > $W/ra/opt/wcp/dropbearmulti
chmod +x $W/ra/opt/wcp/hostapd $W/ra/opt/wcp/busybox $W/ra/opt/wcp/dropbearmulti
mkdir -p $W/ra/sys/class/net/wlan0
ED='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAjY+kEWfS6uAR3sBJKIXGkX5ZNIvEzngqc4sJm//rFG me@laptop'
EC='ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEru+RbAr3YsxMUqUlN3d3hikIffkuHADejCAtnQq2wAHlaTNowlPtD+Ax33kqj9kBFtGgtqRt9u+8r5ZnRWc+0='
RSA2K='ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQBAfGTxmgbG3cHiz+6h+ffTFNvJ6xeq+wJ82qwXRLCq2xSfQM/FxqlRWZdt9/haCnY1Ck3qnCCKHGUnHMIKVF1jiRWP4S3SK5zP2K8HjoyszsfRXE98wUmgWz8a/8QizUvO7JTAHzv7JjL+wygm1DOVHCjvEDnBeAyMYfCSeYn1/BWH/2QvVvsJV2r3r+kPDuS6LCEuxAGBabIAnqieGX2Js2csW4QYK3ABSQKid9ak5uXHhrBuWajwj1Utb0FA1WQ9SiiyXK9Wg9TRt3iroXpUlpVieDXsVqEjf8Cz1Ll0ksJ4aqEgKwzNbn6i4MCVsqRIifWcGcM1bMOSCjcj8yH6 laptop'
RSA1K='ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAAAgQB4Tfjm5s7iyr9E0+S8PWc53IsR5WuUJsQqE5atbkaJznVeyrV8L/qfFx5aslDVj85CJ4+1j95idjQ49t2GQBl8FdmLh6RkRLqwFggEzpE0cWfBMQotcKFwXUyW2BsR1NWPQOQPYS/P9v/bLI0WYevJqBTzatsUERPj6Bfscdxi1g== old'
tb() { # $1 = trigger text; then extra settings for the test boot. Card files are set up by the caller.
    # BGJ (optional): shell commands run in the background once the test's standby watcher has started (so its
    # sleeps count from the start of the test, not from boot 1)
    _t=$1; shift
    rm -f $W/ra/card/wcp-test* $W/ra/card/wcp-result.txt $W/wcpd-calls $W/db-calls $W/net-calls $W/power-in; rm -rf $W/ra/pss2/wcp/bind-next-boot
    printf '%s\n' "$_t" > $W/ra/card/wcp-test
    if [ -n "${BGJ:-}" ]; then
        ( i=0; until grep -q "^watch " $W/wcpd-calls 2>/dev/null || [ $i -ge 300 ]; do sleep 0.2; i=$((i+1)); done; eval "$BGJ" ) &
    fi
    newboot c1; rs2 NOREBOOT=1; newboot c2; run $W/ra $W/ra/opt/wcp/boot.sh; rs2 "$@"
    [ -n "${BGJ:-}" ] && wait; BGJ=
}
left() { pgrep -f "$W/ra/opt/wcp/(wcpd|dropbearmulti|hostapd|busybox)" >/dev/null; }
R1=$W/ra/card/wcp-result.txt
AK=$W/ra/pss2/wcp/ssh/authorized_keys
rm -rf $W/ra/pss2/wcp/ssh
printf '%s\r\n# a comment\r\n\r\ncommand="sh" %s\r\nssh-dss AAAAB3NzaC1kc3MAAACBAP x\r\n%s\r\nssh-ed25519 AAAAB3NzaC1yc2EAAAADAQABAAAAgQ x\r\n%s\r\n%s\r\n%s\r\n' "$ED" "$ED" "$EC" "$RSA1K" "$RSA2K" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI$(printf %045d 0) x" > $W/ra/card/wcp-ssh-key.pub
tb "mypassword1" STEP=1 TICK=1 ROUNDS=2
check "SSH: the three good keys installed (ed25519, ecdsa, rsa 2048), CR removed, nothing else" '[ "$(cat $AK)" = "$(printf "%s\n%s\n%s" "$ED" "$EC" "$RSA2K")" ]'
check "SSH: refused with reasons: options before the key, ssh-dss, key not of its type, RSA 1024, bad length" 'grep -q "line 4 refused: characters other than" $R1 && grep -q "line 5 refused: type .ssh-dss. not accepted" $R1 && grep -q "line 7 refused: the key does not belong to type ssh-ed25519" $R1 && grep -q "line 8 refused: wrong key length for ssh-rsa" $R1 && grep -q "line 10 refused: wrong key length for ssh-ed25519" $R1'
check "SSH: key folder 700, authorized_keys 600, host key made once with dropbearkey (ed25519) and kept in /pss2/wcp/ssh" '[ "$(stat -c %a $W/ra/pss2/wcp/ssh)" = 700 ] && [ "$(stat -c %a $AK)" = 600 ] && [ "$(stat -c %a $W/ra/pss2/wcp/ssh/host_ed25519)" = 600 ] && [ "$(grep -c "key dropbearkey -t ed25519 -f $W/ra/pss2/wcp/ssh/host_ed25519" $W/db-calls)" = 1 ]'
check "SSH: the host key fingerprint is on the card" 'grep -q "Fingerprint: SHA256:testfingerprint" $R1 && grep -q "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHOST" $R1'
check "SSH: dropbear on 192.168.43.1:22 only, keys from /pss2/wcp/ssh, no forwarding to the radio's network, 3 tries; after the access point" '[ "$(grep "^dropbear " $W/db-calls)" = "dropbear dropbear -F -E -j -k -T 3 -p 192.168.43.1:22 -r $W/ra/pss2/wcp/ssh/host_ed25519 -D $W/ra/pss2/wcp/ssh -P $W/ra/tmp/wcp/dropbear.pid" ] && grep -n "" $R1 | grep -q "access point up" && [ "$(grep -n "access point up" $R1 | cut -d: -f1)" -lt "$(grep -n "SSH: listening" $R1 | cut -d: -f1)" ]'
check "SSH: stopped at the end with the rest, logged, nothing left running" 'grep -q "^dbterm$" $W/db-calls && grep -q "SSH: stopped (end of the test)" $R1 && ! left'
check "standby watcher started (wcpd --power-watch with wcp-vmf), translator told the power file, stopped at the end" 'grep -q "^watch $W/ra/tmp/wcp/power $W/ra/opt/wcp/wcp-vmf$" $W/wcpd-calls && grep -q "^WCP_POWER_FILE=$W/ra/tmp/wcp/power$" $W/ra/tmp/run/wcp/ap.env && grep -q "standby watcher stopped (last state: awake)" $R1'
check "end of the test: Bluetooth switched off" 'grep -q "^hci-down hci0$" $W/wcpd-calls && grep -q "bluetooth: hci0 down" $R1'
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

echo "== WCPPHONES (the Phones button; its own folder /opt/wcpui)"
PP=build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONES.tar
PPR=build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONESREMOVE.tar
PRO=build/packages/old/WCPREMOVE-before-phones.tar      # the remover from before the Phones button
tar -xOf $PP script/after_app_update.sh > $W/pinstall.sh
tar -xOf $PPR script/after_app_update.sh > $W/premove.sh
tar -xOf $PRO script/after_app_update.sh > $W/remove.old.sh
ui() { tar -xf $PP -C $1 opt/wcpui; }                   # as the updater does: tar -xvf <pkg> opt/wcpui -C /
stock() { cmp -s $1/opt/launch.sh $W/launch.orig && cmp -s $1/pss1/stdplus.ini $W/ini.orig; }
gone() { [ ! -e $1/opt/wcp ] && [ ! -e $1/opt/wcpui ] && [ ! -e $1/pss2/wcp ] && [ ! -e $1/pss2/wcpui ]; }
# A WCPFULL flash over an installed radio: the updater unpacks the update file's own opt/launch.sh (so every line we
# added is gone) and opt/wcp, the radio's own after-script runs (stood in), then the wireless steps. /opt/wcpui and
# /pss2/wcpui stay (the updater never deletes them), so the Phones button is off until WCPPHONES goes on again.
# /pss1/stdplus.ini: rcS copies the reflashed /opt/stdplus.ini over it at the next start (modelled as the stock file).
i8() { cp $W/launch.orig $1/opt/launch.sh; chmod 755 $1/opt/launch.sh; cp $W/ini.orig $1/pss1/stdplus.ini
       tar -xf $PW -C $1 opt/wcp; run $1 $W/installF.sh; }
ip() { ui $1; run $1 $W/pinstall.sh "WCPUI_SH=$SH"; }
rall() { tar -xf $PR -C $1 opt/wcp; run $1 $W/remove.sh; }
rp() { tar -xf $PPR -C $1 opt/wcpui; run $1 $W/premove.sh; }

newroot $W/p1 $PW; run $W/p1 $W/installF.sh
cp $W/p1/opt/launch.sh $W/launch.8; cp $W/p1/pss1/stdplus.ini $W/ini.8
ip $W/p1
check "FULL then PHONES: exactly two lines of ours" '[ "$(grep -c /opt/wcpui/ $W/p1/opt/launch.sh)" = 2 ]'
check "FULL then PHONES: our first line sits where the pwr_agent line was, check.sh line is the last" '[ "$(grep -n /opt/wcpui/ $W/p1/opt/launch.sh | cut -d: -f1 | tr "\n" " ")" = "$(grep -n "^./pwr_agent -o -v &$" $W/launch.orig | cut -d: -f1) $(grep -c "" $W/p1/opt/launch.sh) " ]'
check "FULL then PHONES: every other line as before (the wireless lines too)" '[ "$(grep -v /opt/wcpui/ $W/p1/opt/launch.sh)" = "$(grep -v "^./pwr_agent -o -v &$" $W/launch.8)" ]'
check "FULL then PHONES: no bare pwr_agent line left, the new line starts it in the background both ways" '! grep -q "^./pwr_agent" $W/p1/opt/launch.sh && grep -q "libwcpui.so.* ./pwr_agent -o -v & else ./pwr_agent -o -v & fi$" $W/p1/opt/launch.sh'
check "FULL then PHONES: saved copy = launch.sh of before, byte for byte" 'cmp -s $W/p1/opt/wcpui/launch.sh.before $W/launch.8'
check "FULL then PHONES: stdplus.ini not touched (version mark stays 5614-WCPF)" 'cmp -s $W/p1/pss1/stdplus.ini $W/ini.8'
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
mkdir -p $W/p1/pss2/wcp; echo x > $W/p1/pss2/wcp/bind-next-boot
rall $W/p1
check "FULL, PHONES, FULL again, PHONES again, then WCPREMOVE: launch.sh and stdplus.ini byte-identical to the radio's" 'stock $W/p1'
check "... and /opt/wcp, /opt/wcpui, /pss2/wcp, /pss2/wcpui gone" 'gone $W/p1'

newroot $W/p2 $PW; run $W/p2 $W/installF.sh; ip $W/p2; rall $W/p2
check "FULL then PHONES, then WCPREMOVE: byte-identical, all four folders gone" 'stock $W/p2 && gone $W/p2'
newroot $W/p6 $PW; run $W/p6 $W/installF.sh; ip $W/p6; i8 $W/p6; rall $W/p6
check "FULL, PHONES, FULL again (button off, /opt/wcpui left), then WCPREMOVE: byte-identical, all four folders gone" 'stock $W/p6 && gone $W/p6'
newroot $W/p7 $PW; run $W/p7 $W/installF.sh; ip $W/p7; i8 $W/p7; rp $W/p7
check "FULL, PHONES, FULL again, then WCPPHONESREMOVE: launch.sh and stdplus.ini = a fresh WCPFULL install, Phones folders gone" 'cmp -s $W/p7/opt/launch.sh $W/launch.8 && cmp -s $W/p7/pss1/stdplus.ini $W/ini.8 && [ ! -e $W/p7/opt/wcpui ] && [ ! -e $W/p7/pss2/wcpui ] && [ -f $W/p7/opt/wcp/run.sh ]'
newroot $W/p9 $PW; run $W/p9 $W/installF.sh; ip $W/p9; i8 $W/p9; ip $W/p9; rp $W/p9
check "FULL, PHONES, FULL again, PHONES again, then WCPPHONESREMOVE: = a fresh WCPFULL install" 'cmp -s $W/p9/opt/launch.sh $W/launch.8 && cmp -s $W/p9/pss1/stdplus.ini $W/ini.8 && [ ! -e $W/p9/opt/wcpui ]'
rall $W/p9
check "... then WCPREMOVE: byte-identical, all four folders gone" 'stock $W/p9 && gone $W/p9'

newroot $W/p3 ""; ip $W/p3; cp $W/p3/opt/launch.sh $W/p3i
check "PHONES without FULL: two lines of ours, stdplus.ini untouched" '[ "$(grep -c /opt/wcpui/ $W/p3/opt/launch.sh)" = 2 ] && cmp -s $W/p3/pss1/stdplus.ini $W/ini.orig'
check "PHONES without FULL: saved copy = the radio's launch.sh" 'cmp -s $W/p3/opt/wcpui/launch.sh.before $W/launch.orig'
rp $W/p3
check "PHONES without FULL, then WCPPHONESREMOVE: byte-identical, folders gone" 'stock $W/p3 && gone $W/p3'
ip $W/p3; rall $W/p3
check "PHONES without FULL, then WCPREMOVE: byte-identical, folders gone" 'stock $W/p3 && gone $W/p3'

newroot $W/p4 ""; ip $W/p4; i8 $W/p4
check "PHONES then FULL: the Phones lines are gone (button off), launch.sh = a fresh WCPFULL install" 'cmp -s $W/p4/opt/launch.sh $W/launch.8 && [ "$(grep -c /opt/wcpui/ $W/p4/opt/launch.sh)" = 0 ]'
rp $W/p4
check "PHONES then FULL, then WCPPHONESREMOVE: launch.sh = a fresh WCPFULL install, stdplus.ini too" 'cmp -s $W/p4/opt/launch.sh $W/launch.8 && cmp -s $W/p4/pss1/stdplus.ini $W/ini.8'
check "... the wireless package's saved copy is the radio's launch.sh again; /opt/wcp kept" 'cmp -s $W/p4/opt/wcp/launch.sh.orig $W/launch.orig && [ -f $W/p4/opt/wcp/run.sh ] && [ ! -e $W/p4/opt/wcpui ] && [ ! -e $W/p4/pss2/wcpui ]'
rall $W/p4
check "... then WCPREMOVE: byte-identical, folders gone" 'stock $W/p4 && gone $W/p4'
newroot $W/p5 ""; ip $W/p5; i8 $W/p5; rall $W/p5
check "PHONES then FULL, then WCPREMOVE: byte-identical, folders gone" 'stock $W/p5 && gone $W/p5'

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
printf '#!%s sh\necho "args=$* preload=$LD_PRELOAD" >> %s/pwr-calls\nsleep 3\n' "$PWD/$BBX" "$W" > $W/g/run/pwr_agent; chmod +x $W/g/run/pwr_agent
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

echo "== WCPPHONES packages"
echo "WCPPHONES listing:"; tar -tvf $PP | awk '{print "  " $3, $6}'
for p in $PP $PPR; do
    check "$(basename $p | sed 's/.*ROW_//'): only config.txt, opt/stdplus.ini, script/, opt/wcpui/" '[ -z "$(tar -tf $p | grep -vE "^(config.txt|opt/stdplus.ini|script/(before|after)_app_update.sh|script/|opt/|opt/wcpui/.*)$")" ]'
    check "... config.txt: every flag 0 but middleware, only opt/wcpui" '[ "$(tar -xOf $p config.txt)" = "$(printf "kernel_update:0\nbootloader_update:0\nvip_update:0\nbt_update:0\nmiddleware_update:1\n[file]:[opt/wcpui]")" ]'
    check "... stdplus.ini as in WCPREMOVE (only AP_VER changed); before-script does nothing (WCPREMOVE's)" '[ "$(tar -xOf $p opt/stdplus.ini | sha256sum)" = "$(tar -xOf $PR opt/stdplus.ini | sha256sum)" ] && [ "$(tar -xOf $p script/before_app_update.sh | sha256sum)" = "$(tar -xOf $PR script/before_app_update.sh | sha256sum)" ]'
done
check "WCPPHONES holds exactly libwcpui.so, libwcpui-hmi.so, check.sh" '[ "$(tar -tf $PP | grep "^opt/wcpui/." | sort | tr "\n" " ")" = "opt/wcpui/check.sh opt/wcpui/libwcpui-hmi.so opt/wcpui/libwcpui.so " ]'
check "WCPREMOVE: its script ends with after_remove.sh, word for word" '[ "$(tail -n +2 package/after_remove.sh)" = "$(tail -n $(($(grep -c "" package/after_remove.sh) - 1)) $W/remove.sh)" ]'
check "... which is the old remover's but for the sync before each mv and the 5614-WCPF mark (WCPFULL)" '[ "$(tail -n +2 $W/remove.old.sh)" = "$(tail -n +2 package/after_remove.sh | sed -e "s/{ sync; mv \(.*\); }/mv \1/" -e "s/|CUSTM_\(PQ\|MQB\)=5614-WCPF//" -e "s/takes WCPTEST7, WCPTEST8 or WCPFULL.s wireless part off/takes WCPTEST7 or WCPTEST8 off/" -e "s/(5614-WCPT, 5614-WCP8 or 5614-WCPF -> 5614)/(5614-WCPT or 5614-WCP8 -> 5614)/")" ]'
check "WCPREMOVE: lists only opt/wcp, as before" '[ "$(tar -xOf $PR config.txt | sha256sum)" = "$(tar -xOf $PRO config.txt | sha256sum)" ] && [ "$(tar -tf $PR)" = "$(tar -tf $PRO)" ]'
check "WCPFULL holds the manifest, and its install script has no placeholder left (nor the intermediate's)" 'tar -tf $PF | grep -qx opt/wcp/MANIFEST.sha256 && ! grep -q "@MANIFEST" $W/installF.sh && ! grep -q "@MANIFEST" $W/install8.sh'

echo "== package"
check "WCPREMOVE: only config.txt, opt/stdplus.ini, script/, opt/wcp/removing" '[ -z "$(tar -tf $PR | grep -vE "^(config.txt|opt/stdplus.ini|script/.*|opt/|opt/wcp/|opt/wcp/removing)$")" ]'
check "WCPREMOVE: config.txt every flag 0 but middleware, only opt/wcp" '[ "$(tar -xOf $PR config.txt)" = "$(printf "kernel_update:0\nbootloader_update:0\nvip_update:0\nbt_update:0\nmiddleware_update:1\n[file]:[opt/wcp]")" ]'
check "WCPREMOVE: stdplus.ini = the update file's with only AP_VER changed (7.4.9.9)" '[ "$(tar -xOf $PR opt/stdplus.ini | diff - $W/ini.orig | grep -c "^[<>]")" = 2 ] && tar -xOf $PR opt/stdplus.ini | grep -q "^AP_VER=7.4.9.9"'
echo "WCPREMOVE listing:"; tar -tf $PR | sed 's/^/  /'
echo "== WCPFULL (the whole 5614 update plus the wireless files; the radio's own scripts unchanged)"
PF=build/packages/std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar
if [ ! -f $PF ]; then echo "  (no $PF: package/build_full.py; WCPFULL checks skipped)"; else
mkdir -p $W/f
tar -xOf "$FW" opt/stdplus.ini > $W/f/ini.stock; tar -xOf $PF opt/stdplus.ini > $W/f/ini.full
tar -xOf "$FW" script/after_app_update.sh > $W/f/after.stock; tar -xOf "$FW" script/before_app_update.sh > $W/f/before.stock
tar -xOf $PF script/after_app_update.sh > $W/f/after.sh
python3 package/build_full.py --compare "$FW" $PF > $W/f/compare.txt 2>&1; cmprc=$?
check "member by member: every stock member, same order, end-of-archive the same" '[ $cmprc = 0 ] && grep -q "^stock members in the same order: yes; stock members missing: 0" $W/f/compare.txt'
check "... only opt/stdplus.ini (data) and script/after_app_update.sh (size, data) changed" '[ "$(grep "^changed" $W/f/compare.txt | awk "{print \$2}" | tr "\n" " ")" = "opt/stdplus.ini script/after_app_update.sh " ] && grep "^changed  opt/stdplus.ini" $W/f/compare.txt | grep -qv "header"'
check "... added: opt/wcp/ (as in WCPTEST8) and script/after_app_update.stock.sh, nothing else" '[ -z "$(grep "^added" $W/f/compare.txt | awk "{print \$2}" | grep -vE "^(opt/wcp/.*|script/after_app_update.stock.sh)$")" ] && [ "$(grep -c "^added    opt/wcp/" $W/f/compare.txt)" = "$(tar -tf $P8 | grep -c "^opt/wcp/")" ]'
check "... the opt/wcp files are WCPTEST8s, byte for byte" 'for n in $(tar -tf $P8 | grep "^opt/wcp/.*[^/]$"); do [ "$(tar -xOf $P8 $n | sha256sum)" = "$(tar -xOf $PF $n | sha256sum)" ] || exit 1; done'
check "config.txt, before_app_update.sh: the update file's, byte for byte (all five flags 1; opt etc usr mirrorlink lib/firmware)" '[ "$(tar -xOf $PF config.txt | sha256sum)" = "$(tar -xOf "$FW" config.txt | sha256sum)" ] && [ "$(tar -xOf $PF script/before_app_update.sh | sha256sum)" = "$(sha256sum < $W/f/before.stock)" ] && [ "$(tar -xOf $PF config.txt | grep -c "_update:1")" = 5 ]'
check "after_app_update.stock.sh = the update file's after_app_update.sh, byte for byte" '[ "$(tar -xOf $PF script/after_app_update.stock.sh | sha256sum)" = "$(sha256sum < $W/f/after.stock)" ]'
check "opt/stdplus.ini: only AP_VER 7.4.0.3 -> 7.4.0.4" '[ "$(diff $W/f/ini.stock $W/f/ini.full | grep -c "^[<>]")" = 2 ] && grep -q "^AP_VER=7.4.0.4.$" $W/f/ini.full && [ "$(wc -c < $W/f/ini.stock)" = "$(wc -c < $W/f/ini.full)" ]'
sed -n '/^F=${R}\/opt\/launch.sh$/,/^# Marks the radio/p' $W/install8.sh | sed '$d' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > $W/f/steps8
sed -n '/^F=${R}\/opt\/launch.sh$/,/^# --- end of the WCPTEST8 steps/p' $W/f/after.sh | sed '$d' > $W/f/stepsF
check "the wrapper: the radio's script first (own process, status checked), then the WCPTEST8 steps word for word" 'grep -q "^/bin/sh \"\$D/after_app_update.stock.sh\"$" $W/f/after.sh && grep -q "^ST=\$?$" $W/f/after.sh && [ "$(grep -n "after_app_update.stock.sh\"$" $W/f/after.sh | cut -d: -f1)" -lt "$(grep -n "^F=" $W/f/after.sh | cut -d: -f1)" ] && [ -s $W/f/steps8 ] && cmp -s $W/f/steps8 $W/f/stepsF'
# a radio root as the updater leaves it before after_app_update.sh: the update file's /opt/launch.sh and
# /opt/stdplus.ini (the package's), opt/wcp, no /pss1/stdplus.ini (deleted because "opt" is listed), the radio's
# other /pss1 and /pss2 files (stand-ins), and script/ with the wrapper next to a stand-in for the radio's script
fullroot() { # $1 = dir, $2 = stand-in's exit status
    rm -rf $1; mkdir -p $1/opt $1/pss1/config $1/pss2/app_data $1/pss2/wcp $1/script
    tar -xOf $PF opt/launch.sh > $1/opt/launch.sh; chmod 755 $1/opt/launch.sh
    cp $W/f/ini.full $1/opt/stdplus.ini
    tar -xf $PF -C $1 opt/wcp
    echo coding > $1/pss1/DIAG_PSS_CODING.pss; echo conf > $1/pss1/config/conf; echo paired > $1/pss2/app_data/x; echo key > $1/pss2/wcp/keep
    cp $W/f/after.sh $1/script/after_app_update.sh
    printf '#!/bin/sh\necho ran > %s/stock-ran\ngrep -c /opt/wcp/ %s/opt/launch.sh > %s/stock-saw-lines\nexit %s\n' $1 $1 $1 $2 > $1/script/after_app_update.stock.sh
    (cd $1 && find pss1 pss2 -type f | sort | xargs md5sum) > $1.pss.md5
}
fullrun() { env -i PATH=$BBPATH R=$1 $SH $1/script/after_app_update.sh > $1.out 2>&1; echo $? > $1.rc; }
pssok() { [ "$( (cd $1 && find pss1 pss2 -type f | grep -v "^pss1/stdplus.ini$" | sort | xargs md5sum) )" = "$(cat $1.pss.md5)" ]; }
fullroot $W/f1 0; fullrun $W/f1
check "full install: the radio's script ran first (before any line of ours), exit status 0" '[ -f $W/f1/stock-ran ] && [ "$(cat $W/f1/stock-saw-lines)" = 0 ] && [ "$(cat $W/f1.rc)" = 0 ]'
check "full install: launch.sh = the update file's + exactly the two lines; launch.sh.orig = the update file's" '[ "$(grep -c /opt/wcp/ $W/f1/opt/launch.sh)" = 2 ] && [ "$(grep -v /opt/wcp/ $W/f1/opt/launch.sh)" = "$(cat $W/launch.orig)" ] && cmp -s $W/f1/opt/wcp/launch.sh.orig $W/launch.orig'
check "full install: /opt/stdplus.ini CUSTM_PQ/MQB 5614-WCPF, AP_VER 7.4.0.3, CRLF line ends kept, nothing else" 'grep -q "^CUSTM_PQ=5614-WCPF.$" $W/f1/opt/stdplus.ini && grep -q "^CUSTM_MQB=5614-WCPF.$" $W/f1/opt/stdplus.ini && grep -q "^AP_VER=7.4.0.3.$" $W/f1/opt/stdplus.ini && [ "$(diff $W/f/ini.stock $W/f1/opt/stdplus.ini | grep -c "^[<>]")" = 4 ] && [ "$(grep -c "$(printf "\r")$" $W/f1/opt/stdplus.ini)" = "$(grep -c "" $W/f1/opt/stdplus.ini)" ]'
check "full install: /pss1 and /pss2 untouched (no /pss1/stdplus.ini made; /pss2/wcp kept)" '[ ! -e $W/f1/pss1/stdplus.ini ] && pssok $W/f1'
a=$(sum $W/f1/opt/launch.sh); b=$(sum $W/f1/opt/stdplus.ini); fullrun $W/f1
check "full install twice: launch.sh and stdplus.ini unchanged" '[ "$(sum $W/f1/opt/launch.sh)" = "$a" ] && [ "$(sum $W/f1/opt/stdplus.ini)" = "$b" ]'
fullroot $W/f2 1; fullrun $W/f2
check "radio's script fails (status 1): our steps skipped, launch.sh and stdplus.ini as the update file has them, status 1 passed on" '[ -f $W/f2/stock-ran ] && [ "$(cat $W/f2.rc)" = 1 ] && cmp -s $W/f2/opt/launch.sh $W/launch.orig && cmp -s $W/f2/opt/stdplus.ini $W/f/ini.full && [ ! -e $W/f2/opt/wcp/launch.sh.orig ] && pssok $W/f2'
fullroot $W/f3 0; printf x >> $W/f3/opt/wcp/wcpd; fullrun $W/f3
check "a damaged opt/wcp file: no line of ours, mark plain 5614 (AP_VER still put back)" '[ "$(grep -c /opt/wcp/ $W/f3/opt/launch.sh)" = 0 ] && grep -q "^CUSTM_PQ=5614.$" $W/f3/opt/stdplus.ini && grep -q "^AP_VER=7.4.0.3.$" $W/f3/opt/stdplus.ini && pssok $W/f3'
fullroot $W/f4 0; cp $W/ini.orig $W/f4/pss1/stdplus.ini; (cd $W/f4 && find pss1 pss2 -type f | grep -v "^pss1/stdplus.ini$" | sort | xargs md5sum) > $W/f4.pss.md5; fullrun $W/f4
check "/pss1/stdplus.ini still there (the updater could not delete it): only its CUSTM lines change" '[ "$(diff $W/ini.orig $W/f4/pss1/stdplus.ini | grep -c "^[<>]")" = 4 ] && grep -q "^CUSTM_PQ=5614-WCPF.$" $W/f4/pss1/stdplus.ini && pssok $W/f4'
fullroot $W/f5 0; tar -xOf "$FW" script/after_app_update.sh | sed "s#/pss2/#$W/f5/pss2/#g; s#/race/#$W/f5/race/#g" > $W/f5/script/after_app_update.stock.sh
mkdir -p $W/f5/race/database; tar -xOf "$FW" script/before_app_update.sh | sed "s#/opt/gresfiles/#$W/f5/opt/gresfiles/#; s#of=/dev/mtdblock5#of=$W/f5/logo#; s#/sysupdate/system/script/logo.bin#/dev/null#" > $W/f5/before.sh
mkdir -p $W/f5/opt/gresfiles; env -i PATH=$W/stubs:$BBPATH $SH $W/f5/before.sh > /dev/null 2>&1; fullrun $W/f5
check "the radio's own scripts (paths moved into the test root): /opt/gresfiles and /pss2/app_data emptied, /opt/wcp and /pss2/wcp kept, our steps after them" '[ ! -e $W/f5/opt/gresfiles ] && [ -z "$(ls $W/f5/pss2/app_data)" ] && [ -f $W/f5/pss2/wcp/keep ] && [ -f $W/f5/opt/wcp/wcpd ] && [ "$(grep -c /opt/wcp/ $W/f5/opt/launch.sh)" = 2 ] && grep -q "status 0" $W/f5.out'
mkdir -p $W/f1/pss2/wcp; cp -p $W/f1/opt/stdplus.ini $W/f1/pss1/stdplus.ini   # rcS's copy at the next start
run $W/f1 $W/remove.sh
check "WCPREMOVE after WCPFULL: launch.sh = the update file's, byte for byte; /opt/wcp and /pss2/wcp gone" 'cmp -s $W/f1/opt/launch.sh $W/launch.orig && [ ! -e $W/f1/opt/wcp ] && [ ! -e $W/f1/pss2/wcp ]'
check "WCPREMOVE after WCPFULL: version mark back to 5614 (CRLF kept), every other line unchanged" 'grep -q "^CUSTM_PQ=5614.$" $W/f1/pss1/stdplus.ini && grep -q "^CUSTM_MQB=5614.$" $W/f1/pss1/stdplus.ini && ! grep -q "=5614-WCP" $W/f1/pss1/stdplus.ini && [ "$(grep -v "^CUSTM_" $W/f1/pss1/stdplus.ini)" = "$(grep -v "^CUSTM_" $W/f1/opt/stdplus.ini)" ] && [ "$(grep -c "" $W/f1/pss1/stdplus.ini)" = "$(grep -c "" $W/f1/opt/stdplus.ini)" ]'
fi

sha256sum build/packages/*.tar
[ "$fails" = 0 ] && echo "ALL REHEARSAL CHECKS PASSED" || echo "$fails CHECK(S) FAILED"
