#!/bin/sh
# WCPFULL (the radio's whole 5614 update plus the wireless files): script/after_app_update.sh of the package.
# 1. The radio's own after_app_update.sh from the update file runs first, unchanged (build_full.py keeps it, byte for
#    byte, as after_app_update.stock.sh next to this file), as its own process, the way the updater would run it.
# 2. Only if it ended with status 0: our files. They are NOT in any folder the updater unpacks (its [file] items opt,
#    etc, usr, mirrorlink, lib/firmware never touch them): they sit in the package under wcp/, which no step of the
#    updater names. So the radio's own files are all in place before any byte of ours is written. This script then
#    a. takes our busybox alone out of the package on the USB stick into /tmp (RAM, about 260 KiB of the radio's 5 MB
#       /tmp; nothing else of ours is ever put there) and checks its SHA-256: it gives the df and sha256sum this needs
#       (the radio's own busybox is not known to have them),
#    b. removes an earlier install's /opt/wcp (the updater has just put the update file's own launch.sh in place, so
#       nothing starts those files any more),
#    c. measures the free space of the file system holding /opt (the radio's root file system, also /usr and /lib)
#       and goes on only if it holds our files plus a margin (below),
#    d. unpacks wcp/ from the package into /opt/wcp, checks every file against the manifest, and removes /opt/wcp
#       again on any failure,
#    e. only then: WCPTEST8's install steps, word for word (every file checked against the manifest once more, then
#       the two launch.sh lines; build_full.py puts them in below). VERIFIED is set only by those steps.
#    Then the version mark: 5614-W<build number> when installed (e.g. 5614-W004; the number goes up with every new
#    WCPFULL build), plain 5614 otherwise.
#    If anything in a-d fails (no package found, too little room, a damaged file), nothing of ours stays in /opt and
#    launch.sh stays the update file's own: the radio is a plain 5614 and System information shows 5614.
# The updater has already put the update file's own /opt/launch.sh in place (so our lines are added to that one) and,
# because the item list holds "opt", deleted /pss1/stdplus.ini. At the next start the radio's rcS copies
# /opt/stdplus.ini to /pss1, so the version mark goes into /opt/stdplus.ini. The updater writes the coding back into
# /opt/stdplus.ini after this script.
# The updater does not look at this script's exit status; it gets the radio's script's.
# Every message goes to the updater's console; a short note also goes onto the USB stick (wcp-install.txt, next to
# the package), so the numbers can be read on a computer afterwards.
# The note also gets a "== system" part on every path (installed, not installed, the radio's script failed): a
# read-only look at the radio (memory, flash layout and free space, versions, tools, device nodes, kernel log). It
# only reads /proc, /sys and a fixed list of stdplus.ini keys, stats device nodes without opening them, has a time
# limit per command (3 s) and for the whole (10 s), is cut at 64 KiB, and changes nothing about the install.
# R is only used to test this script off the radio.
case "$0" in */*) D=${0%/*} ;; *) D=. ;; esac
read UP0 _r < ${R}/proc/uptime
/bin/sh "$D/after_app_update.stock.sh"
ST=$?
read UP1 _r < ${R}/proc/uptime
echo "WCPFULL: the radio's after_app_update.sh ended with status $ST"

# Space: our files take PAYLOAD_KB on flash (every file rounded up to 4 KiB, plus 4 KiB per entry): the scripts,
# busybox, the plug-in and programs.tar.xz, which holds everything else compressed (run.sh unpacks it into RAM for a
# card test, never onto flash). The root file system must have PAYLOAD_KB + MARGIN_KB free before they go on.
# Measured on the owner's radio after a whole 5614 update (15 Dec 2026): 31452 KiB free.
# The margin (24 MiB) is for the updater itself at every later update while our files are there: it copies its own
# programs and libraries to /sysupdate/backup on this same file system before it unpacks anything (about 15 MiB
# counted in the emulator's root, plus about 2.7 MiB if the radio's libQtCore is a real file there; the radio's own
# /lib is not known), and writes the coding and its flags after this script. The rest is slack for what is not known.
BUILD=@BUILD@
PAYLOAD_KB=@PAYLOAD_KB@
MARGIN_KB=24576
BB_SHA=@BUSYBOX_SHA256@
P_MAN_SHA=@MANIFEST_SHA256@
P_MAN_LINES=@MANIFEST_LINES@
WD=${R}/opt/wcp
T=${R}/tmp/wcp-install
M=${R}/sysupdate/mntPoint
CR=$(printf '\r')
INSTALLED=
VERIFIED=
WHY=
AV=
PKG=
say() { echo "WCPFULL: $*"; NOTE="$NOTE$*
"; }
NOTE=
TBB=$T/wcp/busybox
tsha() { s=$($TBB sha256sum "$1" 2>/dev/null) && echo "${s%% *}"; }

# a. the package on the stick: the one the updater was given (PACK_NAME), else any it would take; ours if its
#    wcp/busybox is there and has the SHA-256 built in here
PN=
if [ -f ${R}/sysupdate/update_info.ini ]; then
    while IFS= read -r l || [ -n "$l" ]; do
        case "$l" in PACK_NAME=*) PN=${l#PACK_NAME=}; PN=${PN%"$CR"}; break ;; esac
    done < ${R}/sysupdate/update_info.ini
fi
case "$PN" in */*|.|..) PN= ;; esac
rm -rf "$T"
for p in "$M/$PN" "$M"/*/"$PN" "$M"/std_plus_pss-6.5inch*.tar "$M"/*/std_plus_pss-6.5inch*.tar; do
    [ -f "$p" ] || continue
    rm -rf "$T"
    mkdir -p "$T/wcp" || break
    tar -xvf "$p" wcp/busybox -C "$T" > /dev/null 2>&1
    [ -f "$TBB" ] || continue
    chmod 755 "$TBB"
    [ "$(tsha "$TBB")" = "$BB_SHA" ] && { PKG=$p; break; }
done
[ -n "$PKG" ] || { WHY="no package with our files found under /sysupdate/mntPoint (or its busybox is damaged)"; rm -rf "$T"; }
[ -z "$PKG" ] || say "package $PKG"
say "WCPFULL build W$BUILD (version mark 5614-W$BUILD when installed)"

# The "== system" part of the note (see the top). Read-only. With our checked busybox each command runs under its
# "timeout" (3 s, KILL); without it (no package found) only the parts the shell reads itself are collected. The whole
# runs in the background and is killed after 10 s; what it wrote until then is kept (64 KiB at most).
lim() { "$TBB" timeout -s KILL 3 "$@" 2>&1; }
show() { [ -r "$1" ] && { echo "-- $1"; while IFS= read -r l || [ -n "$l" ]; do printf '%s\n' "${l%"$CR"}"; done < "$1"; }; }
one() { l=; [ -r "$1" ] && read -r l < "$1" 2>/dev/null; printf '%s' "$l"; }
# What run.sh kept in /opt/wcp/state since the install (one-boot marker, the last watcher's boot id, the history of
# every boot: starts, cards seen, arming, bind, tests). Read with the shell alone (no command that could hang), before
# step b removes the old /opt/wcp. At most 12 KiB of the history (run.sh keeps it at about 8).
state() {
    echo "-- /opt/wcp/state (run.sh's history since the last install; removed with the old /opt/wcp below)"
    [ -d ${R}/opt/wcp/state ] || { echo "(no /opt/wcp/state)"; return 0; }
    for f in ${R}/opt/wcp/state/*; do
        [ -f "$f" ] || continue
        echo "- ${f##*/}:"
        n=0; while IFS= read -r l || [ -n "$l" ]; do n=$((n+${#l}+1)); [ $n -le 12288 ] || { echo "(cut)"; break; }; printf '%s\n' "$l"; done < "$f"
    done
}
sysreport() {
    read u _r < ${R}/proc/uptime
    echo "uptime: script start $UP0 s, after the radio's own script (status $ST) $UP1 s, report $u s"
    echo "date: $(lim date)"
    for f in version cmdline meminfo cpuinfo mtd mounts modules; do show ${R}/proc/$f; done
    echo "-- df -k"
    for d in / /opt /pss1 /pss2 /tmp /sysupdate; do echo "$d: $(lim "$TBB" df -P -k ${R}$d | "$TBB" tail -n 1)"; done
    echo "-- ubi"
    for d in ${R}/sys/class/ubi/ubi*; do
        [ -d "$d" ] || continue
        o="${d##*/}:"
        for k in name type data_bytes reserved_ebs usable_eb_size volumes_count total_eraseblocks avail_eraseblocks eraseblock_size \
                 reserved_for_bad bad_peb_count max_ec min_io_size mtd_num; do
            [ -r "$d/$k" ] && o="$o $k=$(one "$d/$k")"
        done
        echo "$o"
    done
    # our one-boot marker and its folder (16 Dec 2026: the first car test's boot 2 did not bind; update mode never
    # runs launch.sh, so this is what the earlier boots left). Read only; nothing here deletes it.
    echo "-- /pss2 (the one-boot marker's place until the watch build)"
    lim "$TBB" ls -la ${R}/pss2 ${R}/pss2/wcp | "$TBB" head -n 40
    if [ -e ${R}/pss2/wcp/bind-next-boot ]; then echo "marker: [$(one ${R}/pss2/wcp/bind-next-boot)]"; else echo "marker: none"; fi
    state
    echo "-- du -sk"
    for d in /sysupdate/system /sysupdate/backup; do [ -e ${R}$d ] && echo "$(lim "$TBB" du -sk ${R}$d | "$TBB" tail -n 1)" || echo "$d: not there"; done
    for f in /opt/stdplus.ini /pss1/stdplus.ini; do
        [ -r ${R}$f ] || { echo "-- $f: not there"; continue; }
        echo "-- $f (listed keys only)"
        while IFS= read -r l || [ -n "$l" ]; do
            l=${l%"$CR"}
            k=${l%%[ =]*}                      # the key (the radio writes "KEY=value" and "KEY = value")
            case "$l" in '['*']') k=AP_VER ;; *=*) ;; *) k= ;; esac
            case "$k" in
                AP_VER|CUSTM_PQ|CUSTM_MQB|UIMAGE_VER|UBOOT_VER|BT_VER|VIPBL_VER|VIPAP_VER|PLAT|BRAND|CANSPEED|PARTSTR|BT|CODINGS|RVC) printf '%s\n' "$l" ;;
            esac
        done < ${R}$f
    done
    show ${R}/sysupdate/flag.ini; show ${R}/sysupdate/update_info.ini
    echo "-- tools"
    for t in tar xz unxz gunzip gzip sha256sum md5sum timeout sleep reboot mount umount df du dd find awk sed head tail busybox; do
        o="$t:"
        for d in /bin /sbin /usr/bin /usr/sbin; do
            if [ -L ${R}$d/$t ]; then o="$o $d/$t -> $(lim "$TBB" readlink ${R}$d/$t)"; elif [ -e ${R}$d/$t ]; then o="$o $d/$t"; fi
        done
        echo "$o"
    done
    for b in /bin/busybox /sbin/busybox /usr/bin/busybox; do
        [ -x ${R}$b ] && [ ! -L ${R}$b ] && { echo "$b version: $(lim ${R}$b < /dev/null 2>/dev/null | "$TBB" head -n 1 | "$TBB" head -c 200)"
                                               echo "$b --list: $(lim ${R}$b --list < /dev/null | "$TBB" head -c 3000 | "$TBB" tr '\n' ' ')"; break; }
    done
    echo "-- devices (names and types only; nothing is opened)"
    lim "$TBB" ls -ld ${R}/dev/i2c-2 ${R}/dev/ttymxc4 ${R}/dev/ptmx ${R}/dev/pts ${R}/dev/ptyp* ${R}/dev/ttyp* ${R}/dev/mtd* ${R}/dev/ubi* | "$TBB" head -c 6000
    echo "-- usb"
    for d in ${R}/sys/bus/usb/devices/*; do
        [ -r "$d/idVendor" ] && echo "${d##*/}: $(one "$d/idVendor"):$(one "$d/idProduct") speed $(one "$d/speed") $(one "$d/product")"
    done
    echo "-- dmesg (last 60 lines)"
    lim dmesg > "$T/dm.txt"; "$TBB" tail -n 60 "$T/dm.txt"; rm -f "$T/dm.txt"
    read u _r < ${R}/proc/uptime
    echo "-- report done at $u s"
}
SYS=
if [ -n "$PKG" ]; then
    ( sysreport ) > "$T/sys.txt" 2>&1 &
    RP=$!
    ( sleep 10; kill -9 $RP 2>/dev/null ) > /dev/null 2>&1 &
    RW=$!
    wait $RP 2>/dev/null
    kill $RW 2>/dev/null
    SYS=$("$TBB" head -c 65536 "$T/sys.txt" 2>/dev/null)
    rm -f "$T/sys.txt" "$T/dm.txt"
else
    # no busybox of ours: only what the shell reads by itself (no command that could hang)
    SYS="uptime: script start $UP0 s, after the radio's own script (status $ST) $UP1 s
(no checked busybox: short report)
$(for f in version cmdline meminfo mtd mounts; do show ${R}/proc/$f; done 2>&1)
$(state 2>&1)"
fi
# Version mark (System information): CUSTM_PQ/MQB 5614 or any earlier mark of ours (5614-WCPT/WCP8/WCPF, 5614-W<nnn>)
# -> 5614-W<this build> (plain 5614 if our files are not installed, see VERIFIED above; pwr_agent reads them into
# 10-byte fields, so 9 characters at most). AP_VER: the package's 7.4.0.4 (or the radio's 7.4.0.3) -> 7.4.0.5 (W007).
# The updater's menu refuses a package whose AP_VER equals the radio's; with 7.4.0.5 on the radio both the plain VW
# 5614 update (7.4.0.3: the way back to stock) and any WCPFULL (7.4.0.4, the same build again too) are accepted.
# Nothing else in the radio's software compares AP_VER (pwr_agent only passes the four numbers on). Only those three
# lines change; the file's line endings are kept. /pss1/stdplus.ini is only there if the updater could not delete
# it; then it is the one the radio keeps (the updater copies it over /opt/stdplus.ini before it compares), and it
# gets the same changes.
marks() { # $1 = the version mark
    for P in ${R}/opt/stdplus.ini ${R}/pss1/stdplus.ini; do
        [ -f $P ] && grep -q '^CUSTM_PQ=5614' $P || continue
        grep -qE "^CUSTM_PQ=$1$CR?\$" $P && grep -qE "^AP_VER=7\.4\.0\.5$CR?\$" $P && continue
        rm -f $P.new
        cp -p $P $P.new &&
        while IFS= read -r l || [ -n "$l" ]; do
            e=; case "$l" in *"$CR") e=$CR; l=${l%"$CR"} ;; esac    # keep the file's line endings (\r\n or \n)
            case "$l" in
                CUSTM_PQ=5614|CUSTM_PQ=5614-W*) l=CUSTM_PQ=$1 ;;
                CUSTM_MQB=5614|CUSTM_MQB=5614-W*) l=CUSTM_MQB=$1 ;;
                AP_VER=7.4.0.3|AP_VER=7.4.0.4) l=AP_VER=7.4.0.5 ;;
            esac
            printf '%s%s\n' "$l" "$e"
        done < $P > $P.new &&
        [ "$(grep -c '' $P)" = "$(grep -c '' $P.new)" ] &&
        [ "$(grep -v -e '^CUSTM_' -e '^AP_VER=' $P)" = "$(grep -v -e '^CUSTM_' -e '^AP_VER=' $P.new)" ] &&
        grep -qE "^CUSTM_PQ=$1$CR?\$" $P.new &&
        grep -qE "^AP_VER=7\.4\.0\.5$CR?\$" $P.new &&
        { sync; mv $P.new $P; }
        rm -f $P.new
    done
    sync
}
note() { # the note on the stick (best effort: a read-only or full stick changes nothing)
    read UP2 _r < ${R}/proc/uptime
    [ -z "$PKG" ] || { printf '%s== system (read-only report; this file is yours: it names your radio, do not post it publicly)\n%s\nuptime at the end: %s s\n' "$NOTE" "$SYS" "$UP2" > "${PKG%/*}/wcp-install.txt"; } 2>/dev/null
}
if [ "$ST" != 0 ]; then
    say "the radio's after_app_update.sh ended with status $ST: wireless steps skipped (launch.sh and the version mark left as the update file has them; AP_VER 7.4.0.5)"
    note
    rm -rf "$T"
    marks 5614
    exit $ST
fi

# b. an earlier install's files out (whatever happens next: nothing starts them any more)
rm -rf "$WD"
sync
[ -e "$WD" ] && WHY="could not remove the old /opt/wcp"

# c. free space on the file system that holds /opt (1 KiB blocks, "Available" column)
if [ -z "$WHY" ]; then
    AV=$($TBB df -P -k "${R}/opt" 2>/dev/null | { read -r _h; read -r _f _b _u a _r; echo "$a"; })
    case "$AV" in ''|*[!0-9]*) WHY="free space could not be read"; AV= ;; esac
fi
if [ -z "$WHY" ]; then
    say "free on the root file system: $AV KiB; needed: $((PAYLOAD_KB + MARGIN_KB)) KiB (files $PAYLOAD_KB + margin $MARGIN_KB)"
    [ "$AV" -ge $((PAYLOAD_KB + MARGIN_KB)) ] || WHY="too little room on the root file system"
fi

# d. our files into /opt/wcp, every one checked; on any failure all of /opt/wcp goes again
if [ -z "$WHY" ]; then
    mkdir -p "$WD" && tar -xvf "$PKG" wcp -C "${R}/opt" > /dev/null 2>&1 || WHY="unpacking wcp/ from the package failed"
    sync
fi
if [ -z "$WHY" ]; then
    SM=$WD/MANIFEST.sha256
    ok=
    if [ -f "$SM" ] && [ "$(tsha "$SM")" = "$P_MAN_SHA" ] && [ "$(grep -c '' "$SM")" = "$P_MAN_LINES" ]; then
        n=0; bad=
        while read -r h f; do
            n=$((n+1))
            case "$f" in ''|/*|*..*) bad=1; break ;; esac
            { [ -f "$WD/$f" ] && [ "$(tsha "$WD/$f")" = "$h" ]; } || { bad=1; break; }
        done < "$SM"
        [ -z "$bad" ] && [ "$n" = "$P_MAN_LINES" ] && ok=1
    fi
    [ -n "$ok" ] || WHY="a file of ours arrived damaged or short"
fi
if [ -z "$WHY" ]; then
    INSTALLED=1
else
    rm -rf "$WD"
    sync
fi
rm -rf "$T"

# e. the install steps (as a function: run only when told below)
wcp_steps() {
@WCPTEST8_INSTALL_STEPS@
}
# For files unpacked and checked just now. Without them, and with no /opt/wcp left, the steps find no manifest and
# only take any line of ours out of launch.sh (the updater has just put the update file's own launch.sh there, so
# normally there is none); their messages about the missing files are not shown.
if [ -n "$INSTALLED" ]; then
    wcp_steps
elif [ ! -e "$WD" ]; then
    wcp_steps > /dev/null 2>&1
fi
if [ -n "$VERIFIED" ]; then
    say "installed: /opt/wcp and the two launch.sh lines; version mark 5614-W$BUILD"
else
    [ -n "$WHY" ] || WHY="the install steps did not confirm the files"
    say "NOT installed: $WHY. The radio stays a plain 5614 (version mark 5614, launch.sh the update file's own)."
fi
note
# Version mark and AP_VER (marks(), above)
V=5614-W$BUILD; [ -n "$VERIFIED" ] || V=5614
marks $V
sync
exit 0
