#!/bin/sh
# WCPTEST8/WCPFULL, test boot only: puts the dual-mode CarPlay plug-in in place (docs/design/dual-mode-plugin.md) before the
# radio starts its CarPlay programs. Since 16 Dec 2026 ("watch" build) only run.sh starts this, synchronously, as
# "boot.sh bind", right after it has consumed the one-boot marker (/opt/wcp/state/bind-next-boot, on the radio's root
# file system; it used to be /pss2/wcp/bind-next-boot, which something on the radio deleted). run.sh writes the marker
# when it finds an SD card with wcp-test (docs/car/WCPFULL-STEPS.md); the owner then restarts the radio (two knobs; since
# W006 nothing of ours restarts it); in the next boot run.sh
# deletes the marker first and only then calls this. So this script never looks at the marker itself.
# The first launch.sh line (L1) still names the old /pss2 marker (kept byte for byte, so WCPREMOVE stays the same):
# nothing writes that file any more, so L1 is false. Should an old one be left over, L1 starts this script without
# "bind": it then only removes that old file and binds nothing.
# Never more than 120 s after start (launch.sh runs about 10 s after start; the CarPlay programs load the plug-in a few
# seconds later). wcpbind itself refuses (radio stays stock) in update mode, when the plug-in is already loaded, or
# when the files are not the expected ones. A watchdog kills wcpbind after WAIT seconds.
# R and WAIT are only set when this script is tested off the radio.
OLDM=${R}/pss2/wcp/bind-next-boot
T=${R}/tmp/wcp
WB=${R}/opt/wcp/plugin/wcpbind
BB=${R}/opt/wcp/busybox
L=$T/boot.log
# Trace (diagnostics): one short line per step and the reason of every exit, in the radio's own /tmp (RAM, gone at the
# next start), so it exists even when our RAM disk does not. run.sh copies it to the card (wcp-boot-trace.txt). The
# radio's /tmp is only 5 MiB: the file never grows past 2048 bytes (a line that would pass that is left out), and a
# line is at most 200 bytes. Never read back by this script, never changes what it does.
TR=${R}/tmp/wcp-boot.trace
tr_() {
    _l="$*"
    if [ ${#_l} -gt 200 ]; then
        _c=$(printf '%s' "$_l" | $BB tr '\n' ' ' 2>/dev/null | $BB head -c 200 2>/dev/null)
        if [ -n "$_c" ] && [ ${#_c} -le 200 ]; then _l=$_c; else _l="(line of ${#_l} bytes left out)"; fi
    fi
    _o=; [ -f $TR ] && _o=$(cat $TR 2>/dev/null)
    [ $(( ${#_o} + ${#_l} + 2 )) -le 2048 ] || return 0
    echo "$_l" >> $TR 2>/dev/null
}
up() { read u rest < ${R}/proc/uptime; echo "$u"; }
# a boot id as the trace shows it: its first 8 characters, or what else the text is
bid() { case "$1" in '') echo "empty" ;; *[!0-9a-f-]*) echo "not-an-id(${#1}b)" ;; *) echo "${1%%-*}" ;; esac; }
# our lines of /proc/mounts: the radio's /tmp, our /tmp/wcp, /pss2
mnts() { _m=; while read _d _mp _t _o _r; do case "$_mp" in ${R}/tmp|$T|${R}/pss2) _m="$_m ${_mp#$R}=$_t($_o)" ;; esac; done < ${R}/proc/mounts; echo "${_m:- none}"; }
# Free RAM: MemFree + Cached from /proc/meminfo, in KiB (this kernel has no MemAvailable). Unreadable counts as 0.
memfree() {
    _mf=; _mc=
    [ -r ${R}/proc/meminfo ] && while read _k _v _r; do case "$_k" in MemFree:) _mf=$_v ;; Cached:) _mc=$_v ;; esac; done < ${R}/proc/meminfo
    case "$_mf" in ''|*[!0-9]*) echo 0; return ;; esac
    case "$_mc" in ''|*[!0-9]*) echo 0; return ;; esac
    echo $((_mf + _mc))
}
U=$(up)
ID=$(cat ${R}/proc/sys/kernel/random/boot_id 2>/dev/null)
MEMF=$(memfree)
if [ "$1" != bind ]; then
    # started by the old L1 line: an old /pss2 marker is left over. Removed; nothing bound.
    rm -f $OLDM
    tr_ "boot.sh start up=${U:-?} pid=$$ id=$(bid "$ID"): started without 'bind' (old launch.sh line, old marker $OLDM): old marker removed: $([ -e $OLDM ] && echo NO-still-there || echo yes); nothing bound"
    exit 0
fi
tr_ "boot.sh start up=${U:-?} pid=$$ id=$(bid "$ID") (bind, called by run.sh after it consumed the marker) mem=$MEMF mounts:$(mnts 2>/dev/null)"
[ "${U%%.*}" -lt 120 ] 2>/dev/null || { tr_ "exit: uptime ${U:-unreadable} (not < 120 s): not the start-up run"; exit 0; }
[ -n "$ID" ] || { tr_ "exit: no boot id"; exit 0; }
# Everything this script writes (log, test-boot note, wcpbind's alias of the stock plug-in) goes into our own RAM
# disk, mounted here first.
# Our own RAM disk at /tmp/wcp (at most 24 MiB; RAM is only taken for what is in it): the radio's own /tmp is a 5 MB
# RAM disk shared with its programs, too small for our unpacked programs and logs. Mounted by whichever of boot.sh
# and run.sh comes first, exactly once: only the one that CREATES the folder mounts on it (mkdir is atomic), so
# nothing is ever mounted over files already there; the other waits until /proc/mounts shows it. "Mounted" is only
# ever read from /proc/mounts, never from mount's exit status (that and mount's messages only go into the trace).
# It stays mounted until power-off.
ismnt() { while read _d _mp _t _r; do [ "$_mp" = "$T" ] && [ "$_t" = tmpfs ] && return 0; done < ${R}/proc/mounts; return 1; }
ramdisk() {
    ismnt && { tr_ "ramdisk: already mounted"; return 0; }
    if mkdir $T 2>/dev/null; then
        _me=$(mount -t tmpfs -o size=24m,mode=0755 wcp $T 2>&1); _mr=$?
        tr_ "ramdisk: mkdir ok; mount status $_mr msg=[$_me]"
        ismnt && return 0
        rmdir $T 2>/dev/null
        tr_ "ramdisk: not in /proc/mounts after mount; folder removed: $([ -e $T ] && echo no || echo yes)"
        return 1
    fi
    tr_ "ramdisk: $T exists already (mkdir failed): waiting up to 5 s for the other script's mount"
    _n=0; while [ $_n -lt 5 ]; do sleep 1; ismnt && { tr_ "ramdisk: mounted by the other script"; return 0; }; _n=$((_n+1)); done
    return 1
}
# Too little free RAM, or no RAM disk: nothing is bound (run.sh will not unpack our programs either, and says why on
# the card). An existing RAM disk of ours (run.sh was first) is used as it is.
# This script only puts a few KiB into the RAM disk (tmpfs takes RAM only for what is in it), so its own limit is
# 16 MiB. The big one, 24 + 64 MiB = 90112 KiB, is run.sh's, checked again right before it unpacks our programs
# (until 16 Dec 2026 this script used 90112 too; the car's free RAM at this early point is unknown, see the trace).
MINRAM=16384
ismnt || [ "$MEMF" -ge $MINRAM ] || { tr_ "exit: free RAM $MEMF KiB (MemFree + Cached) < $MINRAM: no RAM disk, no bind"; exit 0; }
ramdisk || { tr_ "exit: no RAM disk at $T: no bind; mounts:$(mnts 2>/dev/null)"; exit 0; }
tr_ "ramdisk ok; mounts:$(mnts 2>/dev/null)"
say() { echo "$(up) boot: $*" >> $L; }
# run.sh looks for this to know that this boot is the test boot (RAM only, gone at the next start). Written
# before the sync below: run.sh first looks after about 5 s, and a slow sync must not make it miss this boot.
echo "$(up) one-boot marker consumed (by run.sh)" > $T/marker-consumed
tr_ "marker-consumed written: $([ -f $T/marker-consumed ] && echo yes || echo NO) up=$(up)"
sync
say "one-boot marker consumed by run.sh; binding the plug-in"
if [ ! -x $WB ] || [ ! -f ${R}/opt/wcp/plugin/wcpdev.so ]; then
    say "plug-in files missing: no plug-in this boot"
    tr_ "exit: plug-in files missing: no bind"
    exit 0
fi
# Is the radio's carplayd running already, and has it loaded its device plug-in? (built-ins only; the bind only
# takes for a carplayd that loads the plug-in after it: the answer for the car is in the trace)
CPD=none; for f in ${R}/proc/[0-9]*/cmdline; do
    c=; { IFS= read -r c < "$f"; } 2>/dev/null   # (read's status is 1 at a NUL-separated cmdline's end: never clear c on it)
    case "$c" in *carplayd*) p=${f%/cmdline}; p=${p##*/}; m=no
        while IFS= read -r x; do case "$x" in *libCarPlayPlatformDevice*) m=yes; break ;; esac; done < ${R}/proc/$p/maps 2>/dev/null
        CPD="pid $p, device plug-in loaded: $m"; break ;; esac
done
tr_ "carplayd before the bind: $CPD"
$WB on >> $L 2>&1 &
P=$!
( sleep ${WAIT:-10}; kill -9 $P 2>/dev/null ) &
D=$!
wait $P
r=$?
kill $D 2>/dev/null
if [ $r = 137 ]; then say "wcpbind took more than ${WAIT:-10} s: killed (exit $r)"; else say "wcpbind exit $r"; fi
$WB status >> $L 2>&1
tr_ "end: wcpbind exit $r up=$(up)"
exit 0
