#!/bin/sh
# Emulator test stand-in for /sbin/reboot: shows what the update changed instead of rebooting.
# Prints once (also called by watch.sh at its time limit), then blocks so the caller never goes on.
B=/opt/dbg/busybox
$B mkdir /tmp/test-report 2>/dev/null || { while true; do sleep 3600; done; }
CR=$(printf '\r')
echo 1 > /proc/sys/kernel/printk    # keep kernel messages (camera errors) out of the report and the base64
sync
echo "TEST: updater asked to reboot (or watch.sh gave up): reboot $*"
echo "TEST: flag $($B cat /sysupdate/flag.ini)"
( cd / && $B find opt pss1 pss2 -type f 2>/dev/null | $B sort | while read f; do $B md5sum "$f"; done > /tmp/after.md5 )
echo "TEST: files changed, added or removed (- before, + after):"
$B diff /tmp/before.md5 /tmp/after.md5 | $B grep -E '^[-+][0-9a-f]' | $B sed 's/^\([-+]\)\([0-9a-f]*\)  */TEST-CHG \1 \2 /' | $B sort -k4 -k2
echo "TEST: ls /opt/wcp:"; $B ls -la /opt/wcp 2>&1 | $B sed 's/^/TEST:   /'
echo "TEST: ls /pss2/wcp:"; $B ls -la /pss2/wcp 2>&1 | $B sed 's/^/TEST:   /'
echo "TEST: ls /opt/wcpui:"; $B ls -la /opt/wcpui 2>&1 | $B sed 's/^/TEST:   /'
echo "TEST: ls /pss2/wcpui:"; $B ls -la /pss2/wcpui 2>&1 | $B sed 's/^/TEST:   /'
echo "TEST: launch.sh lines of ours: wcp $($B grep -c '/opt/wcp/' /opt/launch.sh) wcpui $($B grep -c '/opt/wcpui/' /opt/launch.sh); pwr_agent lines:"; $B grep pwr_agent /opt/launch.sh | $B sed 's/^/TEST:   /'
echo "TEST: wcpui launch.sh.before same as launch.sh before: $($B cmp -s /tmp/launch.before /opt/wcpui/launch.sh.before 2>/dev/null && echo yes || echo no); launch.sh accepted by this sh -n: $(/bin/sh -n /opt/launch.sh 2>&1 && echo yes)"
for n in launch:/opt/launch.sh opt-stdplus:/opt/stdplus.ini pss1-stdplus:/pss1/stdplus.ini; do
    f=${n#*:}; b=/tmp/${n%%:*}.before
    echo "TEST: $f: lines $($B grep -c '' $b 2>/dev/null) -> $($B grep -c '' $f 2>/dev/null)," \
         "CRLF lines $($B grep -c "$CR\$" $b 2>/dev/null) -> $($B grep -c "$CR\$" $f 2>/dev/null)," \
         "mode $($B stat -c %a $b 2>/dev/null) -> $($B stat -c %a $f 2>/dev/null); diff:"
    $B diff $b $f | $B tr -d '\r' | $B sed 's/^/TEST:   /'
done
echo "TEST: launch.sh tail:"; $B tail -3 /opt/launch.sh | $B sed 's/^/TEST:   /'
echo "TEST: launch.sh.orig same as launch.sh before: $($B cmp -s /tmp/launch.before /opt/wcp/launch.sh.orig 2>/dev/null && echo yes || echo no)"
if [ -d /test/orig ]; then   # the stock firmware's files (emu.sh puts them in the layer)
    for n in launch.sh:/opt/launch.sh opt-stdplus.ini:/opt/stdplus.ini pss1-stdplus.ini:/pss1/stdplus.ini; do
        o=/test/orig/${n%%:*}; f=${n#*:}
        echo "TEST: $f byte-identical to the stock firmware's: $($B cmp -s $o $f && echo yes || echo no) (md5 $($B md5sum < $f | $B cut -c1-32), stock $($B md5sum < $o | $B cut -c1-32))"
    done
    echo "TEST: /opt/wcp exists: $([ -e /opt/wcp ] && echo yes || echo no); /pss2/wcp exists: $([ -e /pss2/wcp ] && echo yes || echo no); /opt/wcpui exists: $([ -e /opt/wcpui ] && echo yes || echo no); /pss2/wcpui exists: $([ -e /pss2/wcpui ] && echo yes || echo no)"
fi
echo "TEST: version and upgrade marks:"
$B grep -HE '^(CUSTM_PQ|CUSTM_MQB|AP_VER|STARTUP_AFTER_UPGRADE_FLAG|CODINGS?)=' /opt/stdplus.ini /pss1/stdplus.ini | $B tr -d '\r' | $B sed 's/^/TEST:   /'
echo "TEST: update_info:"; $B cat /sysupdate/update_info.ini | $B tr -d '\r' | $B sed 's/^/TEST:   /'
echo "TEST: /sysupdate:"; $B ls -la /sysupdate /sysupdate/system /sysupdate/backup 2>&1 | $B sed 's/^/TEST:   /'
echo "TEST: memory:"; $B free | $B sed 's/^/TEST:   /'
# Changed or added files under 64 KiB, for the next test's starting state (emu.sh state); the big
# /opt/wcp files are taken from the package there and checked against the md5 list above.
L=$( cd / && for f in $($B diff /tmp/before.md5 /tmp/after.md5 | $B sed -n 's/^+[0-9a-f]*  *//p'); do
    [ "$($B stat -c %s "$f")" -lt 65536 ] && echo "$f"; done )
echo "TEST-B64-BEGIN" $L   # one line (word splitting joins the names)
( cd / && $B tar -cf - $L | $B gzip -9 | $B base64 )
echo "TEST-B64-END"
echo "TEST END"
while true; do sleep 3600; done
