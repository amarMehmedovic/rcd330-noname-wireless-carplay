#!/bin/sh
# EMULATOR ONLY (emu.sh layer installed with UT_CARDTEST=1). Stand-in for reboot: the emulator cannot carry files
# over a restart, so this prints what the radio would restart with, and returns.
B=/opt/dbg/busybox
{
echo "CARDTEST: reboot asked at uptime $($B cat /proc/uptime), boot id $($B cat /proc/sys/kernel/random/boot_id)"
sleep 2
echo "CARDTEST: before the shutdown run: attempt: [$($B cat /pss2/wcpui/attempt 2>/dev/null)]"
# what the radio's shutdown does first (inittab: shutdown = rcS stop, which runs launch.sh again in normal mode)
( cd /opt && ./launch.sh >/dev/null 2>&1 )
echo "CARDTEST: right after the shutdown run of launch.sh: attempt: [$($B cat /pss2/wcpui/attempt 2>/dev/null)]"
sleep 1
echo "CARDTEST: /opt/wcp/state/bind-next-boot: $($B cat /opt/wcp/state/bind-next-boot 2>&1); /pss2/wcp/bind-next-boot (old place): $($B cat /pss2/wcp/bind-next-boot 2>&1)"
echo "CARDTEST: watchers: $(for f in /proc/[0-9]*/cmdline; do $B tr '\0' ' ' < $f 2>/dev/null | $B grep -q 'opt/wcp/run.sh' && echo -n "${f%/cmdline} "; done)"
echo "CARDTEST: history.txt:"; $B sed 's/^/CARDTEST:   /' /opt/wcp/state/history.txt 2>&1
echo "CARDTEST: /pss2/wcpui: $($B ls /pss2/wcpui 2>&1 | $B tr '\n' ' ')"
echo "CARDTEST: attempt: [$($B cat /pss2/wcpui/attempt 2>/dev/null)] start-fails: [$($B cat /pss2/wcpui/start-fails 2>/dev/null)] disabled: [$($B cat /pss2/wcpui/disabled 2>/dev/null)]"
echo "CARDTEST: hmi running: $($B pidof hmi) with the add-on: $($B grep -c libwcpui-hmi /proc/$($B pidof hmi | $B cut -d' ' -f1)/maps 2>/dev/null) map lines; card: $($B ls /mnt/sdcard | $B tr '\n' ' ')"
echo "CARDTEST END"
} > /dev/console 2>&1
exit 0
