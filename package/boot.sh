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
# Everything this script writes (log, test-boot note, wcpbind's alias of the stock plug-in) goes into our own RAM
# disk, mounted here first.
# Our own RAM disk at /tmp/wcp (at most 24 MiB; RAM is only taken for what is in it): the radio's own /tmp is a 5 MB
# RAM disk shared with its programs, too small for our unpacked programs and logs. Mounted by whichever of boot.sh
# and run.sh comes first, exactly once: only the one that CREATES the folder mounts on it (mkdir is atomic), so
# nothing is ever mounted over files already there; the other waits until /proc/mounts shows it. "Mounted" is only
# ever read from /proc/mounts, never from mount's exit status. It stays mounted until power-off.
ismnt() { while read _d _mp _t _r; do [ "$_mp" = "$T" ] && [ "$_t" = tmpfs ] && return 0; done < ${R}/proc/mounts; return 1; }
ramdisk() {
    ismnt && return 0
    if mkdir $T 2>/dev/null; then
        mount -t tmpfs -o size=24m,mode=0755 wcp $T 2>/dev/null
        ismnt && return 0
        rmdir $T 2>/dev/null
        return 1
    fi
    _n=0; while [ $_n -lt 5 ]; do sleep 1; ismnt && return 0; _n=$((_n+1)); done
    return 1
}
# Free RAM first: MemFree + Cached from /proc/meminfo, in KiB (this kernel has no MemAvailable). Our RAM disk may
# grow to 24 MiB (programs about 8 MiB, the rest logs); below 24 + 64 MiB = 90112 KiB free nothing of ours is mounted,
# bound or unpacked, so the radio keeps its memory and cable CarPlay stays the stock one. Unreadable counts as too
# little. (The emulator shows about 650 MiB free; the real radio's number is in wcp-result.txt and wcp-install.txt.)
MINRAM=90112
memfree() {
    _mf=; _mc=
    [ -r ${R}/proc/meminfo ] && while read _k _v _r; do case "$_k" in MemFree:) _mf=$_v ;; Cached:) _mc=$_v ;; esac; done < ${R}/proc/meminfo
    case "$_mf" in ''|*[!0-9]*) echo 0; return ;; esac
    case "$_mc" in ''|*[!0-9]*) echo 0; return ;; esac
    echo $((_mf + _mc))
}
# Too little free RAM, or no RAM disk: nothing is bound (run.sh will not unpack our programs either, and says why on
# the card). An existing RAM disk of ours (run.sh was first) is used as it is.
ismnt || [ "$(memfree)" -ge $MINRAM ] || exit 0
ramdisk || exit 0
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
