#!/bin/sh
# WCPTEST8: wireless CarPlay test. Does nothing unless an SD card holds wcp-test (or, in the test boot that
# follows, wcp-test.armed). See docs/WCPTEST8-STEPS.md. NOT RUN ON THE REAL RADIO YET.
#
# Two boots, because the dual-mode CarPlay plug-in must be in place before the radio starts its CarPlay programs,
# and the SD card is mounted only later (by the radio's media software):
#   boot 1, card has wcp-test:   rename it to wcp-test.armed, write the one-boot marker /pss2/wcp/bind-next-boot,
#                                restart the radio. Nothing else is loaded.
#   boot 2: launch.sh sees the marker, boot.sh deletes it and binds the plug-in (RAM only, this boot only);
#           this script finds wcp-test.armed, renames it to wcp-test.used, and runs the test: dongle, Bluetooth,
#           Wi-Fi access point, then the translator (wireless CarPlay) for 20 minutes, logs on the card.
#   wcp-test.armed without a test boot (the marker was not consumed): renamed to wcp-test.failed, nothing runs,
#   no restart. Only a fresh wcp-test ever restarts the radio, and it is renamed first: no restart loop.
# Not at shutdown: the radio's inittab runs "rcS stop" at shutdown, and rcS then runs launch.sh (so this script)
# again. This script therefore does nothing when started more than 120 s after power-on (launch.sh runs at about
# 10 s), it does nothing while the marker holds this boot's id (the restart it asked for is under way), and only
# one copy per boot gets past the card check (a lock in /tmp, never removed until power-off).
# The one-boot marker holds the boot id of the boot that wrote it; boot.sh ignores it in that same boot.
# If the plug-in did not get bound in the test boot, the translator cannot work: the listen test runs instead.
# The translator and the listen test use the same port, so only one of them runs per test.
# Options on the card: wcp-listen (the WCPTEST7 listen test instead of the translator), wcp-nokey, wcp-airplay.txt,
# wcp-ssh-key.pub (SSH for debugging, keys only), wcp-ssh-off, wcp-standby.txt (standby grace time in seconds).
# Standby (car switched off): the CarPlay session ends; Wi-Fi, SSH and Bluetooth stay on for the grace time (120 s),
# then go off until the radio wakes (if the 20 minutes are not over). See the "standby" part below.
# R, STEP, ROUNDS, TICK, WCP_STANDBY_GRACE and NOREBOOT are only used to test this script off the radio.
M=${R}/opt/wcp
B=$M/busybox
T=${R}/tmp/wcp
K=${R}/pss2/wcp/bind-next-boot
read U rest < ${R}/proc/uptime
[ "${U%%.*}" -lt 120 ] 2>/dev/null || exit 0
W=0
CARD=
while [ $W -lt 60 ]; do
    sleep ${STEP:-5}
    while read dev mp type opts rest; do
        case "$dev" in /dev/mmcblk*)
            { [ -f "${R}$mp/wcp-test" ] || [ -f "${R}$mp/wcp-test.armed" ]; } && { CARD=$mp; CARDOPTS=$opts; } ;;
        esac
    done < ${R}/proc/mounts
    [ -n "$CARD" ] && break
    W=$((W+1))
done
[ -n "$CARD" ] || exit 0
# The marker was written in this very boot: the restart is under way (shutdown run of launch.sh). Touch nothing.
ID=$(cat ${R}/proc/sys/kernel/random/boot_id 2>/dev/null)
[ -n "$ID" ] && [ "$(cat $K 2>/dev/null)" = "$ID" ] && exit 0
mkdir -p $T && mkdir $T/run.lock 2>/dev/null || exit 0
C=${R}$CARD
mount -o remount,rw "$CARD" 2>/dev/null
L=$C/wcp-result.txt
say() { echo "$*" >> "$L"; sync; }
TESTBOOT=; [ -f $T/marker-consumed ] && TESTBOOT=1

if [ -f "$C/wcp-test" ] && [ -z "$TESTBOOT" ]; then
    # ---- boot 1: arm the test boot, then restart. Disarm the trigger first.
    mv "$C/wcp-test" "$C/wcp-test.armed" || exit 1
    sync
    [ -f "$C/wcp-test" ] && exit 1
    : > "$L"
    say "== wcp test 8, boot 1 (arming)"
    say "$(cat ${R}/proc/uptime) card $CARD"
    [ -n "$ID" ] && mkdir -p ${R}/pss2/wcp && echo "$ID" > $K && sync
    if [ -n "$ID" ] && [ "$(cat $K 2>/dev/null)" = "$ID" ]; then
        say "one-boot marker written; restarting the radio now. The test runs in the next boot."
        [ -n "$NOREBOOT" ] && exit 0
        sync; sleep 2
        reboot 2>/dev/null || /sbin/reboot
        sleep 30
        say "the radio did not restart: please switch it off and on (the test then runs once)"
    else
        rm -f $K; sync
        say "could not write the one-boot marker $K (boot id: '$ID'): nothing more happens (no restart)"
    fi
    exit 0
fi
if [ -z "$TESTBOOT" ]; then
    # wcp-test.armed, but this is not the test boot: never re-arm (that could loop), just report
    mv "$C/wcp-test.armed" "$C/wcp-test.failed"
    sync
    say "== wcp test 8: wcp-test.armed found, but this boot did not start the plug-in (no marker consumed)."
    say "renamed to wcp-test.failed; nothing was loaded. boot log: $(cat $T/boot.log 2>&1)"
    exit 0
fi
# ---- boot 2: the test boot
TRIG=$C/wcp-test.armed; [ -f "$TRIG" ] || TRIG=$C/wcp-test
# The first line of the trigger file may set the Wi-Fi password (8 to 63 characters). Otherwise a random one: 12
# letters and digits from /dev/urandom (our busybox's tr and head), written to the card (wcp-wifi-password.txt and
# wcp-result.txt). Never a fixed one (it would be public). If none can be made, the access point is not started.
PASS=
read PASS < "$TRIG"
PASS=${PASS%"$(printf '\r')"}
PASSFROM="the first line of the trigger file"
if [ ${#PASS} -lt 8 ] || [ ${#PASS} -gt 63 ]; then
    PASS=$($B tr -dc 'A-Za-z0-9' < ${R}/dev/urandom 2>/dev/null | $B head -c 12 2>/dev/null)
    case "$PASS" in *[!A-Za-z0-9]*) PASS= ;; esac
    [ ${#PASS} = 12 ] || PASS=
    PASSFROM="made at random for this test"
    [ -n "$PASS" ] && { echo "$PASS" > "$C/wcp-wifi-password.txt"; sync; }
fi
# Disarm BEFORE loading anything, so a crash cannot repeat at the next start.
mv "$TRIG" "$C/wcp-test.used" || exit 1
sync
[ -f "$TRIG" ] && exit 1
MODE=translator; [ -f "$C/wcp-listen" ] && MODE=listen
# The translator needs the dual-mode plug-in in place of the stock one (bound by boot.sh this boot).
BOUND=no; $B grep -q WCPDEV-WRAPPER-1 ${R}/opt/lib/libCarPlayPlatformDevice.so 2>/dev/null && BOUND=yes
WHY=
[ $MODE = translator ] && [ $BOUND = no ] && { MODE=listen; WHY="the plug-in is not in place (see wcp-boot.txt), so the listen test runs instead"; }
usb() {
    for d in ${R}/sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] && say "usb $(cat $d/idVendor):$(cat $d/idProduct)"
    done
}
# Copies the RAM logs to the card (also while the test runs, in case the radio is switched off).
# Log files on the card (docs/WCPTEST8-STEPS.md):
#   wcp-result.txt     this script: steps, versions, USB, network, final copies of everything
#   wcp-boot.txt       boot.sh: marker, wcpbind result and status         (from /tmp/wcp/boot.log)
#   wcp-bind.txt       wcpbind's own log                                   (from /tmp/wcp/wcpbind.log)
#   wcp-plugin.txt     the dual-mode plug-in inside carplayd               (from /tmp/wcp/devplugin.log)
#   wcp-pairing.txt    wcpd: Bluetooth, iAP2, Wi-Fi handover, translator   (from /tmp/wcp/wcpd.log)
#   wcp-translate.txt  translator: requests, streams, packet log            (from /tmp/wcp/translate.log)
#   wcp-vmf.txt        translator's radio side: every VMF message (written by wcpd itself, 1 MiB + .1)
#   wcp-wifi.txt       hostapd                                              (from /tmp/wcp/hostapd.log)
#   wcp-listen.txt     only with wcp-listen: the listen test                (from /tmp/wcp/probe.log)
#   wcp-power.txt      the standby watcher: every power mode message        (from /tmp/wcp/power.log)
#   wcp-ssh.txt        only with SSH: Dropbear's log                        (from /tmp/wcp/ssh.log)
#   wcp-load.txt       the radio's load every 10 s, the whole test, also without a dongle (from /tmp/wcp/load.log)
copylogs() {
    for p in boot:boot bind:wcpbind plugin:devplugin pairing:wcpd translate:translate wifi:hostapd listen:probe power:power ssh:ssh load:load; do
        [ -f "$T/${p#*:}.log" ] && cat "$T/${p#*:}.log" > "$C/wcp-${p%%:*}.txt" 2>/dev/null
    done
    sync
}
: > "$L"
say "== wcp test 8, boot 2 (test), mode $MODE, plug-in in place: $BOUND"
[ -n "$WHY" ] && say "$WHY"
if [ -n "$PASS" ]; then
    say "Wi-Fi RCD330-TEST password: $PASS ($PASSFROM)"
else
    say "no Wi-Fi password could be made (random source or tools missing): the access point is not started"
fi
# ---- load log (docs/WCPFULL-STEPS.md "Load log"): the radio's CPU, memory and busiest processes every 10 s, for
# the whole test, with or without the dongle (wcpd --load-log: reads /proc itself, no child processes; writes only
# to /tmp/wcp/load.log, which copylogs puts on the card as wcp-load.txt). Stopped with TERM at the end (summary).
rm -f $T/load.log
$M/wcpd --load-log $T/load.log > /dev/null 2>&1 &
LOADLOG=$!
say "== load log started (pid $LOADLOG), every 10 s, on the card as wcp-load.txt"
stop_load() {
    [ -n "$LOADLOG" ] || return 0
    kill $LOADLOG 2>/dev/null
    n=0
    while kill -0 $LOADLOG 2>/dev/null && [ $n -lt 5 ]; do sleep 1; n=$((n+1)); done
    if kill -0 $LOADLOG 2>/dev/null; then
        kill -9 $LOADLOG 2>/dev/null; say "load log did not stop within 5 s: killed (no summary)"
    else
        say "load log stopped (summary at the end of wcp-load.txt)"
    fi
    wait $LOADLOG 2>/dev/null
    LOADLOG=
}
say "$(cat ${R}/proc/version)"
say "$(cat ${R}/opt/stdplus.ini 2>/dev/null)"
say "== space"; say "$($B df 2>&1)"; say "$(cat ${R}/proc/mounts)"
say "== i2c"; say "$(ls -l ${R}/dev/i2c* 2>&1)"
say "== plug-in"; say "$(cat $T/boot.log 2>&1)"; say "$($M/plugin/wcpbind status 2>&1)"
say "network: $(ls ${R}/sys/class/net)"
mkdir -p $T ${R}/tmp/run/wcp
copylogs

say "== CarPlay software actually running"
say "$($B ls -la ${R}/carplay ${R}/carplay/bin ${R}/carplay/libs 2>&1)"
for p in $($B pidof carplayd carplay_App iap2d 2>/dev/null); do
    say "pid $p: $($B readlink ${R}/proc/$p/exe)"
    for f in $($B grep -oE '/[^ ]*(AirPlay|CarPlay)[^ ]*\.so' ${R}/proc/$p/maps 2>/dev/null | $B sort -u); do
        say "  $f $($B md5sum $f | $B cut -d' ' -f1) pair-verify:$($B grep -c pair-verify $f) HomeKit:$($B grep -c HomeKit $f)"
    done
    say "  plug-in mapped: $($B grep -c 'libCarPlayPlatformDevice\|wcpdev' ${R}/proc/$p/maps 2>/dev/null) $($B grep -o '/[^ ]*CarPlayPlatformDevice[^ ]*' ${R}/proc/$p/maps 2>/dev/null | $B sort -u)"
done
for f in ${R}/opt/lib/libAirPlay.so ${R}/carplay/libs/libAirPlay.so; do
    [ -f $f ] && say "$f $($B md5sum $f | $B cut -d' ' -f1) pair-verify:$($B grep -c pair-verify $f)"
done
say "== Apple chip"
$M/wcpd --mfi-test >> "$L" 2>&1
say "  exit $?"

say "== usb devices before"; usb
for d in ${R}/sys/bus/usb/devices/*; do
    if [ -f "$d/idVendor" ] && [ "$(cat $d/idVendor):$(cat $d/idProduct)" = "0bda:1a2b" ]; then
        say "== dongle is in CD mode, ejecting"
        out=$($M/wcp-eject "$d" 2>&1); say "  eject $? $out"
        sleep ${STEP:-10}
    fi
done
for m in arc4 hmac sha256_generic ccm cfg80211 bluetooth rfcomm btusb 8821cu; do
    say "loading $m"
    out=$(insmod "$M/$m.ko" 2>&1); say "  result $? $out"
    sleep ${STEP:-2}
done
n=0
while { [ ! -e ${R}/sys/class/net/wlan0 ] || [ ! -e ${R}/sys/class/bluetooth/hci0 ]; } && [ $n -lt 15 ]; do
    sleep ${STEP:-2}; n=$((n+1))
done
say "== usb devices after"; usb
say "== network"; say "$(ls ${R}/sys/class/net)"
say "== bluetooth"; say "$(ls ${R}/sys/class/bluetooth 2>&1)"

CR=$(printf '\r')
# ---- SSH for the debugging rounds (docs/WCPTEST8-STEPS.md "SSH"): our own Dropbear (scripts/build-all.sh stage
# dropbear), only while this test runs, only on the access point's address, root, keys only (password login is not
# compiled in). Keys: wcp-ssh-key.pub on the card, checked line by line, copied to /pss2/wcp/ssh/authorized_keys
# for this test (no file on the card = no SSH, old keys removed). The host key is made once on the radio and kept
# there. wcp-ssh-off on the card turns SSH off (also mid-test, within 30 s). Log: wcp-ssh.txt.
SSHD=$M/dropbearmulti
SK=${R}/pss2/wcp/ssh
SSH=
SSHWANT=
key_check() { # one line of wcp-ssh-key.pub: prints why it is refused (nothing = accepted)
    [ ${#1} -le 1600 ] || { echo "longer than 1600 characters"; return; }
    case "$1" in *[!A-Za-z0-9+/=@._:\ -]*) echo "characters other than letters, digits, + / = @ . _ : - and spaces (no options before the key)"; return ;; esac
    set -f; set -- $1; set +f
    [ $# -ge 2 ] || { echo "not 'TYPE KEY [COMMENT]'"; return; }
    case "$1" in
        ssh-ed25519) p=AAAAC3NzaC1lZDI1NTE5; lo=68; hi=68 ;;
        ecdsa-sha2-nistp256) p=AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAy; lo=140; hi=140 ;;
        ecdsa-sha2-nistp384) p=AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAz; lo=184; hi=184 ;;
        ecdsa-sha2-nistp521) p=AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1; lo=232; hi=232 ;;
        ssh-rsa) p=AAAAB3NzaC1y; lo=372; hi=1396 ;;   # RSA 2048 to 8192 bits
        *) echo "type '$1' not accepted (only ssh-ed25519, ecdsa-sha2-nistp256/384/521, ssh-rsa; no options before the type)"; return ;;
    esac
    case "$2" in *[!A-Za-z0-9+/=]*) echo "the key is not base64"; return ;; esac
    case "$2" in "$p"*) ;; *) echo "the key does not belong to type $1"; return ;; esac
    { [ ${#2} -ge $lo ] && [ ${#2} -le $hi ]; } || { echo "wrong key length for $1 (${#2} characters)"; return; }
    shift 2
    c="$*"; [ ${#c} -le 200 ] || echo "comment longer than 200 characters"
}
ssh_keys() { # authorized_keys for this test from the card; sets SSHWANT
    SSHWANT=
    if [ -f "$C/wcp-ssh-off" ]; then say "== SSH: off (wcp-ssh-off on the card)"; return; fi
    if [ ! -f "$C/wcp-ssh-key.pub" ]; then
        rm -f $SK/authorized_keys; say "== SSH: no wcp-ssh-key.pub on the card, SSH stays off"; return
    fi
    [ -x $SSHD ] || { say "== SSH: $SSHD missing, SSH stays off"; return; }
    set -- $($B ls -ln "$C/wcp-ssh-key.pub" 2>/dev/null)
    case "$5" in ''|*[!0-9]*) say "== SSH: cannot read wcp-ssh-key.pub"; return ;; esac
    [ "$5" -le 16384 ] || { say "== SSH: wcp-ssh-key.pub is larger than 16 KB, SSH stays off"; return; }
    mkdir -p $SK && chmod 700 $SK || { say "== SSH: cannot make $SK"; return; }
    rm -f $SK/authorized_keys.new; : > $SK/authorized_keys.new && chmod 600 $SK/authorized_keys.new || { say "== SSH: cannot write in $SK"; return; }
    say "== SSH: keys from wcp-ssh-key.pub"
    ln=0; ok=0
    while IFS= read -r l || [ -n "$l" ]; do
        ln=$((ln+1)); [ $ln -le 64 ] || { say "  more than 64 lines: the rest is ignored"; break; }
        l=${l%"$CR"}
        case "$l" in ''|'#'*) continue ;; esac
        why=$(key_check "$l")
        if [ -n "$why" ]; then say "  line $ln refused: $why"; continue; fi
        [ $ok -lt 8 ] || { say "  line $ln ignored: at most 8 keys"; continue; }
        echo "$l" >> $SK/authorized_keys.new; ok=$((ok+1))
        set -f; set -- $l; set +f; say "  line $ln accepted: $1 key, ${#2} characters"
    done < "$C/wcp-ssh-key.pub"
    if [ $ok = 0 ]; then
        rm -f $SK/authorized_keys.new $SK/authorized_keys; say "  no usable key: SSH stays off"; return
    fi
    mv $SK/authorized_keys.new $SK/authorized_keys && sync || { say "  cannot install the keys: SSH stays off"; return; }
    if [ ! -s $SK/host_ed25519 ]; then
        rm -f $SK/host_ed25519
        $SSHD dropbearkey -t ed25519 -f $SK/host_ed25519 > /dev/null 2>&1 && chmod 600 $SK/host_ed25519 && sync
        [ -s $SK/host_ed25519 ] || { say "  the host key could not be made: SSH stays off"; return; }
        say "  host key made (kept in $SK for later tests)"
    fi
    say "  radio's host key (compare when ssh asks):"
    $SSHD dropbearkey -y -f $SK/host_ed25519 2>&1 | while IFS= read -r h; do case "$h" in ssh-*|Fingerprint*) say "    $h" ;; esac; done
    # dropbear checks that these are not writable by others (for -D it stops at $SK, our patch); logged for a failed login
    say "  $($B ls -ldn ${R}/pss2 ${R}/pss2/wcp $SK $SK/authorized_keys 2>&1 | while read m x u g rest; do printf '%s %s:%s %s; ' $m $u $g "${rest##* }"; done)"
    say "  $ok key(s); SSH starts with the access point"
    SSHWANT=1
}
ssh_start() {
    [ -n "$SSHWANT" ] && [ -z "$SSH" ] && [ -n "$DHCP" ] || return 0
    if [ -f "$C/wcp-ssh-off" ]; then SSHWANT=; say "SSH: wcp-ssh-off on the card, not started"; return 0; fi
    $SSHD dropbear -F -E -j -k -T 3 -p 192.168.43.1:22 -r $SK/host_ed25519 -D $SK -P $T/dropbear.pid >> $T/ssh.log 2>&1 &
    SSH=$!
    say "SSH: listening on 192.168.43.1:22 (root, keys only, pid $SSH): ssh root@192.168.43.1"
}
children() { # pids whose parent is one of $*
    for s in ${R}/proc/[0-9]*/stat; do
        [ -r "$s" ] || continue; read p c st pp rest 2>/dev/null < $s || continue
        for q in "$@"; do [ "$pp" = "$q" ] && echo $p; done
    done
}
ssh_stop() { # the listener, every connection it took, and what those started
    [ -n "$SSH" ] || return 0
    k1=$(children $SSH); k2=; [ -n "$k1" ] && k2=$(children $k1)
    kill $SSH $k1 $k2 2>/dev/null
    n=0; while kill -0 $SSH 2>/dev/null && [ $n -lt 5 ]; do sleep 1; n=$((n+1)); done
    kill -9 $SSH $k1 $k2 2>/dev/null
    wait $SSH 2>/dev/null
    say "SSH: stopped ($1)$([ -n "$k1" ] && echo "; connections ended:" $k1)"
    SSH=
}

# ---- Wi-Fi access point
CHANNEL=
APMODE=
start_ap() { # $1 = hw_mode, $2 = channel
    {
        echo interface=wlan0
        echo driver=nl80211
        echo ssid=RCD330-TEST
        echo hw_mode=$1
        echo channel=$2
        echo ieee80211n=1
        echo wmm_enabled=1
        echo wpa=2
        echo wpa_key_mgmt=WPA-PSK
        echo rsn_pairwise=CCMP
        echo "wpa_passphrase=$PASS"
    } > $T/hostapd.conf
    $M/hostapd $T/hostapd.conf > $T/hostapd.log 2>&1 &
    AP=$!
    n=0
    while [ $n -lt 15 ] && kill -0 $AP 2>/dev/null; do
        case "$(cat $T/hostapd.log)" in
            *AP-ENABLED*) say "access point up: mode $1 channel $2"; CHANNEL=$2; APMODE=$1; return 0 ;;
        esac
        sleep 1; n=$((n+1))
    done
    kill $AP 2>/dev/null
    wait $AP 2>/dev/null
    AP=
    say "access point failed: mode $1 channel $2"
    cat $T/hostapd.log >> "$L"
    return 1
}
ap_addr() { # the access point's address and the phone's address server
    $B ifconfig wlan0 192.168.43.1 netmask 255.255.255.0 up
    # So mDNS announcements can go out as multicast (the kernel has no multicast routing of its own).
    $B route add -net 224.0.0.0 netmask 240.0.0.0 dev wlan0 2>/dev/null
    {
        echo start 192.168.43.10
        echo end 192.168.43.50
        echo interface wlan0
        echo option subnet 255.255.255.0
        echo lease_file $T/leases
        echo pidfile $T/udhcpd.pid
    } > $T/udhcpd.conf
    : > $T/leases
    $B udhcpd -f $T/udhcpd.conf >> $T/udhcpd.log 2>&1 &
    DHCP=$!
}
ap_down() {
    [ -n "$DHCP$AP" ] || return 0
    kill $DHCP $AP 2>/dev/null; wait $DHCP $AP 2>/dev/null
    $B ifconfig wlan0 down
    DHCP=; AP=
}

# ---- Bluetooth and the translator (or the listen test): wcpd
start_wcpd() {
    $M/wcpd ${R}/tmp/run/wcp/ap.env >> $T/wcpd.log 2>&1 &
    BT=$!
}
# wcpd ends a running wireless session cleanly on TERM (TEARDOWN to carplayd, then the end messages to the HMI) and
# exits; up to 12 s, then it is killed.
stop_wcpd() {
    [ -n "$BT" ] || return 0
    kill $BT 2>/dev/null
    n=0
    while kill -0 $BT 2>/dev/null && [ $n -lt 12 ]; do sleep 1; n=$((n+1)); done
    if kill -0 $BT 2>/dev/null; then
        kill -9 $BT 2>/dev/null; say "wcpd did not stop within 12 s: killed"
    else
        say "wcpd stopped after about $n s"
    fi
    wait $BT 2>/dev/null
    BT=
    rm -f ${R}/tmp/wcp/wireless-session
}
hci_down() { # Bluetooth off (the adapter stays off until wcpd's next start)
    [ -e ${R}/sys/class/bluetooth/hci0 ] || return 0
    say "  bluetooth: $($M/wcpd --hci-down hci0 2>&1)"
}

DHCP=
AP=
if [ -z "$PASS" ]; then
    say "== no Wi-Fi password, access point skipped"
elif [ -e ${R}/sys/class/net/wlan0 ]; then
    say "== access point"
    if start_ap a 36 || start_ap g 6; then
        ap_addr
    fi
else
    say "== no wlan0, access point skipped"
fi
if [ -n "$DHCP" ]; then
    ssh_keys; ssh_start
elif [ -f "$C/wcp-ssh-key.pub" ]; then
    say "== SSH: needs the access point, which is not up: no SSH"
fi

# ---- standby (docs/WCPTEST8-STEPS.md "When the car is switched off"): a watcher (wcpd --power-watch, its own
# wcp-vmf on VMF group 12) keeps $T/power: "state=standby" when the radio's power manager reports standby (car
# off), "state=awake" otherwise. wcpd (translator) ends a running CarPlay session at once and starts none while in
# standby. This script keeps Wi-Fi, SSH and Bluetooth up for the grace time (WCP_STANDBY_GRACE, default 120 s, or
# the first line of wcp-standby.txt on the card: 0 to 3600), so the iPhone can come back if the car is switched on
# again; after it, all three go off; if the radio wakes later within the test's 20 minutes, they come back.
# Whether Linux keeps running in standby at all (or the radio's VIP cuts the power) is unknown: car only.
GRACE=${WCP_STANDBY_GRACE:-120}
if [ -f "$C/wcp-standby.txt" ]; then
    g=; read g < "$C/wcp-standby.txt"; g=${g%"$CR"}
    case "$g" in ''|*[!0-9]*) say "wcp-standby.txt: '$g' is not a number of seconds; grace stays $GRACE s" ;;
        *) if [ ${#g} -le 4 ] && [ "$g" -le 3600 ]; then GRACE=$g; else say "wcp-standby.txt: $g is more than 3600; grace stays $GRACE s"; fi ;;
    esac
fi
PW=
PSTATE=awake
SBFOR=0
DOWN=
power_tick() { # $1 = seconds since the last call
    [ -n "$PW" ] || return 0
    st=
    [ -f $T/power ] && while IFS='=' read k v; do [ "$k" = state ] && st=$v; done < $T/power
    if [ "$st" = standby ] && [ $PSTATE = awake ]; then
        PSTATE=standby; SBFOR=0
        say "== $(cat ${R}/proc/uptime) standby: the radio went to standby (car switched off?). A wireless CarPlay session ends; Wi-Fi, SSH and Bluetooth stay on for $GRACE s"
        copylogs
    elif [ "$st" = awake ] && [ $PSTATE = standby ]; then
        PSTATE=awake
        if [ -n "$DOWN" ]; then
            say "== $(cat ${R}/proc/uptime) awake again after about $SBFOR s: Wi-Fi, SSH and Bluetooth come back"
            DOWN=
            if [ -n "$APMODE" ] && [ -e ${R}/sys/class/net/wlan0 ]; then
                start_ap $APMODE $CHANNEL && ap_addr && ssh_start
            fi
            if [ -n "$WANTBT" ] && [ -e ${R}/sys/class/bluetooth/hci0 ]; then
                $M/rtk-btfw hci0 $M/rtl8821c_fw.bin $M/rtl8821c_config.bin >> "$L" 2>&1
                start_wcpd; say "wcpd started again (pid $BT)"
            fi
        else
            say "== $(cat ${R}/proc/uptime) awake again after about $SBFOR s (within the grace time): nothing was switched off"
        fi
        copylogs
    elif [ $PSTATE = standby ] && [ -z "$DOWN" ]; then
        SBFOR=$((SBFOR+$1))
        if [ $SBFOR -ge $GRACE ]; then
            say "== $(cat ${R}/proc/uptime) still in standby after $GRACE s: Wi-Fi access point, SSH and Bluetooth off"
            DOWN=1
            ssh_stop "standby"
            stop_wcpd
            hci_down
            [ -n "$AP" ] && { say "== Wi-Fi log until now"; cat $T/hostapd.log >> "$L" 2>/dev/null; }
            ap_down
            copylogs
        fi
    elif [ $PSTATE = standby ]; then
        SBFOR=$((SBFOR+$1))
    fi
}

BT=
WANTBT=
if [ -z "$PASS" ]; then
    say "== no Wi-Fi password, pairing skipped"
elif [ -e ${R}/sys/class/bluetooth/hci0 ]; then
    say "== Bluetooth firmware"
    $M/rtk-btfw hci0 $M/rtl8821c_fw.bin $M/rtl8821c_config.bin >> "$L" 2>&1
    say "  exit $?"
    mkdir -p ${R}/pss2/wcp
    say "== AirPlay profile"
    if [ -f "$C/wcp-airplay.txt" ]; then
        say "wcp-airplay.txt is on the card; wcpd reads it (the log names the profile)"
    else
        say "no wcp-airplay.txt on the card: default (carplay)"
    fi
    {
        echo WCP_HCI=hci0
        echo "WCP_NAME=RCD330 AIR"
        echo WCP_IFACE=wlan0
        echo WCP_SSID=RCD330-TEST
        echo "WCP_PSK=$PASS"
        echo WCP_CHANNEL=${CHANNEL:-36}
        echo WCP_HOOK_WAIT=1
        echo WCP_DISCOVERABLE_SECS=600
        if [ $MODE = listen ]; then
            echo WCP_PROBE=1
            echo WCP_PROBE_LOG=$T/probe.log
            # An empty file named wcp-nokey on the card leaves the car's pairing key out (older-security check).
            [ -f "$C/wcp-nokey" ] && echo WCP_PROBE_KEY=0
        else
            # The translator (docs/translator-design.md): iPhone over Wi-Fi <-> the radio's own CarPlay, which it
            # starts with VMF messages through wcp-vmf (§7a). Its VMF log goes straight to the card.
            echo WCP_TRANSLATE=1
            echo WCP_TRANSLATE_LOG=$T/translate.log
            echo WCP_RADIO_HOOK=vmf
            echo WCP_VMF_HELPER=$M/wcp-vmf
            echo "WCP_CARD_DIR=$C"
            # standby: the session ends, none starts until the radio wakes (the watcher below writes the file)
            echo WCP_POWER_FILE=$T/power
        fi
        # wcp-airplay.txt on the card picks what is advertised (carplay, carplay-hk, carplay-old, appletv;
        # default carplay). Only wcpd reads it: at most 4 KiB, every value checked, unknown -> default.
        [ -f "$C/wcp-airplay.txt" ] && echo "WCP_AIRPLAY_FILE=$C/wcp-airplay.txt"
    } > ${R}/tmp/run/wcp/ap.env
    : > $T/wcpd.log
    WANTBT=1
    start_wcpd
else
    say "== no hci0, pairing skipped"
fi

# The test runs its full time also without the dongle (nothing to pair then): the load log measures the radio as it
# is used (FM, USB music, cable CarPlay).
DONGLE=; [ -n "$BT$DHCP" ] && DONGLE=1
if [ -n "$DONGLE" ]; then
    if [ -x $M/wcp-vmf ]; then
        $M/wcpd --power-watch $T/power $M/wcp-vmf > $T/power.log 2>&1 &
        PW=$!
        say "== standby watcher started (pid $PW); grace time $GRACE s"
    else
        say "== no wcp-vmf: standby cannot be seen in this test"
    fi
    say "pair your iPhone with RCD330 AIR now; this test runs for $(( ${ROUNDS:-40} * ${STEP:-30} / 60 )) minutes"
    TICK=${TICK:-2}
else
    say "== no Wi-Fi access point and no Bluetooth (no dongle?): nothing to pair. The test still runs $(( ${ROUNDS:-40} * ${STEP:-30} / 60 )) minutes for the load log: use the radio as usual (FM, USB music, cable CarPlay)"
    # nothing to watch between the copies: one sleep per round (fewer processes started while the load is measured)
    TICK=${TICK:-${STEP:-30}}
fi
n=0
while [ $n -lt ${ROUNDS:-40} ]; do
    s=0
    while [ $s -lt ${STEP:-30} ]; do
        sleep $TICK; s=$((s+TICK))
        power_tick $TICK
    done
    [ -f "$C/wcp-ssh-off" ] && ssh_stop "wcp-ssh-off on the card" && SSHWANT=
    copylogs
    # /tmp is a 5 MB RAM disk shared with the radio's own programs: stop early if it runs low
    free=$($B df /tmp 2>/dev/null | { read h; read fs tot used avail rest; echo "${avail:-0}"; })
    case "$free" in ''|*[!0-9]*) free=0 ;; esac
    if [ "$free" -lt 1024 ]; then
        say "== /tmp has only ${free} KiB free: stopping the test early"
        break
    fi
    n=$((n+1))
done
say "== $(cat ${R}/proc/uptime) end of the test"
if [ -n "$DONGLE" ]; then
    ssh_stop "end of the test"
    stop_wcpd
    hci_down
    if [ -n "$PW" ]; then
        kill $PW 2>/dev/null; sleep 1; kill -9 $PW 2>/dev/null; wait $PW 2>/dev/null
        say "standby watcher stopped (last state: $PSTATE)"
    fi
    rm -f ${R}/tmp/wcp/wireless-session
fi
stop_load
copylogs
if [ -n "$DONGLE" ]; then
    say "== pairing log"; cat $T/wcpd.log >> "$L" 2>/dev/null
    say "== address log"; cat $T/udhcpd.log >> "$L" 2>/dev/null
    ap_down
    rm -f $T/translate.log $T/probe.log $T/wcpd.log
fi
say "== plug-in log at the end"; cat $T/devplugin.log >> "$L" 2>/dev/null
say "== kernel log"; dmesg >> "$L"
say "== DONE"
sync
case ",$CARDOPTS," in *,ro,*) mount -o remount,ro "$CARD" 2>/dev/null ;; esac
exit 0
