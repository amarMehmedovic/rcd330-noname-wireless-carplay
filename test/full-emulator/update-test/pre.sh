# EMULATOR ONLY. Sourced by the test lines in rcS (update mode, see rcS-update-test.diff) before sysupdate starts:
# the USB stick (Docker: /usb.img on a loop device; native: the --usb stick, /dev/sda) and a snapshot to compare with.
B=/opt/dbg/busybox
if [ -f /usb.img ]; then
    [ -e /dev/loop0 ] || $B mknod /dev/loop0 b 7 0
    $B losetup /dev/loop0 /usb.img && echo "TEST: usb stick attached (loop0)"
else
    i=0; while [ $i -lt 10 ] && [ ! -e /sys/block/sda ]; do sleep 1; i=$((i+1)); done
    [ -e /sys/block/sda ] && [ ! -e /dev/sda ] && $B mknod /dev/sda b 8 0
    echo "TEST: usb stick: $($B ls -l /dev/sd* 2>&1 | $B tr '\n' ' ')"
fi
( cd / && $B find opt pss1 pss2 -type f 2>/dev/null | $B sort | while read f; do $B md5sum "$f"; done > /tmp/before.md5 )
$B cp -p /opt/launch.sh /tmp/launch.before; $B cp -p /opt/stdplus.ini /tmp/opt-stdplus.before; $B cp -p /pss1/stdplus.ini /tmp/pss1-stdplus.before
echo "TEST: snapshot $($B wc -l < /tmp/before.md5) files; PATH=$PATH"
