#!/bin/sh
# EMULATOR ONLY (emu.sh layer installed with UT_CARDTEST=1). Stands in for the SD card of a wireless card test:
# a small FAT image on a RAM disk, under the device name the wireless package's run.sh looks for, holding
# wcp-test. Run by rcS just before launch.sh.
B=/opt/dbg/busybox
$B mknod /dev/mmcblk0p1 b 1 2
$B dd if=/test/card.img of=/dev/mmcblk0p1 bs=64k 2>/dev/null
$B mkdir -p /mnt/sdcard
/bin/busybox mount -t vfat /dev/mmcblk0p1 /mnt/sdcard
echo "CARDTEST: card: $($B grep mmcblk /proc/mounts) files: $($B ls /mnt/sdcard | $B tr '\n' ' ')" > /dev/console
