#!/bin/sh
# WCPTEST8, one boot only: puts the dual-mode CarPlay plug-in in place (docs/dual-mode-plugin.md) before the
# radio starts its CarPlay programs. launch.sh starts this in the background, and only while the one-boot marker
# exists. run.sh writes the marker when it finds an SD card with wcp-test (docs/WCPTEST8-STEPS.md), then restarts
# the radio. NOT RUN ON THE REAL RADIO YET.
#
# Not at shutdown: the radio's inittab runs "rcS stop" at shutdown, and rcS then runs launch.sh again, in the
# boot that wrote the marker. The marker holds the kernel boot id of the boot that wrote it; this script only
# acts in a LATER boot, and never more than 120 s after start (launch.sh runs about 10 s after start).
# Order matters: the marker is deleted first. If it cannot be deleted, nothing is bound, so the marker can
# never cause more than one test boot. wcpbind itself refuses (radio stays stock) in update mode, when the
# plug-in is already loaded, or when the files are not the expected ones. A watchdog kills wcpbind after
# WAIT seconds. Nothing waits for this script: launch.sh has already moved on.
# R and WAIT are only set when this script is tested off the radio.
M=${R}/pss2/wcp/bind-next-boot
T=${R}/tmp/wcp
WB=${R}/opt/wcp/plugin/wcpbind
L=$T/boot.log
up() { read u rest < ${R}/proc/uptime; echo "$u"; }
U=$(up); [ "${U%%.*}" -lt 120 ] 2>/dev/null || exit 0
ID=$(cat ${R}/proc/sys/kernel/random/boot_id 2>/dev/null)
[ -n "$ID" ] || exit 0
[ "$(cat $M 2>/dev/null)" = "$ID" ] && exit 0      # written in this same boot: shutdown, not the test boot
rm -f $M
mkdir -p $T || exit 0
say() { echo "$(up) boot: $*" >> $L; }
if [ -e $M ]; then
    say "the one-boot marker could not be deleted: no plug-in this boot"
    exit 0
fi
# run.sh looks for this to know that this boot is the test boot (RAM only, gone at the next start). Written
# before the sync below: run.sh first looks after about 5 s, and a slow sync must not make it miss this boot.
echo "$(up) one-boot marker deleted" > $T/marker-consumed
sync
say "one-boot marker deleted; binding the plug-in"
if [ ! -x $WB ] || [ ! -f ${R}/opt/wcp/plugin/wcpdev.so ]; then
    say "plug-in files missing: no plug-in this boot"
    exit 0
fi
$WB on >> $L 2>&1 &
P=$!
( sleep ${WAIT:-10}; kill -9 $P 2>/dev/null ) &
D=$!
wait $P
r=$?
kill $D 2>/dev/null
if [ $r = 137 ]; then say "wcpbind took more than ${WAIT:-10} s: killed (exit $r)"; else say "wcpbind exit $r"; fi
$WB status >> $L 2>&1
exit 0
