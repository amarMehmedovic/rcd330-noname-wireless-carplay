#!/bin/sh
# WCPTEST8/WCPFULL: wireless CarPlay test. Does nothing unless an SD card holds wcp-test (or, in the test boot that
# follows, wcp-test.armed). See docs/car/WCPFULL-STEPS.md.
#
# "Watch" build (16 Dec 2026). The car showed that the radio rarely starts from cold (Linux stays up in standby), so
# looking for the card only in the first 5 minutes after a start missed it. Now launch.sh's second line (L2) starts
# this script once per start, and it stays: a WATCHER that every 10 s reads /proc/mounts, with shell built-ins only
# (plus the radio's sleep), and looks for wcp-test or wcp-test.armed on an SD card (/dev/mmcblk*) only when a card
# appears or its mount line changes (W005; see the loop). It never writes to the card while it only watches, and it
# simply sleeps through standby. When it finds a trigger it runs this same script as "run.sh card <mount> <options>"
# (the card handler below) and waits for it; then it watches on, so a card put in again later with a fresh wcp-test
# works without a cold start. After arming it stays idle until the radio restarts (it no longer looks at cards).
#
# Two boots, because the dual-mode CarPlay plug-in must be in place before the radio starts its CarPlay programs:
#   boot 1, card has wcp-test (any time while the radio runs): rename it to wcp-test.armed, write the one-boot marker
#           /opt/wcp/state/bind-next-boot (this boot's id). NO restart of our own (W006): the owner restarts the radio
#           by holding its two knobs. Car logs of W004/W005 showed the radio's sound broken after our plain `reboot`
#           (cut-outs and crackle, then no sound at all, FM too); the radio's own updater restarts only after a VIP
#           handshake, and the knob restart goes through the VIP.
#   boot 2 (the next start, however it happens: knob restart, or a power-off days later): this script, started by
#           launch.sh, deletes the marker FIRST and then runs "boot.sh bind" (RAM disk,
#           plug-in), synchronously, before it starts watching; when the card shows wcp-test.armed (or a fresh
#           wcp-test) in this boot, the handler renames it to wcp-test.used and runs the test: dongle, Bluetooth,
#           Wi-Fi access point, then the translator (wireless CarPlay) for 5 minutes (wcp-minutes.txt), logs on the card.
#   A test boot whose card shows no trigger within 120 s: one history line ("armed boot but no card"), nothing else
#   (the plug-in stays bound in stock mode for this boot; the marker was deleted at the start).
#   wcp-test.armed in a boot that did not bind (no marker consumed): renamed to wcp-test.failed, nothing runs.
#   Nothing of ours ever restarts the radio.
#
# State on the radio (/opt/wcp/state, on the root file system, removed by a WCPFULL reflash; a flash of the plain
# VW update leaves it, inert, since nothing starts run.sh any more): the marker,
# last-boot (the id of the boot whose watcher started last) and history.txt (one short line per event of every boot
# since the install, at most about 8 KiB, the newest kept; the next WCPFULL flash prints it into
# wcp-install.txt). The radio runs with its root file system READ-ONLY (rcS remounts it so before launch.sh), so every
# write there is one short window: remount read-write, write, sync, remount read-only (only if it was read-only), the
# state read back from /proc/mounts. One window per event (a start, a card change, arming, the bind, a test's start
# and end), never in the watching loop. Cannot be made writable: the marker is not written (not armed) or not
# deleted (no plug-in), and the history line stays in RAM only (it still goes into wcp-status.txt on the card).
#
# Not at shutdown: the radio's inittab runs "rcS stop" at shutdown, which mounts a NEW /tmp and runs launch.sh (so
# this script) again. A second watcher never starts in a boot; it stops at once when any of these holds:
#   - started 120 s or more after power-on, or uptime or boot id unreadable (launch.sh runs at about 10 s);
#   - /opt/wcp/state/last-boot already holds this boot's id (this boot's watcher has started: on the root file
#     system, which the new /tmp does not hide);
#   - the marker holds this boot's id (armed in this boot: waiting for the owner's restart);
#   - another run.sh process is alive (the first watcher, or its handler; read from /proc/*/cmdline, no fork);
#   - the lock folder /tmp/wcp-watch cannot be made (the radio's /tmp, a few bytes, kept until power-off).
# And the running watcher stops, writing nothing, when its lock folder is gone: the shutdown's new /tmp hides it.
# If the plug-in did not get bound in the test boot, the translator cannot work: the listen test runs instead.
# The translator and the listen test use the same port, so only one of them runs per test.
# Options on the card: wcp-listen (the WCPTEST7 listen test instead of the translator), wcp-nokey, wcp-airplay.txt,
# wcp-ssh-key.pub (SSH for debugging, keys only), wcp-ssh-off, wcp-standby.txt (standby grace time in seconds),
# wcp-country.txt (the Wi-Fi country, two letters; default GB).
# Standby (car switched off): the CarPlay session ends; Wi-Fi, SSH and Bluetooth stay on for the grace time (120 s),
# then go off until the radio wakes (if the test's time is not over). See the "standby" part below.
# Card writes in a test (16 Dec 2026, audio cuts heard in a boot with a failing card in): the logs stay in our RAM
# disk and are copied to the card every 2 minutes and at the end, one sync per copy; only the arming lines and the first note of a found trigger (wcp-status.txt) are synced one by one.
# R, STEP, ROUNDS, TICK, CDSTEP, WSTEP, WPOLLS, WNOCARD, WCP_STANDBY_GRACE are only used to test this script off the
# radio.
# On flash (/opt/wcp) are only this script, boot.sh, busybox, the plug-in and programs.tar.xz; everything else is
# unpacked from that archive into our own RAM disk (/tmp/wcp/bin) at the start of the test boot and runs from there.
# Logs, flags and sockets are in the same RAM disk. Without a card with wcp-test nothing is mounted or unpacked.
M=${R}/opt/wcp
B=$M/busybox
T=${R}/tmp/wcp
X=$T/bin
S=$M/state
K=$S/bind-next-boot
H=$S/history.txt
LB=$S/last-boot
LK=${R}/tmp/wcp-watch
ID=$(cat ${R}/proc/sys/kernel/random/boot_id 2>/dev/null)
# a boot id as the logs show it: its first 8 characters, or what else the text is
bid() { case "$1" in '') echo "empty" ;; *[!0-9a-f-]*) echo "not-an-id(${#1}b)" ;; *) echo "${1%%-*}" ;; esac; }
mk() { if [ "$1" = - ]; then echo none; else bid "$1"; fi; }
ID8=$(bid "$ID")
upt() { _u=; read _u _r < ${R}/proc/uptime; echo "${_u:-?}"; }
# Free RAM: MemFree + Cached from /proc/meminfo, in KiB (this kernel has no MemAvailable). Unreadable counts as 0.
memfree() {
    _mf=; _mc=
    [ -r ${R}/proc/meminfo ] && while read _k _v _r; do case "$_k" in MemFree:) _mf=$_v ;; Cached:) _mc=$_v ;; esac; done < ${R}/proc/meminfo
    case "$_mf" in ''|*[!0-9]*) echo 0; return ;; esac
    case "$_mc" in ''|*[!0-9]*) echo 0; return ;; esac
    echo $((_mf + _mc))
}
# ---- write windows on the root file system (see the top). rootopt: rw or ro of the LAST "/" line of /proc/mounts
# (the radio lists "rootfs / rootfs rw" first, then its UBIFS root), "-" if none.
rootopt() { _o=-; while read _d _mp _t _op _r; do [ "$_mp" = / ] && _o=${_op%%,*}; done < ${R}/proc/mounts; echo "$_o"; }
WBY=     # set while the root file system is read-write because of us (cleared only when it is read-only again)
WERR=
wopen() {
    WERR=
    [ "$(rootopt)" = rw ] && return 0
    _e=$(mount -o remount,rw / 2>&1)
    [ "$(rootopt)" = rw ] || { WERR="the root file system could not be made writable ($_e)"; return 1; }
    WBY=1
}
wclose() {
    sync
    [ -n "$WBY" ] || return 0
    _e=$(mount -o remount,ro / 2>&1)
    [ "$(rootopt)" = ro ] || { WERR="the root file system stayed writable ($_e)"; return 1; }
    WBY=
}
# History: hline makes this boot's next line (at most 300 bytes; also kept in RAM, HB, for wcp-status.txt), hwrite
# appends it to history.txt inside an open window and keeps the file at about 8 KiB (the newest lines), hist does both
# in a window of its own.
HB=${WHB:-}
hline() {
    _l="$ID8 up=${HUP:-$(upt)} $*"
    [ ${#_l} -le 300 ] || _l=$(printf '%s' "$_l" | $B head -c 300)
    HB="$HB$_l
"
}
hwrite() {
    mkdir -p $S 2>/dev/null
    echo "$_l" >> $H 2>/dev/null || return 1
    set -- $($B ls -ln $H 2>/dev/null)
    case "$5" in ''|*[!0-9]*) return 0 ;; esac
    [ "$5" -gt 8192 ] || return 0
    $B tail -c 6144 $H 2>/dev/null | $B tail -n +2 > $H.new 2>/dev/null && [ -s $H.new ] && mv $H.new $H
    rm -f $H.new
}
hist() {
    hline "$@"
    if wopen; then
        hwrite
        wclose || hline "warning: $WERR"
    else
        HB="$HB  (not written: $WERR)
"
    fi
}
# The two lines after_install.sh adds to launch.sh, exactly (counted in the logs):
L1='[ -f /pss2/wcp/bind-next-boot ] && [ -f /opt/wcp/boot.sh ] && /bin/sh /opt/wcp/boot.sh </dev/null >/dev/null 2>&1 &'
L2='[ -f /opt/wcp/run.sh ] && /bin/sh /opt/wcp/run.sh </dev/null >/dev/null 2>&1 &'
# the version mark System information shows (CUSTM_PQ of /pss1/stdplus.ini, e.g. 5614-W004: WCPFULL's build number)
# /pss2/wcp (pairing keys, SSH keys; something deleted it on the car): present or not, files up to 2 levels, top names
pss2w() {
    [ -d ${R}/pss2/wcp ] || { echo "missing"; return; }
    _n=0; _t=; for _f in ${R}/pss2/wcp/* ${R}/pss2/wcp/*/*; do [ -f "$_f" ] && _n=$((_n+1)); done
    for _f in ${R}/pss2/wcp/*; do [ -e "$_f" ] && _t="$_t ${_f##*/}"; done
    echo "present, $_n files (${_t# })"
}
mark() { _v=; [ -r ${R}/pss1/stdplus.ini ] && while IFS= read -r _x; do case "$_x" in CUSTM_PQ=*) _v=${_x#CUSTM_PQ=} ;; esac; done < ${R}/pss1/stdplus.ini; _v=${_v%"$(printf '\r')"}; echo "${_v:-?}"; }
lines() { echo "L1 x$($B grep -cxF "$L1" ${R}/opt/launch.sh 2>/dev/null) L2 x$($B grep -cxF "$L2" ${R}/opt/launch.sh 2>/dev/null)"; }

if [ "$1" != card ]; then
    # ================= the watcher (started by launch.sh's L2) =================
    U=; read U _r < ${R}/proc/uptime
    case "${U%%.*}" in ''|*[!0-9]*) exit 0 ;; esac
    [ "${U%%.*}" -lt 120 ] || exit 0
    [ -n "$ID" ] || exit 0
    LBV=; [ -f $LB ] && { read -r LBV < $LB; } 2>/dev/null
    [ "$LBV" = "$ID" ] && exit 0
    MK=-; [ -e $K ] && { MK=; read -r MK < $K; } 2>/dev/null
    [ "$MK" = "$ID" ] && exit 0
    # another run.sh alive (shell built-ins only: a fork of this shell would show this script's command line too)
    for _f in ${R}/proc/[0-9]*/cmdline; do
        [ "$_f" = "${R}/proc/$$/cmdline" ] && continue
        _c=; { IFS= read -r _c < "$_f"; } 2>/dev/null
        case "$_c" in *opt/wcp/run.sh*) exit 0 ;; esac
    done
    mkdir $LK 2>/dev/null || exit 0
    # This boot's start: one write window on the root file system. In a test boot the marker comes first: deleted (and
    # synced) right after the root is made writable, then the plug-in is bound (boot.sh, before the radio starts carplayd,
    # about 5 s later), and only then the history lines, last-boot and the end of the window. If the marker cannot be
    # deleted, nothing is bound, so it never causes more than one test boot.
    BIND=; MOPEN=; MSG=; U0=$(upt); R0=$(rootopt)
    if [ "$MK" != - ]; then
        if wopen; then
            MOPEN=1; rm -f $K; sync
            if [ -e $K ]; then MSG="marker could not be deleted: no plug-in this boot"; else BIND=1; MSG="marker deleted: binding the plug-in (test boot)"; fi
        fi
        # boot.sh: our RAM disk, marker-consumed (tells the handler this is the test boot), wcpbind (10 s watchdog)
        [ -z "$BIND" ] || sh $M/boot.sh bind < /dev/null > /dev/null 2>&1
    fi
    HUP=$U0; hline "start: $(mark); watcher pid $$; marker $([ "$MK" = - ] && echo none || echo "from boot $(bid "$MK")"); launch.sh $(lines); free RAM $(memfree) KiB; root $R0; /pss2/wcp $(pss2w)"; HUP=
    if [ -n "$MOPEN" ] || wopen; then
        hwrite
        echo "$ID" > $LB 2>/dev/null
        if [ "$MK" != - ]; then HUP=$U0; hline "$MSG"; HUP=; hwrite; fi
        if [ -n "$BIND" ]; then
            _t=; [ -f ${R}/tmp/wcp-boot.trace ] && while IFS= read -r _x; do _t=$_x; done < ${R}/tmp/wcp-boot.trace
            hline "bind: plug-in bound: $($B grep -q WCPDEV-WRAPPER-1 ${R}/opt/lib/libCarPlayPlatformDevice.so 2>/dev/null && echo yes || echo no); boot.sh's last trace line: ${_t:-none}"; hwrite
        fi
        wclose || hline "warning: $WERR"
    else
        hline "warning: $WERR; nothing written$([ "$MK" = - ] || echo "; the marker stays, no plug-in this boot")"
    fi
    WU=$U
    # The cards (16 Dec 2026, W005; cable CarPlay audio cuts every ~10 s with a card in are under investigation): a
    # card's files are looked at only at the watcher's start, when the SD card lines of /proc/mounts change (device,
    # mount point, options: a card put in, taken out, remounted), and once more 2 steps (about 20 s) after such a
    # change if no trigger was found then (the radio may mount the card before its files can be read). In between
    # only /proc/mounts (RAM) is read, with built-ins: nothing on the card is touched while idle. So a fresh wcp-test
    # on a card that stays in is not seen: take the card out, wait 20 s, put it back in.
    NP=0; SEEN=-; HANDLED=; CHG=0; RL=; LASTO=" none"; ARMED=; RAN=; NOCARD=
    mcards() { _s=; while read _dv _mp _t _o _r; do case "$_dv" in /dev/mmcblk*) _s="$_s|$_dv $_mp $_o" ;; esac; done < ${R}/proc/mounts; }
    while :; do
        [ -d $LK ] || exit 0
        [ -n "$WPOLLS" ] && [ $NP -ge $WPOLLS ] && exit 0
        # a test boot (bound here) whose card showed no trigger in the first 120 s: one line, nothing else (the test
        # still starts if a card with a trigger turns up later in this boot)
        if [ -n "$BIND" ] && [ -z "$RAN" ] && [ -z "$NOCARD" ]; then
            _u=; read _u _r < ${R}/proc/uptime; _u=${_u%%.*}; _w=${U0%%.*}
            case "$_u$_w" in *[!0-9]*) ;; *) [ $((_u - _w)) -ge ${WNOCARD:-120} ] && { NOCARD=1; hist "armed boot but no card: no wcp-test.armed (or wcp-test) seen in the first ${WNOCARD:-120} s; the plug-in stays bound in stock mode this boot, the marker is gone" ; } ;; esac
        fi
        LOOK=
        # armed in this boot: idle until the restart (no card looked at, nothing written)
        if [ -n "$ARMED" ]; then :
        elif mcards; [ "$_s" != "$SEEN" ]; then SEEN=$_s; LOOK=change; RL=
        elif [ -n "$RL" ] && [ $NP -ge $RL ]; then LOOK=again; RL=
        fi
        if [ -n "$LOOK" ]; then
            CARD=; CARDOPTS=; O=; HSEEN=
            while read dev mp type opts rest; do
                case "$dev" in /dev/mmcblk*) ;; *) continue ;; esac
                _n=; for _x in wcp-test wcp-test.armed wcp-test.used wcp-test.failed; do [ -e "${R}$mp/$_x" ] && _n="$_n,$_x"; done
                O="$O $mp[${_n#,}]"
                [ "$mp" = "$HANDLED" ] && HSEEN=1
                case ",$_n," in
                    *,wcp-test,*|*,wcp-test.armed,*) ;;
                    *) [ "$mp" = "$HANDLED" ] && HANDLED=; continue ;;
                esac
                [ "$mp" = "$HANDLED" ] && continue
                [ -n "$CARD" ] || { CARD=$mp; CARDOPTS=$opts; }
            done < ${R}/proc/mounts
            [ -n "$HSEEN" ] || HANDLED=
            O=${O:- none}
            # one history line per look whose answer differs from the last one (at most 20 per boot)
            if [ "$O" != "$LASTO" ] && [ $CHG -lt 20 ]; then CHG=$((CHG+1)); hist "cards:$O"; fi
            LASTO=$O
            if [ -n "$CARD" ]; then
                WHB=$HB WU=$WU WMK=$MK sh $M/run.sh card "$CARD" "$CARDOPTS" < /dev/null > /dev/null 2>&1
                rc=$?
                HANDLED=$CARD; RAN=1
                [ $rc = 10 ] && ARMED=1
                # the handler may have remounted the card: that is not a change to look at
                mcards; SEEN=$_s
            elif [ $LOOK = change ] && [ -n "$SEEN" ]; then
                RL=$((NP+${WRELOOK:-2}))
            fi
        fi
        NP=$((NP+1)); [ -n "$WPOLLS" ] && [ $NP -ge $WPOLLS ] && exit 0
        sleep ${WSTEP:-10}
    done
fi
# ================= the card handler: "run.sh card <mount point> <mount options>" (from the watcher) =================
# Exit status 10: armed in this boot (the owner restarts the radio); the watcher then idles.
CARD=$2
CARDOPTS=$3
# early(): an early end of the handler, always with one history line saying why (W004 on the car: a write-locked card
# showed "cards: ...[wcp-test]" and then nothing). $1 = exit status, the rest = the reason. Runs once per trigger (the
# watcher's HANDLED), so a locked card left in costs one root write window, not one every 10 s.
early() { _x=$1; shift; hist "card handler stopped: $* (card $CARD, options $CARDOPTS; ${CARDRW:-not remounted})"; exit $_x; }
# The marker holds this boot's id: armed already, waiting for the owner's restart. Touch nothing.
[ -n "$ID" ] && [ "$(cat $K 2>/dev/null)" = "$ID" ] && early 10 "already armed in this boot (the marker holds this boot's id): restart the radio with the two knobs"
U=${WU:-?}          # the watcher's start (uptime) and the marker it found then, for the diag lines
MK0=${WMK:--}
C=${R}$CARD
L=$C/wcp-result.txt
# SYNC empty: lines are not synced one by one (the failure branches, which sync once at their end, and the test boot,
# whose log is in RAM and copied to the card every 2 minutes; fewer writes to the radio's own card mount, 16 Dec 2026:
# CarPlay audio cuts seen in boots with the card in, under investigation). Set only for the arming lines.
SYNC=1
say() { echo "$*" >> "$L"; [ -z "$SYNC" ] || sync; }
# The card is the radio's own mount (media/devicemanager, /tmp/race/mount/base/... on the car). Remounted read-write
# only if /proc/mounts does not already say rw (16 Dec 2026; before, always). CARDRW says what was done; logged.
CARDRW=
cardrw() {
    [ -z "$CARDRW" ] || return 0
    case ",$CARDOPTS," in
        *,rw,*) CARDRW="already rw, not remounted" ;;
        *) mount -o remount,rw "$CARD" 2>/dev/null; CARDRW="remounted rw (status $?)" ;;
    esac
}
cardnote() { say "-- card: $CARD options $CARDOPTS; $CARDRW"; }
cardback() { case "$CARDRW" in remounted*) mount -o remount,ro "$CARD" 2>/dev/null ;; esac; }   # back to read-only if we changed it
# wcp-status.txt on the card: a few lines when a trigger is found (the very first thing, synced, so a stop before the
# rename shows), and at arming, the test's start and its end. At most 16 KiB, then nothing more is added.
status() {
    _o=; [ -f "$C/wcp-status.txt" ] && _o=$(cat "$C/wcp-status.txt" 2>/dev/null)
    [ $(( ${#_o} + ${#1} + 2 )) -le 16384 ] || return 0
    printf '%s\n' "$1" >> "$C/wcp-status.txt" 2>/dev/null
    sync
}
# ---- diagnostics (16 Dec 2026): the first car run armed the card, restarted, and then found that boot.sh had not
# bound the plug-in, with no boot log. These lines say why next time. Read-only; nothing here changes what runs.
TRF=${R}/tmp/wcp-boot.trace      # boot.sh's trace in the radio's /tmp (at most 2 KiB)
# persistent state and mounts (boot 1 before the restart, and every failure): the marker lives in /opt/wcp/state
# (since the watch build; /pss2/wcp before, which went missing on the car: its listing stays in)
diagmore() {
    echo "mounts (/, /tmp, /tmp/wcp, /pss1, /pss2, card):"
    while read _dv _mp _t _o _r; do case "$_mp" in /|${R}/tmp|$T|${R}/pss1|${R}/pss2|"$CARD") echo "  $_dv ${_mp#$R} $_t $_o" ;; esac; done < ${R}/proc/mounts
    echo "ls -la /opt/wcp/state /pss2 /pss2/wcp:"; $B ls -la $S ${R}/pss2 ${R}/pss2/wcp 2>&1 | $B head -n 50
    # (wcpbind makes /tmp/wcp if it is not there, and logs into it: only run while our RAM disk is mounted)
    if ismnt; then echo "wcpbind status:"; $B timeout -s KILL 3 $M/plugin/wcpbind status 2>&1 | $B head -n 20
    else echo "wcpbind status: not run (no RAM disk of ours at /tmp/wcp)"; fi
    echo "dmesg, UBI/UBIFS lines (last 20):"; $B timeout -s KILL 3 dmesg 2>/dev/null | $B grep -iE 'ubi|pss' | $B tail -n 20
}
# whether the dual-mode plug-in is bound now (the same check as BOUND below), and our processes still alive (any command
# line with "wcp/" in it; this run.sh and its own subshell are listed too)
bound() { $B grep -q WCPDEV-WRAPPER-1 ${R}/opt/lib/libCarPlayPlatformDevice.so 2>/dev/null && echo yes || echo no; }
ours() { for _f in $($B grep -l 'wcp[/]' ${R}/proc/[0-9]*/cmdline 2>/dev/null); do _p=${_f%/cmdline}; echo "${_p##*/}:$($B tr '\0' ' ' < $_f 2>/dev/null)"; done | $B tr '\n' ';'; }
endnote() { say "-- at run.sh's end ($1): plug-in bound: $(bound); our processes: $(ours)"; hist "card handler end: $1"; }
# $1 = where, $2 = more text: into wcp-result.txt, and appended to wcp-boot-trace.txt on the card (that file is never
# emptied, so boot 1's lines survive boot 2; at most 16 KiB, then nothing more is added)
diag() {
    MKN=-; [ -e $K ] && { MKN=; read -r MKN < $K; } 2>/dev/null
    read _u _r < ${R}/proc/uptime
    _d="-- diag ($1): run.sh (watcher) started at up=$U, now up=$_u; boot id $(bid "$ID"); marker at the watcher's start: $(mk "$MK0"), now: $(mk "$MKN"); /opt/launch.sh: $(lines); root $(rootopt); free RAM $(memfree) KiB (MemFree + Cached); plug-in bound: $(bound); marker-consumed: $([ -f $T/marker-consumed ] && echo yes || echo no); boot.log: $([ -f $T/boot.log ] && echo yes || echo no)"
    if [ -f $TRF ]; then _t=$(cat $TRF 2>/dev/null); else _t="(no trace: boot.sh did not run in this boot)"; fi
    say "$_d"; say "-- boot.sh trace (/tmp/wcp-boot.trace):"; say "$_t"
    [ -n "$2" ] && say "$2"
    _o=; [ -f "$C/wcp-boot-trace.txt" ] && _o=$(cat "$C/wcp-boot-trace.txt" 2>/dev/null)
    _a=$(printf '== %s\n%s\n-- boot.sh trace:\n%s\n%s' "$1" "$_d" "$_t" "$2")
    [ $(( ${#_o} + ${#_a} + 2 )) -le 16384 ] && { printf '%s\n' "$_a" >> "$C/wcp-boot-trace.txt"; [ -z "$SYNC" ] || sync; }
}
# Our own RAM disk at /tmp/wcp (at most 24 MiB; RAM is only taken for what is in it): the radio's own /tmp is a 5 MB
# RAM disk shared with its programs, too small for our unpacked programs and logs. Mounted by whichever of boot.sh
# and run.sh comes first, exactly once: only the one that CREATES the folder mounts on it (mkdir is atomic), so
# nothing is ever mounted over files already there; the other waits until /proc/mounts shows it. "Mounted" is only
# ever read from /proc/mounts, never from mount's exit status. It stays mounted until power-off.
ismnt() { while read _d _mp _t _r; do [ "$_mp" = "$T" ] && [ "$_t" = tmpfs ] && return 0; done < ${R}/proc/mounts; return 1; }
ramdisk() {
    ismnt && return 0
    if mkdir $T 2>/dev/null; then
        mount -t tmpfs -o size=24m,mode=0755 wcp $T 2>/dev/null
        ismnt && return 0
        rmdir $T 2>/dev/null
        return 1
    fi
    _n=0; while [ $_n -lt 5 ]; do sleep 1; ismnt && return 0; _n=$((_n+1)); done
    return 1
}
# Free RAM first: MemFree + Cached from /proc/meminfo, in KiB (this kernel has no MemAvailable). Our RAM disk may
# grow to 24 MiB (programs about 8 MiB, the rest logs); below 24 + 64 MiB = 90112 KiB free nothing of ours is mounted,
# bound or unpacked, so the radio keeps its memory and cable CarPlay stays the stock one. Unreadable counts as too
# little. (The emulator shows about 650 MiB free; the real radio's number is in wcp-result.txt and wcp-install.txt.)
MINRAM=90112
# First thing (16 Dec 2026): a note on the card, synced, before anything else happens.
cardrw
TGN=wcp-test.armed; [ -f "$C/wcp-test" ] && TGN=wcp-test
status "== $ID8 up=$(upt): found $TGN on $CARD (card $CARDRW; watcher running since up=$U; free RAM $(memfree) KiB; root $(rootopt))
this boot's history so far:
$(printf '%s' "$HB" | while IFS= read -r _x; do echo "  $_x"; done)"
NORAM=
MEM0=$(memfree)
if ! ismnt && [ "$MEM0" -lt $MINRAM ]; then
    NORAM="too little free RAM: $MEM0 KiB (MemFree + Cached), needed $MINRAM KiB; our RAM disk was not mounted"
elif ! ramdisk; then
    NORAM="our RAM disk could not be mounted at /tmp/wcp (mount -t tmpfs; /tmp/wcp there already: $([ -e $T ] && echo yes || echo no); free RAM $MEM0 KiB)"
fi
if [ -n "$NORAM" ]; then
    # nothing of ours runs. Disarm the trigger and say so on the card (one sync at the end).
    cardrw; SYNC=
    for f in wcp-test wcp-test.armed; do [ -f "$C/$f" ] && mv "$C/$f" "$C/wcp-test.failed"; done
    echo "== wcp test: $NORAM. Nothing was started (the radio and cable CarPlay are as always); the trigger is now wcp-test.failed" >> "$C/wcp-result.txt"
    cardnote
    diag "no RAM disk" "$(diagmore 2>&1)"
    endnote "no RAM disk"
    sync
    cardback
    exit 0
fi
TESTBOOT=; [ -f $T/marker-consumed ] && TESTBOOT=1

if [ -f "$C/wcp-test" ] && [ -z "$TESTBOOT" ]; then
    # ---- boot 1: arm the test boot (the owner restarts the radio; we never do). Disarm the trigger first.
    mv "$C/wcp-test" "$C/wcp-test.armed" || early 1 "wcp-test could not be renamed to wcp-test.armed (card read-only or write-locked?): not armed"
    sync
    [ -f "$C/wcp-test" ] && early 1 "wcp-test still there after the rename (card read-only or write-locked?): not armed"
    : > "$L"
    say "== wcp test 8, boot 1 (arming); version mark $(mark)"
    say "$(cat ${R}/proc/uptime) card $CARD"
    cardnote
    # the marker, in one write window on the root file system (read back before anything else happens)
    MW=
    if [ -n "$ID" ] && wopen; then
        mkdir -p $S 2>/dev/null; echo "$ID" > $K 2>/dev/null; sync
        if [ "$(cat $K 2>/dev/null)" = "$ID" ]; then MW=1; else rm -f $K; fi
        hline "armed: $TGN -> wcp-test.armed on $CARD; marker $([ -n "$MW" ] && echo "written: restart the radio now by holding the two knobs; the next start is the test start" || echo "NOT written: not armed")"; hwrite
        wclose || say "warning: $WERR"
    else
        hline "armed: $TGN -> wcp-test.armed on $CARD; marker NOT written (${WERR:-no boot id}): not armed"
    fi
    if [ -n "$MW" ]; then
        # (no boot.sh trace is normal here: boot.sh runs only in the boot after a marker was written)
        diag "boot 1, marker written, before the restart" "$(diagmore 2>&1; echo "boot.sh processes now: $($B grep -l 'wcp/boot[.]sh' ${R}/proc/[0-9]*/cmdline 2>/dev/null | $B tr '\n' ' ')")"
        say "one-boot marker written ($K). armed: restart the radio now by holding the two knobs; the next start is the test start (the radio does not restart itself: our own restart upset its sound in W004/W005)"
        status "$ID8 up=$(upt): armed (wcp-test -> wcp-test.armed, marker written): restart the radio now by holding the two knobs; the next start is the test start"
        sync
        cardback
        exit 10
    fi
    # no marker: never left armed (it would only turn into wcp-test.failed later); nothing more happens
    mv "$C/wcp-test.armed" "$C/wcp-test.failed"
    say "could not write the one-boot marker $K (boot id: '$ID'; ${WERR:-}): nothing more happens (not armed); the trigger is now wcp-test.failed"
    diag "boot 1, marker NOT written" "$(diagmore 2>&1)"
    status "$ID8 up=$(upt): NOT armed: the one-boot marker could not be written (${WERR:-no boot id}); trigger -> wcp-test.failed, do not restart for the test"
    endnote "marker not written"
    sync
    exit 0
fi
if [ -z "$TESTBOOT" ]; then
    # wcp-test.armed, but this is not the test boot: never re-arm (that could loop), just report (one sync at the end)
    SYNC=
    mv "$C/wcp-test.armed" "$C/wcp-test.failed"
    say "== wcp test 8: wcp-test.armed found, but this boot did not start the plug-in (no marker consumed)."
    say "renamed to wcp-test.failed; nothing was loaded. boot log: $(cat $T/boot.log 2>&1)"
    diag "armed, but no test boot" "$(diagmore 2>&1)"
    [ -e $K ] && say "the one-boot marker is STILL there in this boot ($(mk "$MKN")): the next start binds the plug-in once (stock behaviour without a card trigger)"
    cardnote
    endnote "armed, but no test boot"
    sync
    cardback
    exit 0
fi
# ---- boot 2: the test boot (the plug-in was bound at this boot's start; also a later fresh wcp-test in the same boot)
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
mv "$TRIG" "$C/wcp-test.used" || early 1 "${TRIG##*/} could not be renamed to wcp-test.used (card read-only or write-locked?): no test"
sync
[ -f "$TRIG" ] && early 1 "${TRIG##*/} still there after the rename (card read-only or write-locked?): no test"
MODE=translator; [ -f "$C/wcp-listen" ] && MODE=listen
# The translator needs the dual-mode plug-in in place of the stock one (bound by boot.sh this boot).
BOUND=no; $B grep -q WCPDEV-WRAPPER-1 ${R}/opt/lib/libCarPlayPlatformDevice.so 2>/dev/null && BOUND=yes
WHY=
[ $MODE = translator ] && [ $BOUND = no ] && { MODE=listen; WHY="the plug-in is not in place (see wcp-boot.txt), so the listen test runs instead"; }
usb() {
    for d in ${R}/sys/bus/usb/devices/*; do
        [ -f "$d/idVendor" ] && say "usb $(cat $d/idVendor):$(cat $d/idProduct)$([ -f "$d/speed" ] && echo " $(cat $d/speed) Mb/s")"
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
#   wcp-vmf.txt        translator's radio side: every VMF message (wcpd, 1 MiB + .1)  (from /tmp/wcp/vmf.log, .1)
#   wcp-wifi.txt       hostapd                                              (from /tmp/wcp/hostapd.log)
#   wcp-listen.txt     only with wcp-listen: the listen test                (from /tmp/wcp/probe.log)
#   wcp-power.txt      the standby watcher: every power mode message        (from /tmp/wcp/power.log)
#   wcp-ssh.txt        only with SSH: Dropbear's log                        (from /tmp/wcp/ssh.log)
#   wcp-load.txt       the radio's load every 10 s, the whole test, also without a dongle (from /tmp/wcp/load.log)
#   wcp-dhcp.txt       the access point's address server (busybox udhcpd)   (from /tmp/wcp/udhcpd.log)
#   wcp-threads.txt    every thread of bt, media, devicemanager, race_daemon, carplayd, carplay_App, hmi, iap2d at
#                      the main loop's start and at the end: scheduling policy, real-time priority, CPU ticks (threads.log)
# At the test's start, about 30 s in, then every 60 s and at the end (one sync per copy); wcp-result.txt is this
# script's log, kept in RAM.
CPN=
cpflush() { [ -z "$CPN" ] || { [ "$L" = "$T/result.log" ] && echo "$CPN" >> "$L"; CPN=; }; }
copylogs() {
    # the time the last copy took (below), into the log before this copy: the card's copy then equals the log in RAM
    cpflush
    _c0=$(ticks 2>/dev/null)
    for p in result:result boot:boot bind:wcpbind plugin:devplugin pairing:wcpd translate:translate wifi:hostapd listen:probe power:power ssh:ssh load:load vmf:vmf dhcp:udhcpd threads:threads; do
        [ -f "$T/${p#*:}.log" ] && cat "$T/${p#*:}.log" > "$C/wcp-${p%%:*}.txt" 2>/dev/null
    done
    [ -f $T/vmf.log.1 ] && cat $T/vmf.log.1 > "$C/wcp-vmf.txt.1" 2>/dev/null
    sync
    # how long the copy took (the card is mounted with "sync": each copy is a burst of card writes; lined up
    # with any audio stutter); logged at the next copy
    _c1=$(ticks 2>/dev/null)
    case "$_c0$_c1" in *[!0-9]*|'') ;; *) CPN="(card copy at up=${_c0%??}: $(( (_c1 - _c0) * 10 )) ms)" ;; esac
}
# every thread of the radio's programs that may matter for cable CarPlay audio (16 Dec 2026: cuts every ~10 s with a
# card in; bt alternates ~24 % / ~0 % per 10 s in the load log), read with built-ins from /proc: pid, tid, state,
# scheduling policy (0 normal, 1 FIFO, 2 RR: real time), real-time priority, nice, priority, CPU ticks (10 ms) used
# so far, name. Two tables (the main loop's start and the test's end): the difference shows which thread used the CPU.
threads() {
    _lb=$1
    {
        echo "== $_lb, uptime $(cat ${R}/proc/uptime)"
        echo "pid tid state policy rt_prio nice prio utime stime name"
        for _f in ${R}/proc/[0-9]*/stat; do
            _l=; { read -r _l < $_f; } 2>/dev/null
            _c=${_l#*(}; _c=${_c%)*}
            case "$_c" in bt|media|devicemanager|race_daemon|carplayd|carplay_App|hmi|iap2d) ;; *) continue ;; esac
            _p=${_f%/stat}; _p=${_p##*/}
            for _t in ${R}/proc/$_p/task/[0-9]*/stat; do
                _x=; { read -r _x < $_t; } 2>/dev/null; [ -n "$_x" ] || continue
                _n=${_x#*(}; _n=${_n%)*}; _i=${_t%/stat}; _i=${_i##*/}
                set -- ${_x##*) }
                # from field 3 (state) on: utime 14, stime 15, priority 18, nice 19, rt_priority 40, policy 41
                echo "$_p $_i $1 ${39:-?} ${38:-?} ${17:-?} ${16:-?} ${12:-?} ${13:-?} $_n"
            done
        done
    } >> $T/threads.log 2>/dev/null
}
# Test length: 5 minutes from the test boot's start (the watcher's start, uptime U), or from now for a later fresh
# wcp-test in the same boot; wcp-minutes.txt on the card (first line 1 to 60) changes it. The load log's summary and
# the last copy to the card come at that end.
uptint() { _u=$(upt); _u=${_u%%.*}; case "$_u" in ''|*[!0-9]*) echo 0 ;; *) echo "$_u" ;; esac; }
MIN=5; MINWHY=default
if [ -f "$C/wcp-minutes.txt" ]; then
    _m=; read _m < "$C/wcp-minutes.txt"; _m=${_m%"$(printf '\r')"}
    case "$_m" in [1-9]|[1-5][0-9]|60) MIN=$_m; MINWHY="from wcp-minutes.txt" ;; *) MINWHY="wcp-minutes.txt not a number 1 to 60: the default" ;; esac
fi
TB0=${U%%.*}; case "$TB0" in ''|*[!0-9]*) TB0=$(uptint) ;; esac
NOW=$(uptint); [ $((NOW - TB0)) -le 120 ] || TB0=$NOW
ENDT=$((TB0 + MIN * 60))
# this script's own log of the test: in RAM, on the card as wcp-result.txt (copylogs)
L=$T/result.log
SYNC=
: > "$L"
rm -f $T/vmf.log $T/vmf.log.1
hist "test: started; mode $MODE, plug-in bound: $BOUND, card $CARD"
status "$ID8 up=$(upt): test started (mode $MODE, plug-in bound: $BOUND; $MIN minutes, until uptime $ENDT s); logs on this card about 30 s in, then every 60 s and at the end"
say "== wcp test 8, boot 2 (test), mode $MODE, plug-in in place: $BOUND"
say "version mark (System information): $(mark)"
say "test length: $MIN minutes ($MINWHY), from uptime $TB0 s to $ENDT s"
[ -n "$WHY" ] && say "$WHY"
diag "boot 2, the test boot"
cardnote
if [ -n "$PASS" ]; then
    say "Wi-Fi RCD330-TEST password: $PASS ($PASSFROM)"
else
    say "no Wi-Fi password could be made (random source or tools missing): the access point is not started"
fi
# ---- our programs: from the archive on flash into the RAM disk (docs/dev/DEVELOPING.md "Flash budget"). The archive's
# SHA-256 must be the one the install-time manifest lists, and after unpacking every file must match the manifest
# inside the archive. Anything else: logged, the folder removed, and the test ends here (nothing of ours runs).
ticks() { read _u _r < ${R}/proc/uptime; echo "${_u%.*}${_u#*.}"; }   # 1/100 s
unpack() {
    A=$M/programs.tar.xz
    want=
    [ -f $M/MANIFEST.sha256 ] && while read -r h f; do [ "$f" = programs.tar.xz ] && want=$h; done < $M/MANIFEST.sha256
    [ ${#want} = 64 ] || { WHYX="$M/MANIFEST.sha256 does not list programs.tar.xz"; return 1; }
    got=$($B sha256sum $A 2>/dev/null); got=${got%% *}
    [ "$got" = "$want" ] || { WHYX="$A is missing or damaged (SHA-256 '$got', expected $want)"; return 1; }
    rm -rf $X; mkdir $X || { WHYX="cannot make $X"; return 1; }
    $B tar -xJf $A -C $X > $T/unpack.err 2>&1 || { WHYX="unpacking failed: $(cat $T/unpack.err)"; return 1; }
    [ -s $X/MANIFEST.sha256 ] || { WHYX="no manifest in the archive"; return 1; }
    NX=0
    while read -r h f; do
        NX=$((NX+1))
        case "$f" in ''|/*|*..*) WHYX="bad name in the archive's manifest"; return 1 ;; esac
        got=$($B sha256sum "$X/$f" 2>/dev/null); got=${got%% *}
        [ "$got" = "$h" ] || { WHYX="$f came out of the archive damaged or is missing"; return 1; }
    done < $X/MANIFEST.sha256
    [ $NX -ge 1 ] && [ -f $X/wcpd ] || { WHYX="the archive holds no wcpd"; return 1; }
}
WHYX=
MEM1=$(memfree)
say "== free RAM before unpacking: $MEM1 KiB (MemFree + Cached; at least $MINRAM needed)"
T0=$(ticks)
if [ "$MEM1" -lt $MINRAM ]; then
    say "== programs NOT unpacked: too little free RAM. Nothing of ours runs in this test (the radio and cable CarPlay are as always)."
    endnote "test boot, programs not unpacked"
    cpflush; say "== DONE"
    copylogs
    case ",$CARDOPTS," in *,ro,*) mount -o remount,ro "$CARD" 2>/dev/null ;; esac
    exit 0
elif unpack; then
    T1=$(ticks)
    say "== free RAM after unpacking: $(memfree) KiB"
    say "== programs unpacked into RAM ($X): $NX files, all checked, in $(( (T1 - T0) * 10 )) ms; RAM disk: $($B df -k $T 2>/dev/null | { read _h; read _f _t u a _r; echo "${u:-?} KiB used, ${a:-?} KiB free"; })"
else
    say "== programs NOT unpacked: $WHYX. Nothing of ours runs in this test."
    rm -rf $X
    endnote "test boot, programs not unpacked"
    cpflush; say "== DONE"
    copylogs
    case ",$CARDOPTS," in *,ro,*) mount -o remount,ro "$CARD" 2>/dev/null ;; esac
    exit 0
fi
# ---- load log (docs/car/WCPFULL-STEPS.md "Load log"): the radio's CPU, memory and busiest processes every 10 s, for
# the whole test, with or without the dongle (wcpd --load-log: reads /proc itself, no child processes; writes only
# to /tmp/wcp/load.log, which copylogs puts on the card as wcp-load.txt). Stopped with TERM at the end (summary).
rm -f $T/load.log
$X/wcpd --load-log $T/load.log > /dev/null 2>&1 &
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
# wcpd's own small files (sockets, ui-state for the Phones button, ap.env) have the fixed path /tmp/run/wcp: a link
# into our RAM disk, so they are not in the radio's /tmp either (a plain folder if the link cannot be made).
mkdir -p $T/run ${R}/tmp/run
[ -e ${R}/tmp/run/wcp ] || ln -s $T/run ${R}/tmp/run/wcp 2>/dev/null || mkdir -p ${R}/tmp/run/wcp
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
$X/wcpd --mfi-test >> "$L" 2>&1
say "  exit $?"

say "== usb devices before"; usb
# ---- the dongle's driver CD (W008, docs/car/DONGLE-TRIP.md): many RTL8821CU dongles first show up as a small CD
# (0bda:1a2b) and become Wi-Fi + Bluetooth only after it is ejected. Looked for here and then every 10 s during the
# test (the main loop below): at most 3 tries per device (its port and device number: a re-plugged CD gets 3 new
# ones), 12 in all. Only reads sysfs to find it; wcp-eject sends the eject to that one device.
CDLIST=   # "<port>#<devnum>=<tries>" per driver CD seen
CDALL=0
CDCAP=
CDHIT=
sdmounts() { _sm=; while read _dv _mp _r; do case "$_dv" in /dev/sd*) _sm="$_sm $_dv $_mp;" ;; esac; done < ${R}/proc/mounts; echo "${_sm:- none}"; }
cdscan() { # $1 = when
    for _d in ${R}/sys/bus/usb/devices/*; do
        [ -f "$_d/idProduct" ] || continue
        _v=; _p=; read _v < "$_d/idVendor"; read _p < "$_d/idProduct"
        [ "$_v:$_p" = 0bda:1a2b ] || continue
        _n=; [ -f "$_d/devnum" ] && read _n < "$_d/devnum"
        _key="${_d##*/}#${_n:-x}"; _t=0; _rest=
        for _e in $CDLIST; do if [ "${_e%=*}" = "$_key" ]; then _t=${_e##*=}; else _rest="$_rest $_e"; fi; done
        [ $_t -lt 3 ] || continue
        if [ $CDALL -ge 12 ]; then
            [ -n "$CDCAP" ] || say "== $(upt) driver CD ($1): ${_d##*/} still a CD, but 12 eject tries in this test already: no more"
            CDCAP=1; continue
        fi
        _t=$((_t+1)); CDALL=$((CDALL+1)); CDLIST="$_rest $_key=$_t"; CDHIT=1
        say "== $(upt) driver CD ($1): ${_d##*/} is 0bda:1a2b (device ${_n:-?}): eject, try $_t of 3"
        _o=$($B timeout -s KILL 10 $X/wcp-eject "$_d" 2>&1); _rc=$?
        say "  eject exit $_rc $_o; USB disks mounted by the radio:$(sdmounts)"
    done
}
cdscan "test start"
[ -n "$CDHIT" ] && sleep ${STEP:-10}
# ---- Wi-Fi country (W008): the driver's own channel plan (8821cu's rtw_country_code parameter; the radio has no CRDA
# and our cfg80211 no built-in database, so a country set later through cfg80211 never reaches the driver), and the
# access point's country_code + 802.11d (the country element in its beacons). Default GB: a pick, the same as
# mofman's working car setup; GB and the EU countries share the driver's plan 0x26 (channel 36 allowed).
# wcp-country.txt on the card (first line, two letters) changes it.
CC=GB; CCWHY=default
ccread() {
    _c=; { IFS= read -r _c < "$C/wcp-country.txt"; } 2>/dev/null
    _c=${_c%"$(printf '\r')"}
    while :; do case "$_c" in ' '*|'	'*) _c=${_c#?} ;; *' '|*'	') _c=${_c%?} ;; *) break ;; esac; done
    case "$_c" in
        [A-Za-z][A-Za-z]) CC=$(echo "$_c" | $B tr a-z A-Z); CCWHY="from wcp-country.txt" ;;
        *) CCWHY="wcp-country.txt is not two letters: the default" ;;
    esac
}
[ -f "$C/wcp-country.txt" ] && ccread
say "== Wi-Fi country: $CC ($CCWHY)"
# Wi-Fi diagnostics (17 Dec 2026, desk test: an iPhone could not join): wcp-hostapd-debug on the card runs hostapd
# with -dd -t (its debug output, no keys, goes into wcp-wifi.txt); wcp-ap.txt with the first line "open" makes an
# OPEN access point (no password; only to see whether a phone can join at all; never the default). Without these
# files hostapd's settings and command line are exactly as before.
HAPD=; [ -f "$C/wcp-hostapd-debug" ] && { HAPD="-dd -t"; say "== hostapd debug output on (wcp-hostapd-debug)"; }
APSEC=wpa2; _a=; { IFS= read -r _a < "$C/wcp-ap.txt"; } 2>/dev/null; _a=${_a%"$(printf '\r')"}
case "$_a" in
    open) APSEC=open; say "== access point OPEN, no password (wcp-ap.txt): a diagnostic, Wi-Fi details for CarPlay will not match" ;;
    '') ;;
    *) say "== wcp-ap.txt: \"$_a\" is not known (only \"open\"): the normal WPA2 access point" ;;
esac
for m in arc4 hmac sha256_generic ccm cfg80211 bluetooth rfcomm btusb 8821cu; do
    say "loading $m"
    # the two that touch the dongle (never run with a real one before): the log onto the card first, so a hang or
    # a kernel crash there leaves "loading btusb" / "loading 8821cu" as the last line on the card
    case $m in btusb|8821cu) copylogs ;; esac
    if [ $m = 8821cu ]; then
        out=$(insmod "$X/$m.ko" rtw_country_code=$CC 2>&1); say "  result $? (rtw_country_code=$CC) $out"
    else
        out=$(insmod "$X/$m.ko" 2>&1); say "  result $? $out"
    fi
    sleep ${STEP:-2}
done
n=0
while { [ ! -e ${R}/sys/class/net/wlan0 ] || [ ! -e ${R}/sys/class/bluetooth/hci0 ]; } && [ $n -lt 15 ]; do
    sleep ${STEP:-2}; n=$((n+1))
done
say "== usb devices after"; usb
say "== network"; say "$(ls ${R}/sys/class/net)"
say "== bluetooth"; say "$(ls ${R}/sys/class/bluetooth 2>&1)"
say "== waited $((n * ${STEP:-2})) s for wlan0 and hci0: wlan0 $([ -e ${R}/sys/class/net/wlan0 ] && echo yes || echo no), hci0 $([ -e ${R}/sys/class/bluetooth/hci0 ] && echo yes || echo no)"
say "== kernel log, last 40 lines after loading the modules"; say "$($B timeout -s KILL 3 dmesg 2>/dev/null | $B tail -n 40)"
# What the Wi-Fi driver ended up using (read only): its parameter, and with wlan0 its own country and the lines of its
# channel list for channels 36 and 6 (scan_type 0 = the access point may send there, 1 = listen only).
wcountry() { # $1 = when
    _pp=-; [ -f ${R}/sys/module/8821cu/parameters/rtw_country_code ] && { read -r _pp < ${R}/sys/module/8821cu/parameters/rtw_country_code; } 2>/dev/null
    _pd=${R}/proc/net/rtl8821cu/wlan0
    if [ -d $_pd ]; then
        say "== Wi-Fi country in the driver ($1): parameter '$_pp'; country $($B timeout -s KILL 3 cat $_pd/country_code 2>&1 | $B head -n 2 | $B tr '\n' ' ')"
        say "  $($B timeout -s KILL 3 cat $_pd/chan_plan 2>&1 | $B grep -E 'chplan|^"|ch: *36,|ch: *6,|total ch' | $B tr '\n' ';')"
    else
        say "== Wi-Fi country in the driver ($1): parameter '$_pp'; no $_pd (no wlan0)"
    fi
}
wcountry "after loading the driver"
# ---- dongle trip log (W008, docs/car/DONGLE-TRIP.md): a short block after loading the drivers, at each wireless
# session's start and end (the translator's flag file), whenever wlan0 or hci0 goes or comes, and at the test's end:
# every USB device (port=ID/speed in Mb/s/power state; usb1 is the radio's own port, the root hub), wlan0 (operstate),
# hci0, usb0 (the radio's own gadget link: up only in cable CarPlay, i.e. the port in device mode), the kernel's
# last note of a USB role switch (connect_mgr's writes, logged by the radio's kernel), the USB disks the radio has
# mounted (a driver CD?), and the kernel's USB lines since the last block. Read only. The port's power switch is
# not readable on this kernel (no port files in sysfs, no USB debugfs): a power cut shows as the dongle and the
# root hub's devices going (and "USB disconnect" lines).
KLAST=
NL='
'
dtrip() { # $1 = when
    _ul=
    for _d in ${R}/sys/bus/usb/devices/*; do
        [ -f "$_d/idVendor" ] || continue
        _v=; _p=; _s=; _w=
        read _v < "$_d/idVendor"; read _p < "$_d/idProduct"
        [ -f "$_d/speed" ] && read _s < "$_d/speed"
        [ -f "$_d/power/runtime_status" ] && read _w < "$_d/power/runtime_status"
        _ul="$_ul ${_d##*/}=$_v:$_p/${_s:-?}/${_w:-?}"
    done
    _w0=no; [ -e ${R}/sys/class/net/wlan0 ] && { _o=; read _o < ${R}/sys/class/net/wlan0/operstate; _w0="yes (${_o:-?})"; } 2>/dev/null
    _h0=no; [ -e ${R}/sys/class/bluetooth/hci0 ] && _h0=yes
    _u0=no; [ -e ${R}/sys/class/net/usb0 ] && { _o=; read _o < ${R}/sys/class/net/usb0/operstate; _u0="yes (${_o:-?})"; } 2>/dev/null
    _rs=$($B timeout -s KILL 3 dmesg 2>/dev/null | $B grep RoleSwitch | $B tail -n 1)
    say "== dongle ($1) up=$(upt): usb:${_ul:- none}; wlan0 $_w0; hci0 $_h0; usb0 $_u0; last role switch: ${_rs:-none in the kernel log}; USB disks:$(sdmounts)"
    _k=$($B timeout -s KILL 3 dmesg 2>/dev/null | $B grep -E 'usb [0-9]+-[0-9.]+:|USB disconnect|RoleSwitch|[vV][bB][uU][sS]|over-current|hci0' | $B tail -n 12)
    _seen=; [ -n "$KLAST" ] || _seen=1
    case "$_k" in *"$KLAST"*) ;; *) _seen=1 ;; esac
    _kn=0
    while IFS= read -r _x; do
        [ -n "$_x" ] || continue
        [ -n "$_seen" ] && { say "  k: $_x"; _kn=$((_kn+1)); }
        [ "$_x" = "$KLAST" ] && _seen=1
    done <<EOF
$_k
EOF
    [ $_kn -gt 0 ] || say "  k: no new USB lines in the kernel log"
    [ -n "$_k" ] && KLAST=${_k##*"$NL"}
}
dtrip "after loading the drivers"
# the state the main loop compares against (wtick)
SESS=
DST="$([ -e ${R}/sys/class/net/wlan0 ] && echo y || echo n)$([ -e ${R}/sys/class/bluetooth/hci0 ] && echo y || echo n)"
CDACC=0
wtick() { # $1 = seconds since the last call; built-ins only, except when something changed
    if [ -f $T/wireless-session ]; then
        [ -n "$SESS" ] || { SESS=1; dtrip "wireless session start"; }
    elif [ -n "$SESS" ]; then
        SESS=; dtrip "wireless session end"
    fi
    _a=n; [ -e ${R}/sys/class/net/wlan0 ] && _a=y
    _b=n; [ -e ${R}/sys/class/bluetooth/hci0 ] && _b=y
    if [ "$_a$_b" != "$DST" ]; then
        case "$DST:$_a$_b" in
            y?:n?|?y:?n) dtrip "dongle LOST: wlan0 ${DST%?}->$_a, hci0 ${DST#?}->$_b" ;;
            *) dtrip "dongle came: wlan0 ${DST%?}->$_a, hci0 ${DST#?}->$_b"
               [ -n "$DONGLE" ] || say "  (Wi-Fi and Bluetooth are started only at the test's start: not in this test; a fresh wcp-test on the card runs the test again)" ;;
        esac
        DST=$_a$_b
    fi
    CDACC=$((CDACC + $1))
    if [ $CDACC -ge ${CDSTEP:-10} ]; then CDACC=0; cdscan "during the test"; fi
}
copylogs

CR=$(printf '\r')
# ---- SSH for the debugging rounds (docs/WCPTEST8-STEPS.md "SSH"): our own Dropbear (scripts/build-all.sh stage
# dropbear), only while this test runs, only on the access point's address, root, keys only (password login is not
# compiled in). Keys: wcp-ssh-key.pub on the card, checked line by line, copied to /pss2/wcp/ssh/authorized_keys
# for this test (no file on the card = no SSH, old keys removed). The host key is made once on the radio and kept
# there. wcp-ssh-off on the card turns SSH off (also mid-test, within 30 s). Log: wcp-ssh.txt.
SSHD=$X/dropbearmulti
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
APEXT=
# $3 = ext (W008): the country ($CC, 802.11d: a country element in the beacons) and Apple's vendor element in the
# beacons, probe answers and association answers (as mofman's mod sends it: Apple's OUI 00:A0:40, then flags 0x20 plus
# the band, 0x01 = 5 GHz, 0x02 = 2.4 GHz); plain = exactly W007's settings (the last try, so W008 is never worse).
# hostapd waits up to 5 s for the radio's regulatory answer to the country (there is none: no CRDA), then goes on.
start_ap() { # $1 = hw_mode, $2 = channel, $3 = ext or plain
    {
        echo interface=wlan0
        echo driver=nl80211
        echo ssid=RCD330-TEST
        if [ "$3" = ext ]; then
            echo country_code=$CC
            echo ieee80211d=1
        fi
        echo hw_mode=$1
        echo channel=$2
        echo ieee80211n=1
        echo wmm_enabled=1
        if [ $APSEC = wpa2 ]; then
            echo wpa=2
            echo wpa_key_mgmt=WPA-PSK
            echo rsn_pairwise=CCMP
            echo "wpa_passphrase=$PASS"
        fi
        if [ "$3" = ext ]; then
            case $1 in a) _ie=dd0800a0400000020021 ;; *) _ie=dd0800a0400000020022 ;; esac
            echo vendor_elements=$_ie
            echo assocresp_elements=$_ie
        fi
    } > $T/hostapd.conf
    $X/hostapd $HAPD $T/hostapd.conf > $T/hostapd.log 2>&1 &
    AP=$!
    n=0
    _what="mode $1 channel $2, $([ "$3" = ext ] && echo "country $CC + Apple element" || echo "W007 settings: no country, no Apple element")$([ $APSEC = open ] && echo ", OPEN (no password)")"
    while [ $n -lt 15 ] && kill -0 $AP 2>/dev/null; do
        case "$(cat $T/hostapd.log)" in
            *AP-ENABLED*) say "access point up: $_what"; CHANNEL=$2; APMODE=$1; APEXT=$3; APGONE=; return 0 ;;
        esac
        sleep 1; n=$((n+1))
    done
    kill $AP 2>/dev/null
    wait $AP 2>/dev/null
    AP=
    say "access point failed: $_what"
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
    $X/wcpd ${R}/tmp/run/wcp/ap.env >> $T/wcpd.log 2>&1 &
    BT=$!
    BTGONE=
}
# (log only) wcpd or hostapd ending by itself during the test: one line each, the log onto the card. Nothing is
# restarted. (kill -0: the shell reaps its finished children while it runs the round's sleeps)
gone() {
    if [ -n "$BT" ] && [ -z "$BTGONE" ] && ! kill -0 $BT 2>/dev/null; then
        wait $BT 2>/dev/null; BTGONE=$?
        say "== $(cat ${R}/proc/uptime) wcpd ended by itself (exit status $BTGONE): Bluetooth pairing and the translator are off for the rest of the test; its last lines are in wcp-pairing.txt"
        status "$ID8 up=$(upt): wcpd ended by itself (exit status $BTGONE): see wcp-pairing.txt"
        copylogs
    fi
    if [ -n "$AP" ] && [ -z "$APGONE" ] && ! kill -0 $AP 2>/dev/null; then
        wait $AP 2>/dev/null; APGONE=$?
        say "== $(cat ${R}/proc/uptime) hostapd (the Wi-Fi access point) ended by itself (exit status $APGONE); its log is in wcp-wifi.txt"
        status "$ID8 up=$(upt): the Wi-Fi access point ended by itself (exit status $APGONE): see wcp-wifi.txt"
        copylogs
    fi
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
    say "  bluetooth: $($X/wcpd --hci-down hci0 2>&1)"
}

DHCP=
AP=
APGONE=
BTGONE=
copylogs
if [ -z "$PASS" ]; then
    say "== no Wi-Fi password, access point skipped"
elif [ -e ${R}/sys/class/net/wlan0 ]; then
    say "== access point"
    if start_ap a 36 ext || start_ap g 6 ext || start_ap a 36 plain || start_ap g 6 plain; then
        ap_addr
        wcountry "access point up"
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
# again; after it, all three go off; if the radio wakes later within the test's time, they come back.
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
                start_ap $APMODE $CHANNEL $APEXT && ap_addr && ssh_start
            fi
            if [ -n "$WANTBT" ] && [ -e ${R}/sys/class/bluetooth/hci0 ]; then
                $X/rtk-btfw hci0 $X/rtl8821c_fw.bin $X/rtl8821c_config.bin >> "$L" 2>&1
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
    $X/rtk-btfw hci0 $X/rtl8821c_fw.bin $X/rtl8821c_config.bin >> "$L" 2>&1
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
            # The translator (docs/design/translator-design.md): iPhone over Wi-Fi <-> the radio's own CarPlay, which it
            # starts with VMF messages through wcp-vmf (§7a). Its VMF log goes straight to the card.
            echo WCP_TRANSLATE=1
            echo WCP_TRANSLATE_LOG=$T/translate.log
            echo WCP_RADIO_HOOK=vmf
            echo WCP_VMF_HELPER=$X/wcp-vmf
            # (the card only for wcp-audio.txt; the VMF log goes into RAM and onto the card with the other logs)
            echo "WCP_CARD_DIR=$C"
            # Sound: opus is the default since W009 (owner, 17 Dec 2026): over Wi-Fi the iPhone wants AAC/Opus, the
            # radio plays PCM only, so wcpd decodes. A wcp-audio.txt on the card (e.g. "pcm") still decides.
            [ -f "$C/wcp-audio.txt" ] || echo WCP_AUDIO=opus
            echo WCP_VMF_LOG=$T/vmf.log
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
    if [ -x $X/wcp-vmf ]; then
        $X/wcpd --power-watch $T/power $X/wcp-vmf > $T/power.log 2>&1 &
        PW=$!
        say "== standby watcher started (pid $PW); grace time $GRACE s"
    else
        say "== no wcp-vmf: standby cannot be seen in this test"
    fi
    say "pair your iPhone with RCD330 AIR now; this test runs $MIN minutes from the test boot's start (until uptime $ENDT s)"
    status "$ID8 up=$(upt): dongle: Wi-Fi access point $([ -n "$DHCP" ] && echo "up (channel ${CHANNEL:-?})" || echo "NOT up"), Bluetooth $([ -n "$BT" ] && echo "on (RCD330 AIR)" || echo "NOT on"); pairing open until uptime $ENDT s"
    TICK=${TICK:-2}
else
    status "$ID8 up=$(upt): no dongle seen (no wlan0, no hci0): nothing to pair; the test runs on for the load log until uptime $ENDT s"
    say "== no Wi-Fi access point and no Bluetooth (no dongle?): nothing to pair. The test still runs $MIN minutes from the test boot's start (until uptime $ENDT s) for the load log: use the radio as usual (FM, USB music, cable CarPlay)"
    # little to watch between the copies: one sleep per 10 s (the driver CD, wlan0/hci0: built-ins only; fewer
    # processes started while the load is measured)
    TICK=${TICK:-10}
fi
threads "the main loop's start"
n=0
# Rounds of at most 30 s (STEP) until the test's end time (ENDT, uptime); the logs go onto the card at NEXTC (uptime):
# 30 s after the test's start, then every 60 s. ROUNDS (tests only) fixes the number of rounds instead (copies then
# after the 1st round and every 2nd).
NEXTC=$((TB0 + 30)); [ $NEXTC -gt $(uptint) ] || NEXTC=$(( $(uptint) + 1 ))
while [ $n -lt ${ROUNDS:-100000} ]; do
    st=${STEP:-30}
    if [ -z "$ROUNDS" ]; then
        now=$(uptint); rem=$((ENDT - now)); [ $rem -gt 0 ] || break
        [ $rem -lt $st ] && st=$rem
        nc=$((NEXTC - now)); [ $nc -ge 1 ] || nc=1
        [ $nc -lt $st ] && st=$nc
    fi
    tk=$TICK; [ $tk -le $st ] || tk=$st
    s=0
    while [ $s -lt $st ]; do
        sleep $tk; s=$((s+tk))
        power_tick $tk
        wtick $tk
    done
    gone
    [ -f "$C/wcp-ssh-off" ] && ssh_stop "wcp-ssh-off on the card" && SSHWANT=
    # the logs onto the card about 30 s in, then every 60 s (the end copies them again)
    if [ -z "$ROUNDS" ]; then
        [ $(uptint) -ge $NEXTC ] && { copylogs; NEXTC=$(( $(uptint) + 60 )); }
    else
        [ $((n % 2)) = 0 ] && copylogs
    fi
    # The radio's /tmp is a 5 MB RAM disk shared with its own programs (we keep nothing there but one link), and
    # ours holds the logs: stop early if either runs low
    low=
    for d in ${R}/tmp $T; do
        free=$($B df -k $d 2>/dev/null | { read h; read fs tot used avail rest; echo "${avail:-0}"; })
        case "$free" in ''|*[!0-9]*) free=0 ;; esac
        [ "$free" -lt 1024 ] && low="$d has only ${free} KiB free"
    done
    if [ -n "$low" ]; then
        say "== $low: stopping the test early"
        break
    fi
    n=$((n+1))
done
say "== $(cat ${R}/proc/uptime) end of the test"
dtrip "end of the test"
threads "the end of the test"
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
# The unpacked programs go again (about 8 MiB of RAM back; nothing of them runs any more, the kernel modules stay
# loaded). The RAM disk itself stays mounted until power-off: the plug-in bound this boot keeps the stock file's
# alias, its flag and its log there for as long as the radio's CarPlay runs (cable CarPlay included).
say "== RAM: radio's /tmp $($B df -k ${R}/tmp 2>/dev/null | { read _h; read _f _t u a _r; echo "${u:-?} KiB used, ${a:-?} free"; }); ours ($T) $($B df -k $T 2>/dev/null | { read _h; read _f _t u a _r; echo "${u:-?} KiB used, ${a:-?} free"; })"
rm -rf $X
say "== kernel log"; dmesg >> "$L"
endnote "test boot"
cpflush; say "== DONE"
copylogs
status "$ID8 up=$(upt): test ended; logs on this card. For another test: put a fresh wcp-test on the card, then take the card out, wait 20 s and put it back in (unless this boot has the plug-in it is armed: then restart the radio with the two knobs)"
case ",$CARDOPTS," in *,ro,*) mount -o remount,ro "$CARD" 2>/dev/null ;; esac
exit 0
