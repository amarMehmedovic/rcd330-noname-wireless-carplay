#!/bin/sh
# /opt/wcpui/check.sh: started in the background by one line in launch.sh (docs/phones-button-research.md §7.5).
# Counts starts of the Phones add-on that went wrong and switches the add-on off for good when they repeat.
#
# /pss2/wcpui/attempt holds "<phase> <boot id>": written as "start" by the launch.sh line just before hmi starts
# with the add-on, as "draw" by the add-on before it first draws; the add-on removes it when all went well.
# An attempt left over from an EARLIER boot means that boot ended badly (hang, crash without a signal, or the
# ignition was switched off in between). This boot then runs stock (the launch.sh line saw the marker); here it
# is counted and removed, so the next boot tries again. 3 failed starts or 2 failed draws write "disabled".
#
# One restart is planned and must not count (research §12): a wireless card test (WCPTEST8's run.sh) writes this
# boot's id to /pss2/wcp/bind-next-boot and restarts the radio about 2 s later, often before the add-on has had
# its 30 s to call the start good. So while this boot's own "start" marker is there (at most 2 minutes), this
# script looks once a second; when that file holds this boot's id, hmi is still running and nothing is disabled,
# it removes the marker, and the next boot (the test drive) starts with the add-on. If hmi had crashed, the
# marker stays and is counted as before. If hmi was frozen by the add-on yet still running, this costs one more
# bad start: the next boot's marker is then left by a restart nobody planned, and is counted.
# The restart itself runs launch.sh once more (inittab: shutdown = rcS stop, which has no "stop" case). Its
# pwr_agent line stands down then (it sees the same file) and writes no new marker; should one appear all the
# same, the check.sh started by that run (this script again, looking at once) removes it: a second layer.
# Shell built-ins only, plus the radio's own sleep.
D=/pss2/wcpui
K=/pss2/wcp/bind-next-boot
[ -d $D ] || exit 0
read up rest < /proc/uptime || exit 0
[ "${up%%.*}" -lt 120 ] || exit 0          # launch.sh also runs at shutdown: do nothing then
read boot < /proc/sys/kernel/random/boot_id || exit 0
[ -n "$boot" ] || exit 0
phase=; id=
[ ! -f $D/attempt ] || read phase id rest < $D/attempt
if [ "$phase" = start ] && [ "$id" = "$boot" ]; then
    t=0
    while [ $t -lt 120 ] && [ -f $D/attempt ]; do
        [ $t = 0 ] || sleep 1
        t=$((t + 1))
        [ -f $K ] || continue
        kid=; read kid rest < $K
        [ "$kid" = "$boot" ] || continue
        [ ! -e $D/disabled ] || exit 0
        alive=
        for p in /proc/[0-9]*; do
            c=; read c rest 2>/dev/null < $p/comm || continue
            [ "$c" != hmi ] || { alive=1; break; }
        done
        [ -n "$alive" ] || exit 0
        phase=; id=
        read phase id rest < $D/attempt || exit 0
        [ "$phase" = start ] && [ "$id" = "$boot" ] && rm -f $D/attempt
        exit 0
    done
    exit 0
fi
sleep 40
[ -f $D/attempt ] || exit 0
read phase id rest < $D/attempt
[ "$id" != "$boot" ] || exit 0             # this boot's own marker: the add-on is still in that phase
case "$phase" in
start) f=$D/start-fails; limit=3 ;;
draw) f=$D/draw-fails; limit=2 ;;
*) rm -f $D/attempt; exit 0 ;;
esac
n=0
[ ! -f $f ] || read n rest < $f
case "$n" in ''|*[!0-9]*) n=0 ;; esac
n=$((n + 1))
echo $n > $f
rm -f $D/attempt
[ $n -lt $limit ] || echo "$phase failed $n times" > $D/disabled
exit 0
