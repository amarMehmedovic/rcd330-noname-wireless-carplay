#!/bin/sh
# WCPFULL (the radio's whole 5614 update plus the wireless files): script/after_app_update.sh of the package.
# 1. The radio's own after_app_update.sh from the update file runs first, unchanged (build_full.py keeps it, byte for
#    byte, as after_app_update.stock.sh next to this file), as its own process, the way the updater would run it.
# 2. Only if it ended with status 0: our files. They are NOT in any folder the updater unpacks (its [file] items opt,
#    etc, usr, mirrorlink, lib/firmware never touch them): they sit in the package under wcp/, which no step of the
#    updater names. So the radio's own files are all in place before any byte of ours is written. This script then
#    a. removes an earlier install's /opt/wcp (the updater has just put the update file's own launch.sh in place, so
#       nothing starts those files any more),
#    b. takes our busybox alone out of the package on the USB stick into /tmp (RAM) and checks its SHA-256: it gives
#       the df and sha256sum this needs (the radio's own busybox is not known to have them),
#    c. measures the free space of the file system holding /opt (the radio's root file system, also /usr and /lib)
#       and goes on only if it holds our files plus a margin (below),
#    d. unpacks wcp/ from the package into /opt/wcp, checks every file against the manifest, and removes /opt/wcp
#       again on any failure,
#    e. only then: WCPTEST8's install steps, word for word (every file checked against the manifest once more, then
#       the two launch.sh lines; build_full.py puts them in below). VERIFIED is set only by those steps.
#    Then the version mark: 5614-WCPF when installed, plain 5614 otherwise.
#    If anything in a-d fails (no package found, too little room, a damaged file), nothing of ours stays in /opt and
#    launch.sh stays the update file's own: the radio is a plain 5614 and System information shows 5614.
# The updater has already put the update file's own /opt/launch.sh in place (so our lines are added to that one) and,
# because the item list holds "opt", deleted /pss1/stdplus.ini. At the next start the radio's rcS copies
# /opt/stdplus.ini to /pss1, so the version mark goes into /opt/stdplus.ini. The updater writes the coding back into
# /opt/stdplus.ini after this script.
# The updater does not look at this script's exit status; it gets the radio's script's.
# Every message goes to the updater's console; a short note also goes onto the USB stick (wcp-install.txt, next to
# the package), so the numbers can be read on a computer afterwards.
# R is only used to test this script off the radio.
case "$0" in */*) D=${0%/*} ;; *) D=. ;; esac
/bin/sh "$D/after_app_update.stock.sh"
ST=$?
echo "WCPFULL: the radio's after_app_update.sh ended with status $ST"
if [ "$ST" != 0 ]; then
    echo "WCPFULL: wireless steps skipped (launch.sh and the version mark left as the update file has them)"
    sync
    exit $ST
fi

# Space: our files take PAYLOAD_KB (every file rounded up to 4 KiB, plus 4 KiB per entry; the radio's UBIFS
# compresses, so they take less). The root file system must have PAYLOAD_KB + MARGIN_KB free before they go on.
# The margin (24 MiB) is for the updater itself at every later update while our files are there: it copies its own
# programs and libraries to /sysupdate/backup on this same file system before it unpacks anything (about 15 MiB
# counted in the emulator's root, plus about 2.7 MiB if the radio's libQtCore is a real file there; the radio's own
# /lib is not known), and writes the coding and its flags after this script. The rest is slack for what is not known.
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

# a. an earlier install's files out (and anything an interrupted earlier run left)
rm -rf "$WD" "$T"
sync
[ -e "$WD" ] && WHY="could not remove the old /opt/wcp"

# b. the package on the stick: the one the updater was given (PACK_NAME), else any it would take; ours if its
#    wcp/busybox is there and has the SHA-256 built in here
PN=
if [ -f ${R}/sysupdate/update_info.ini ]; then
    while IFS= read -r l || [ -n "$l" ]; do
        case "$l" in PACK_NAME=*) PN=${l#PACK_NAME=}; PN=${PN%"$CR"}; break ;; esac
    done < ${R}/sysupdate/update_info.ini
fi
case "$PN" in */*|.|..) PN= ;; esac
if [ -z "$WHY" ]; then
    for p in "$M/$PN" "$M"/*/"$PN" "$M"/std_plus_pss-6.5inch*.tar "$M"/*/std_plus_pss-6.5inch*.tar; do
        [ -f "$p" ] || continue
        rm -rf "$T"
        mkdir -p "$T/wcp" || break
        tar -xvf "$p" wcp/busybox -C "$T" > /dev/null 2>&1
        [ -f "$TBB" ] || continue
        chmod 755 "$TBB"
        [ "$(tsha "$TBB")" = "$BB_SHA" ] && { PKG=$p; break; }
    done
    [ -n "$PKG" ] || WHY="no package with our files found under /sysupdate/mntPoint (or its busybox is damaged)"
fi
[ -z "$PKG" ] || say "package $PKG"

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
    say "installed: /opt/wcp and the two launch.sh lines; version mark 5614-WCPF"
else
    [ -n "$WHY" ] || WHY="the install steps did not confirm the files"
    say "NOT installed: $WHY. The radio stays a plain 5614 (version mark 5614, launch.sh the update file's own)."
fi
# the note on the stick (best effort: a read-only or full stick changes nothing)
[ -z "$PKG" ] || { printf '%s' "$NOTE" > "${PKG%/*}/wcp-install.txt"; } 2>/dev/null
# Version mark (System information): CUSTM_PQ/MQB 5614 -> 5614-WCPF (plain 5614 if our files are not installed, see
# VERIFIED above; pwr_agent reads them into 10-byte fields, so 9 characters at most), and AP_VER back from the
# package's 7.4.0.4 (a different version, so the updater's menu accepts the package) to the radio's 7.4.0.3. Only
# those three lines change; the file's line endings are kept. /pss1/stdplus.ini is only there if the updater could
# not delete it; then it is the one the radio keeps, and it gets the same mark.
V=5614-WCPF; [ -n "$VERIFIED" ] || V=5614
for P in ${R}/opt/stdplus.ini ${R}/pss1/stdplus.ini; do
    [ -f $P ] && grep -q '^CUSTM_PQ=5614' $P || continue
    grep -qE "^CUSTM_PQ=$V$CR?\$" $P && ! grep -q '^AP_VER=7\.4\.0\.4' $P && continue
    rm -f $P.new
    cp -p $P $P.new &&
    while IFS= read -r l || [ -n "$l" ]; do
        e=; case "$l" in *"$CR") e=$CR; l=${l%"$CR"} ;; esac    # keep the file's line endings (\r\n or \n)
        case "$l" in
            CUSTM_PQ=5614|CUSTM_PQ=5614-WCPT|CUSTM_PQ=5614-WCP8|CUSTM_PQ=5614-WCPF) l=CUSTM_PQ=$V ;;
            CUSTM_MQB=5614|CUSTM_MQB=5614-WCPT|CUSTM_MQB=5614-WCP8|CUSTM_MQB=5614-WCPF) l=CUSTM_MQB=$V ;;
            AP_VER=7.4.0.4) l=AP_VER=7.4.0.3 ;;
        esac
        printf '%s%s\n' "$l" "$e"
    done < $P > $P.new &&
    [ "$(grep -c '' $P)" = "$(grep -c '' $P.new)" ] &&
    [ "$(grep -v -e '^CUSTM_' -e '^AP_VER=' $P)" = "$(grep -v -e '^CUSTM_' -e '^AP_VER=' $P.new)" ] &&
    grep -qE "^CUSTM_PQ=$V$CR?\$" $P.new &&
    { sync; mv $P.new $P; }
    rm -f $P.new
done
sync
exit 0
