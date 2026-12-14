#!/bin/sh
# EMULATOR ONLY. Started by the test lines in rcS next to the updater. Every 10 s, for up to LIMIT s (default 40 min),
# prints to the console what the updater is doing (memory, file counts (du shows 0 on the RAM disk), running
# cp/tar/scripts, out-of-memory messages). Runs the report (/sbin/reboot = reboot-stub.sh, prints once) when the
# updater asks to reboot, when the install has gone quiet (something under /opt, /pss1, /pss2 changed since the
# snapshot, then 60 s without further change and without cp/tar/update scripts running), 60 s after flag.ini
# stops saying FLAG_UPDATE_HOST, or at the time limit.
B=/opt/dbg/busybox
LIMIT=${1:-2400}
STEP=10
sleep 5
echo "TEST: mounts: $($B grep -E 'loop|sd|mntPoint' /proc/mounts | $B tr '\n' ';') block: $($B ls /sys/block | $B tr '\n' ' ')"
t=0; changed=; sig0=; quiet=0
while [ $t -le $LIMIT ]; do
    [ -d /tmp/test-report ] && exit 0
    f=$($B cat /sysupdate/flag.ini 2>/dev/null | $B tr -d '\r\n')
    n=$(cd / && $B find opt pss1 pss2 -newer /tmp/before.md5 2>/dev/null | $B wc -l)
    busy=$($B ps | $B grep -E ' (cp|tar|rm|mkdir|sh [^ ]*_app_update[^ ]*)( |$)|_app_update' | $B grep -v grep | $B wc -l)
    echo "TEST: watch t=${t}s flag=[$f] $($B free | $B awk 'NR==2{print "mem used " $3 " free " $4 " KiB"}')" \
         "files: backup $($B find /sysupdate/backup 2>/dev/null | $B wc -l) system $($B find /sysupdate/system 2>/dev/null | $B wc -l) opt/wcp $($B find /opt/wcp 2>/dev/null | $B wc -l) changed $n busy $busy"
    $B ps | $B grep -E 'cp |tar |rm |mkdir |_app_update|sysupdate|reboot' | $B grep -v grep | $B sed 's/^/TEST:   ps /'
    $B dmesg | $B grep -iE 'out of memory|oom|allocation fail|killed process' | $B tail -3 | $B sed 's/^/TEST:   kernel /'
    if [ "$f" != FLAG_UPDATE_HOST ] && [ -z "$changed" ]; then changed=$t; echo "TEST: flag.ini changed to [$f]"; fi
    if [ -n "$changed" ] && [ $((t - changed)) -ge 60 ]; then echo "TEST: no reboot request 60 s after the flag changed"; break; fi
    sig="$n $(cd / && $B find opt pss1 pss2 -newer /tmp/before.md5 2>/dev/null | $B xargs $B ls -ld 2>/dev/null | $B md5sum)"
    if [ "$n" -gt 0 ] && [ "$busy" = 0 ] && [ "$sig" = "$sig0" ]; then quiet=$((quiet + STEP)); else quiet=0; fi
    sig0=$sig
    if [ $quiet -ge 60 ]; then echo "TEST: install quiet for 60 s (no change, no cp/tar/scripts)"; break; fi
    sleep $STEP; t=$((t + STEP))
done
[ $t -gt $LIMIT ] && echo "TEST: watch time limit ($LIMIT s) reached"
/sbin/reboot
