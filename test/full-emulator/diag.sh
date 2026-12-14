#!/bin/sh
B=/opt/dbg/busybox
sleep ${1:-100}
{
for p in $($B pidof carplayd) 789 798 799; do echo "pid $p: $($B grep -E 'State|PPid' /proc/$p/status 2>/dev/null | $B tr '\n' ' ')"; done
echo "=== DIAG run carplayd"
$B syslogd -n -O /tmp/sys.log &
SL=$!
sleep 1
cd /opt; . ./sourceme.sh 2>/dev/null
( sleep 15; echo "=== DIAG listen while running"; $B netstat -lnp 2>&1 | $B grep -vE "unix|^Active|^Proto" ) &
LD_PRELOAD=/lib/libSegFault.so SEGFAULT_SIGNALS=all _=/opt/carplayd $B timeout 25 /opt/dbg/carplayd_fg > /dev/console 2>&1
echo "carplayd exit $?"
$B netstat -lnp 2>&1 | $B grep -iE "carplay|7000|LISTEN" | $B head
sleep 2; kill $SL; echo "=== DIAG syslog"; $B grep -vE "OptLog" /tmp/sys.log | $B tail -80
echo "=== DIAG END"
} > /dev/console 2>&1
