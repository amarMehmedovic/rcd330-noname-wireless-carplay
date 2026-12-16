#!/bin/sh
# EMULATOR ONLY (guest side). Started from launch.sh in the phase 3 test layer (see emu3.sh).
# Runs carplayd + cpclient in passes, each with a chosen device plug-in, and reports what happens:
#   pass A: stock plug-in, create only     pass B: stand-in, create only
#   pass C: stand-in, create + start
#   pass D: stand-in, create + start, then apclient (a wired-iPhone stand-in) against 127.0.0.1:5000,
#           with the aptrace oracle preloaded into carplayd and the screenshim stand-in for the screen
#           plug-in (default; /opt/phase3/passes, see emu3.sh). Step 3b: cpclient grants the screen like
#           carplay_App and runs resource/UI actions; network-change events on lo (N3).
# Note: in the emulator /usr/bin/cp is not cp (the firmware ships lsusb under that name): use $B cp.
B=/opt/dbg/busybox
IF=$(cat /opt/phase3/ifname 2>/dev/null || echo lo)
export LD_LIBRARY_PATH=/opt/lib:$LD_LIBRARY_PATH
PLUG=/opt/lib/libCarPlayPlatformDevice.so
if [ "$(cat /opt/phase3/passes 2>/dev/null)" = M ]; then   # manual pass: start as soon as the hmi runs
    i=0; while [ $i -lt 60 ] && ! $B pidof hmi >/dev/null; do sleep 1; i=$((i+1)); done; sleep 10
else
    sleep ${P3_DELAY:-40}
fi

pass() {   # name plugin-file cpclient-args...
    name=$1; plug=$2; shift 2
    echo "P3 ===== pass $name: plug-in $plug, cpclient $*"
    $B killall -9 carplayd 2>/dev/null; sleep 1
    $B cp "$plug" "$PLUG"
    rm -f /tmp/devshim.log
    cd /opt
    # locktrace names the code behind glibc's mutex assertion (keeps the emulator's own preload)
    LD_PRELOAD="$LD_PRELOAD /opt/phase3/liblocktrace.so" _=/opt/carplayd ./carplayd
    sleep 8
    echo "P3 pass $name carplayd: $($B pidof carplayd)"
    /opt/phase3/cpclient "$@" 2>&1 | $B sed "s/^/P3 $name cpclient: /" &
    i=0
    while [ $i -lt ${P3_WATCH:-3} ]; do
        sleep 10; i=$((i+1))
        echo "P3 pass $name t+${i}0s"
        $B netstat -lntup 2>/dev/null | $B grep LISTEN | $B grep -v 5432
        for p in $($B pidof carplayd); do echo "P3 pass $name pid $p: $($B grep -E '^(State|Threads)' /proc/$p/status | $B tr '\n' ' ')"; done
    done
    $B killall cpclient 2>/dev/null
    [ -f /tmp/devshim.log ] && { echo "P3 pass $name devshim log:"; $B cat /tmp/devshim.log; }
}

passd() {   # stand-in plug-in + cpclient start, then apclient twice (full run, then variants)
    echo "P3 ===== pass D: plug-in devshim, cpclient start, apclient"
    $B killall -9 carplayd 2>/dev/null; sleep 1
    $B cp /opt/phase3/devshim.so "$PLUG"
    # the stock screen plug-in needs the VPU firmware the emulator lacks (run 8); use the logging stand-in
    [ "${P3_STOCK_SCREEN:-0}" = 1 ] || $B cp /opt/phase3/screenshim.so /opt/lib/libCarPlayPlatformScreen.so
    rm -f /tmp/devshim.log
    cd /opt
    LD_PRELOAD="$LD_PRELOAD /opt/phase3/liblocktrace.so /opt/phase3/libaptrace.so" _=/opt/carplayd ./carplayd
    sleep 5
    echo "P3 pass D carplayd: $($B pidof carplayd)"
    # step 3b: answer the phone's screen requests like carplay_App (first: not now + CarPlayAvailableResource
    # 1 s later; later ones: grant at once), grant audio, and at fixed times after session 1 started
    # (notification 4) ask for the UI and move the screen and main audio back and forth (changeModes)
    /opt/phase3/cpclient -t 400 -P ${P3_POLICY:-di} -A 1 ${P3_ACTIONS:--x 1:8:applaunch -x 1:12:take-screen \
        -x 1:18:untake-screen -x 1:22:borrow-audio -x 1:26:unborrow-audio} "$IF" 2>&1 | $B sed "s/^/P3 D cpclient: /" &
    i=0
    while [ $i -lt 40 ] && ! $B netstat -lnt 2>/dev/null | $B grep -q ':5000 '; do sleep 1; i=$((i+1)); done
    echo "P3 pass D: port 5000 listening after ${i}s"
    $B netstat -lntup 2>/dev/null | $B grep -v 5432
    echo "P3 SHOT before-apclient"
    # N3: network-change events on lo while session 1 is in its silence phase (about 35 s after RECORD)
    ( sleep ${P3_NETCHG:-36}
      echo "P3 N3: adding alias lo:1 127.0.0.9"; $B ifconfig lo:1 127.0.0.9 netmask 255.0.0.0 up; sleep 3
      echo "P3 N3: removing alias lo:1"; $B ifconfig lo:1 down; sleep 2
      if $B ip link add p3d0 type dummy 2>/dev/null; then
          echo "P3 N3: dummy interface p3d0 up/down"; $B ip link set p3d0 up; sleep 2; $B ip link set p3d0 down; $B ip link del p3d0
      else echo "P3 N3: no dummy interface support (ip link add ... type dummy failed)"; fi
      echo "P3 N3: done" ) &
    # session 1: modesChanged gives screen AND main audio to the iPhone; picture 5 is sent with a wrong key;
    # the radio's changeModes is answered like an iPhone would
    /opt/phase3/apclient -L 1 -T ${P3_T:-30} -Q ${P3_Q:-20} -m 1,1 -W ${P3_WRONG:-5} -E
    echo "P3 pass D after apclient 1: carplayd $($B pidof carplayd)"
    $B netstat -lntup 2>/dev/null | $B grep -v 5432
    sleep 3
    /opt/phase3/apclient -L 2 -U -D -a -M -T 8 -Q 0
    echo "P3 pass D after apclient 2: carplayd $($B pidof carplayd)"
    $B killall cpclient 2>/dev/null
    sleep 4
    [ -f /tmp/devshim.log ] && { echo "P3 pass D devshim log:"; $B cat /tmp/devshim.log; }
}

st() {   # one status line: pids and the TCP 3722 connections (carplayd's IPC clients)
    echo "P3 E status $1: carplayd $($B pidof carplayd) carplay_App $($B pidof carplay_App) cpclient $($B pidof cpclient) hmi $($B pidof hmi) connect_mgr $($B pidof connect_mgr)"
    $B netstat -tn 2>/dev/null | $B grep -E ':(3722|5000) ' | $B sed 's/^/P3 E net: /'
}

passe() {   # step 3c: the stock carplay_App beside our stand-ins; VMF traffic on the console ("P3 E vmf:")
    echo "P3 ===== pass E: carplay_App + devshim, VMF spy, HMI messages injected"
    $B killall -9 carplayd 2>/dev/null; sleep 1
    $B cp /opt/phase3/devshim.so "$PLUG"
    [ "${P3_STOCK_SCREEN:-0}" = 1 ] || $B cp /opt/phase3/screenshim.so /opt/lib/libCarPlayPlatformScreen.so
    rm -f /tmp/devshim.log
    # groups: 129 HMI->carplay_App, 194/195 carplay_App->HMI, 130/141/200/201 connect_mgr<->HMI,
    # 114 (what the HMI's App-Connect page listens to)
    /opt/phase3/vmftool spy 129 194 195 130 141 200 201 114 2>&1 | $B sed 's/^/P3 E /' &
    sleep 2
    cd /opt
    LD_PRELOAD="$LD_PRELOAD /opt/phase3/liblocktrace.so /opt/phase3/libaptrace.so" _=/opt/carplayd ./carplayd
    sleep 5
    # stock start_carplay.sh starts it as ./carplay_App from /opt (its cd /carplay/bin fails)
    # run 13: once carplay_App hung before CarPlayCreate (its event thread missed the ACC_INFO wake-up);
    # restart it until carplayd sees its Create (devshim Init), at most 3 tries
    for try in 1 2 3; do
        ( LD_PRELOAD="$LD_PRELOAD /opt/phase3/libapplog.so" ./carplay_App 2>&1; echo "carplay_App exited: $?" ) | $B sed 's/^/P3 E app: /' &
        sleep 20
        $B grep -q Init /tmp/devshim.log 2>/dev/null && break
        echo "P3 E: carplay_App try $try: no CarPlayCreate after 20 s, restarting it"; $B killall -9 carplay_App; sleep 2
    done
    st E1; echo "P3 SHOT e1-app-started"
    sleep ${P3_IDLE:-40}; st E2; echo "P3 SHOT e2-idle (nothing injected yet)"
    # play the HMI (5614 ids, from carplay_App's HMI message switch, run 14/15): 129:14 "connected" (carplay_App
    # DISCONNECTED -> CONNECTED), then 129:20 "establish session" (-> CarPlayStart). 129:1 is ignored in
    # CONNECTED; 129:19 is the HMI's heartbeat. The HMI sends 129:15 itself when a session closes, and carplay_App
    # then calls CarPlayStop, so every new phone session needs 129:14 + 129:20 again.
    estab() {   # $1 = label
        echo "P3 E inject 129:14 HMI_CARPLAY_NOTIFY_CONNECTED ($1)"; /opt/phase3/vmftool send 129 14 | $B sed 's/^/P3 E /'
        sleep 6
        echo "P3 E inject 129:20 HMI_CARPLAY_REQ_ESTABLISH_CARPLAY ($1)"; /opt/phase3/vmftool send 129 20 | $B sed 's/^/P3 E /'
        i=0
        while [ $i -lt 30 ] && ! $B netstat -lnt 2>/dev/null | $B grep -q ':5000 '; do sleep 1; i=$((i+1)); done
        echo "P3 E: port 5000 listening after ${i}s ($1)"; st "$1"
    }
    # the owner reaches the CarPlay page with the App key (App-Connect page, waits for a phone). The VIP control
    # port may be held by the owner's desktop window, so press it in the guest (evdev code 4 = APP on PQ)
    appkey() {  # $1 = label
        echo "P3 E key APP ($1)"; $B ls -l /dev/event0 /dev/input/ 2>&1 | $B sed 's/^/P3 E dev: /'
        /opt/phase3/vmftool key 4 2>&1 | $B sed 's/^/P3 E /'
        sleep 8; st "app-$1"; echo "P3 SHOT k-app-$1"
    }
    # session A, from the FM page; screenshots in a burst around RECORD (the CarPlay page lasted < 1 s in run 15)
    estab A
    echo "P3 BURST a"
    # emulated cable plug while session A runs: the HMI says "connected" again
    ( sleep 20; echo "P3 E inject 129:14 during live session A (emulated plug event)"
      /opt/phase3/vmftool send 129 14 | $B sed 's/^/P3 E /'; sleep 5; st A-plug; echo "P3 SHOT e5-plug-during-session" ) &
    /opt/phase3/apclient -L 1 -T ${P3_T:-40} -Q 5 -m 1,1 -E
    sleep 5; st A-end; echo "P3 SHOT e6-after-session-A"
    # session B, started from whatever page the HMI shows now (App-Connect in run 15)
    estab B
    echo "P3 BURST b"
    /opt/phase3/apclient -L 2 -T 25 -Q 0 -m 1,1 -E
    sleep 5; st B-end; echo "P3 SHOT e7-after-session-B"
    # last, so it cannot disturb the sessions: the App key with no session, then once more
    if [ "${P3_APPKEY:-1}" = 1 ]; then appkey after-sessions-1; appkey after-sessions-2; fi
    sleep 3
    [ -f /tmp/devshim.log ] && { echo "P3 pass E devshim log:"; $B cat /tmp/devshim.log; }
}

passm() {   # manual step 3c: same start as pass E, then a shell on the console for the owner
    DP=$(cat /opt/phase3/devplug 2>/dev/null || echo devshim)
    [ "$DP" = wrap ] && [ ! -x /opt/wcp/plugin/wcpbind ] && { echo "P3 M: no /opt/wcp/plugin/wcpbind; using devshim"; DP=devshim; }
    echo "P3 ===== pass M: carplay_App + $DP, then manual commands (p3 help)"
    $B pkill -f clear-cache.sh 2>/dev/null   # the radio's cache cleaner only prints "free/awk: not found" here
    $B killall -9 carplayd 2>/dev/null; sleep 1
    if [ "$DP" = wrap ]; then
        # dual-mode plug-in (docs/design/dual-mode-plugin.md §8): the stock plug-in stays at its path; wcpbind binds the
        # wrapper over it before anything loads it. Log: /tmp/wcp/devplugin.log
        $B cp /opt/phase3/stock-device.so "$PLUG"
        mkdir -p /tmp/wcp
        # as boot.sh does on the radio: our own RAM disk there, before anything of ours is written to it (only when
        # the layer holds the package's compressed programs; the emulator's /bin/mount shim ignores /tmp mounts)
        [ -f /opt/wcp/programs.tar.xz ] && ! $B grep -q " /tmp/wcp tmpfs " /proc/mounts && [ -z "$(ls -A /tmp/wcp)" ] &&
            /bin/busybox mount -t tmpfs -o size=24m,mode=0755 wcp /tmp/wcp && echo "P3 M: RAM disk mounted at /tmp/wcp"
        echo "P3 M: /sys/bus/usb/devices: $($B ls /sys/bus/usb/devices 2>&1 | $B tr '\n' ' ')"
        echo "P3 M: /sys/class/net: $($B ls /sys/class/net | $B tr '\n' ' ')"
        /opt/wcp/plugin/wcpbind on 2>&1 | $B sed 's/^/P3 M wcpbind: /'
        /opt/wcp/plugin/wcpbind status 2>&1 | $B sed 's/^/P3 M wcpbind: /'
        # run V1: the bind gave EINVAL in the emulator. Emulator only: then copy instead (same files, same paths)
        if ! $B grep -q WCPDEV-WRAPPER "$PLUG"; then
            mkdir -p /tmp/wcp/stock; $B cp /opt/phase3/stock-device.so /tmp/wcp/stock/libCarPlayPlatformDevice.so
            $B cp /opt/wcp/plugin/wcpdev.so "$PLUG"
            echo "P3 M: wcpbind did not bind; wrapper installed by copy instead (emulator only)"
        fi
        INITLOG=/tmp/wcp/devplugin.log
    else
        $B cp /opt/phase3/devshim.so "$PLUG"
        INITLOG=/tmp/devshim.log
    fi
    echo "$DP" > /tmp/p3-devplug
    [ "${P3_STOCK_SCREEN:-0}" = 1 ] || $B cp /opt/phase3/screenshim.so /opt/lib/libCarPlayPlatformScreen.so
    rm -f /tmp/devshim.log
    /opt/phase3/vmftool spy 129 194 195 130 141 200 201 202 114 > /tmp/vmf.log 2>&1 &
    sleep 1
    cd /opt
    LD_PRELOAD="$LD_PRELOAD /opt/phase3/liblocktrace.so /opt/phase3/libaptrace.so" _=/opt/carplayd ./carplayd
    sleep 2
    for try in 1 2 3; do
        ( LD_PRELOAD="$LD_PRELOAD /opt/phase3/libapplog.so" ./carplay_App > /tmp/app.log 2>&1 ) &
        i=0; while [ $i -lt 20 ] && ! $B grep -q Init $INITLOG 2>/dev/null; do sleep 1; i=$((i+1)); done
        $B grep -q Init $INITLOG 2>/dev/null && break
        echo "P3 M: carplay_App try $try: no CarPlayCreate after 20 s, restarting it"; $B killall -9 carplay_App; sleep 2
    done
    [ "$DP" = wrap ] && { echo "P3 M plug-in log:"; $B cat /tmp/wcp/devplugin.log 2>&1 | $B tail -8; }
    echo "P3 M: carplayd $($B pidof carplayd) carplay_App $($B pidof carplay_App)"
    echo "P3 M: ready. Press Enter, then type:  p3 help"
}

{
echo "P3 ===== start (interface $IF)"
$B ifconfig lo up
$B syslogd -n -O /tmp/sys.log &
mkdir -p /tmp/var/run /var/run
$B pidof mdnsd >/dev/null || (cd /opt && ./mdnsd -debug > /dev/null 2>&1 &)
cd /opt
./iap2d &
sleep 3
echo "P3 iap2d: $($B pidof iap2d)  mfid: $($B pidof mfid)  mdnsd: $($B pidof mdnsd)"
$B ls -la /tmp/RPCSocket /tmp/MFISocket 2>&1
for p in ${P3_PASSES:-$(cat /opt/phase3/passes 2>/dev/null || echo D)}; do
    case $p in
    A) pass A /opt/phase3/stock-device.so -n -t 20 "$IF" ;;
    B) pass B /opt/phase3/devshim.so -n -t 20 "$IF" ;;
    C) pass C /opt/phase3/devshim.so -t 25 "$IF" ;;
    D) passd ;;
    E) passe ;;
    M) passm ;;
    esac
done
echo "P3 ===== syslog"; $B grep -viE "OptLog" /tmp/sys.log | $B tail -80
echo "P3 ===== END"
} > /dev/console 2>&1
