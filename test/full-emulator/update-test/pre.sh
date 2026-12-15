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
# UT_OPTFS (emu.sh): /opt on a file system of its own with a known size, so the free space WCPFULL's after-script
# measures (df) is a real number. The emulator's root is a RAM file system that reports no size at all (the script
# then installs nothing, which is the safe side). A tmpfs holding a copy of /opt, sized "used + UT_OPTFS MiB", is
# bound over /opt before the updater starts. Test only; the radio's /opt is on its root UBIFS.
if [ -f /test/optfs.kb ]; then
    H=$($B cat /test/optfs.kb)
    $B mkdir -p /test/optfs
    $B mount -t tmpfs -o size=1024m optfs /test/optfs && $B cp -a /opt/. /test/optfs/ &&
    U=$($B df -k /test/optfs | $B awk 'NR==2{print $3}') &&
    $B mount -o remount,size=$((U + H))k /test/optfs && $B mount -o bind /test/optfs /opt && cd /opt &&
    echo "TEST: /opt on its own tmpfs (UT_OPTFS): used $U KiB + headroom $H KiB; df /opt: $($B df -k /opt | $B tail -n 1)" ||
    echo "TEST: UT_OPTFS: /opt could not be put on its own tmpfs"
fi
( cd / && $B find opt pss1 pss2 -type f 2>/dev/null | $B sort | while read f; do $B md5sum "$f"; done > /tmp/before.md5 )
$B cp -p /opt/launch.sh /tmp/launch.before; $B cp -p /opt/stdplus.ini /tmp/opt-stdplus.before; $B cp -p /pss1/stdplus.ini /tmp/pss1-stdplus.before
echo "TEST: snapshot $($B wc -l < /tmp/before.md5) files; PATH=$PATH"
