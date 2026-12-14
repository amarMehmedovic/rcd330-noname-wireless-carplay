#!/bin/sh
# EMULATOR ONLY (emu.sh layer probe). Normal-mode boot: which paths survive a guest reboot (markers), and what the
# radio writes into /sysupdate when an update is started from the menu (printed whenever it changes).
B=/opt/dbg/busybox
for d in / /opt /pss1 /pss2 /sysupdate /tmp; do
    m=${d%/}/.wcp-persist-marker
    if [ -f $m ]; then echo "TEST-PROBE: marker in $d survived: $($B cat $m)"; else echo "TEST-PROBE: no marker in $d"; fi
done
mount -o remount,rw / 2>/dev/null
for d in / /opt /pss1 /pss2 /sysupdate /tmp; do
    echo "boot at $($B date) uptime $($B cut -d' ' -f1 /proc/uptime)" > ${d%/}/.wcp-persist-marker 2>/dev/null \
        || echo "TEST-PROBE: cannot write a marker in $d"
done
echo "TEST-PROBE: markers written; PATH=$PATH; mounts: $($B grep -E 'pss|sysupdate| / ' /proc/mounts | $B tr '\n' ';')"
old=
while true; do
    cur="$($B ls -la /sysupdate 2>&1 | $B md5sum) $($B cat /sysupdate/*.ini 2>/dev/null | $B md5sum) $($B grep -c sd /proc/mounts)"
    if [ "$cur" != "$old" ]; then
        old=$cur
        echo "TEST-PROBE: t=$($B cut -d' ' -f1 /proc/uptime) /sysupdate changed:"; $B ls -la /sysupdate | $B sed 's/^/TEST-PROBE:   /'
        for f in /sysupdate/*.ini; do echo "TEST-PROBE: $f:"; $B cat "$f" | $B tr -d '\r' | $B sed 's/^/TEST-PROBE:   /'; done
        echo "TEST-PROBE: sd mounts: $($B grep sd /proc/mounts | $B tr '\n' ';')"
    fi
    sleep 1
done
