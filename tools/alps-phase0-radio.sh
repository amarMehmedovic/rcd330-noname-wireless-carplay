#!/bin/sh
# Alps route, Phase 0 (docs/research/alps-route-plan.md §6, owner steps docs/car/alps-phase0-steps.md): the radio-side half of
# tools/alps-phase0.sh. Runs in the radio during a card test, sent over SSH at run time (never installed):
#
#   sh -s -- start <minutes> <group> [group ...]   start the spy: the shipped bus helper /opt/wcp/wcp-vmf listening on
#                                                 the given message groups (read only: the bus copies every message
#                                                 to each listener, the real receivers still get theirs); every line
#                                                 gets the radio's uptime; stops by itself after <minutes> (max 180)
#                                                 or when the card test ends (its "== DONE")
#   sh -s -- mark <text>                          write a note line into the log ("BT off on the iPhone", ...)
#   sh -s -- since <bytes>                        the live log from that byte on (for the laptop's live view)
#   sh -s -- watch                                follow the live log until the spy ends (shell built-ins only)
#   sh -s -- status                               running or not, size of the logs
#   sh -s -- stop                                 stop the spy cleanly (the helper disconnects from the bus)
#   sh -s -- dump                                 print the whole log (the card copy, else the /tmp copy)
#
# Writes only to RAM (/tmp/wcp-alps0, at most 1 MiB: the card test stops itself when /tmp runs low) and to the SD card
# (wcp-alps0.txt next to the card test's logs). Nothing on the radio's flash. Sends nothing on the bus.
# Uses shell built-ins, the radio's sleep/kill/sync/tail and the card test's own busybox; nothing else.
M=/opt/wcp
B=$M/busybox
V=$M/wcp-vmf
D=/tmp/wcp-alps0
T=$D/spy.log
CAP=1048576

card() { # the card test's SD card (the one holding its logs)
    while read -r dev mp _ _ _; do
        case "$dev" in /dev/mmcblk*)
            if [ -f "$mp/wcp-result.txt" ] || [ -f "$mp/wcp-test.used" ]; then echo "$mp"; return; fi ;;
        esac
    done < /proc/mounts
}
up() { read -r u _ < /proc/uptime; echo "$u"; }
running() { [ -f $D/running ]; }
both() { # one line into both logs
    echo "$1" >> $T
    [ -n "$CL" ] && echo "$1" >> "$CL"
}

C=$(card)
CL=; [ -n "$C" ] && CL=$C/wcp-alps0.txt

case "$1" in
start)
    shift
    MIN=$1; shift
    case "$MIN" in ''|*[!0-9]*) echo "start: minutes first"; exit 2 ;; esac
    if [ "$MIN" -lt 1 ] || [ "$MIN" -gt 180 ]; then echo "start: 1 to 180 minutes"; exit 2; fi
    [ $# -ge 1 ] || { echo "start: at least one group"; exit 2; }
    for g in "$@"; do
        case "$g" in ''|*[!0-9]*) echo "start: group '$g' is not a number"; exit 2 ;; esac
        [ "$g" -le 255 ] || { echo "start: group $g > 255"; exit 2; }
    done
    running && { echo "already running (stop first)"; exit 1; }
    [ -x $V ] || { echo "no $V: is WCPFULL installed?"; exit 1; }
    mkdir -p $D || exit 1
    rm -f $D/running $D/stop
    : > $T
    [ -n "$C" ] || echo "no card test SD card found: logging to $T only (copy it before power-off)"
    both "== alps phase 0 spy start, uptime $(up) s, date $(date 2>/dev/null), groups $*, for $MIN min"
    for p in bt media mfid; do
        i=$($B pidof $p 2>/dev/null)
        both "== $p pid: ${i:-not running}"
    done
    i=$($B pidof bt 2>/dev/null)
    [ -n "$i" ] && both "== bt open files: $(for f in "/proc/${i%% *}"/fd/*; do $B readlink "$f"; done 2>/dev/null | $B tr '\n' ' ')"
    [ -r /proc/tty/driver/IMX-uart ] && both "== serial ports: $($B cat /proc/tty/driver/IMX-uart | $B tr '\n' ';')"
    [ -n "$CL" ] && sync
    : > $D/running
    (
        trap '' HUP
        # The helper reads its stdin until "quit": this loop keeps it open until the stop file, the time limit or
        # the end of the card test (wcp-result.txt "== DONE"), checked every 2 s.
        {
            read -r u _ < /proc/uptime; end=$((${u%%.*} + MIN * 60))
            while [ ! -f $D/stop ]; do
                sleep 2
                read -r u _ < /proc/uptime; [ "${u%%.*}" -lt "$end" ] || break
                [ -n "$C" ] && $B grep -q '^== DONE' "$C/wcp-result.txt" 2>/dev/null && break
            done
            echo quit
        } | $V "$@" 2>&1 | {
            n=0; s0=0
            while IFS= read -r l; do
                read -r u _ < /proc/uptime
                [ -n "$CL" ] && echo "$u $l" >> "$CL"
                if [ $n -lt $CAP ]; then
                    echo "$u $l" >> $T; n=$((n + ${#l} + 12))
                    [ $n -lt $CAP ] || echo "$u == the /tmp copy is full ($CAP bytes); the card copy goes on" >> $T
                fi
                s=${u%%.*}
                if [ -n "$CL" ] && [ $((s - s0)) -ge 10 ]; then sync; s0=$s; fi
            done
            : > $D/stop   # the helper ended (or was told to): end the stdin loop too
            both "$(up) == spy ended"
            [ -n "$CL" ] && sync
        }
        rm -f $D/running
    ) < /dev/null > /dev/null 2>&1 &
    n=0; while ! $B grep -qE ' (msg|ready|err) ' $T 2>/dev/null && [ $n -lt 15 ]; do sleep 1; n=$((n+1)); done
    if running && $B grep -q ' ready ' $T 2>/dev/null; then
        echo "spy running on groups $*, for at most $MIN min; live log $T${CL:+, card $CL}"
        $B grep ' ready ' $T | $B head -n 1
    else
        echo "the spy did not start:"; $B cat $T
        : > $D/stop
        exit 1
    fi ;;
mark)
    shift
    [ -d $D ] || { echo "not started"; exit 1; }
    case "$*" in *[!A-Za-z0-9\ .,:+=_-]*) echo "mark: letters, digits, spaces and . , : + = _ - only"; exit 2 ;; esac
    both "$(up) == mark: $*"
    [ -n "$CL" ] && sync
    echo "marked" ;;
since)
    N=${2:-0}
    case "$N" in *[!0-9]*) N=0 ;; esac
    [ -f $T ] || exit 0
    if command -v tail > /dev/null 2>&1; then tail -c +$((N + 1)) $T; else $B cat $T; fi ;;
watch)
    # one open file, read on with built-ins; ends one round after the spy (or when the laptop's side goes away:
    # the next echo then fails)
    [ -f $T ] || { echo "not started"; exit 1; }
    exec 3< $T
    while :; do
        while IFS= read -r l <&3; do echo "$l" || exit 0; done
        running || { while IFS= read -r l <&3; do echo "$l"; done; break; }
        sleep 1
    done ;;
status)
    if running; then echo "running"; else echo "not running"; fi
    echo "live log $T: $($B ls -ln $T 2>/dev/null | { read -r _ _ _ _ s _; echo "${s:-0}"; }) bytes"
    [ -n "$CL" ] && echo "card log $CL: $($B ls -ln "$CL" 2>/dev/null | { read -r _ _ _ _ s _; echo "${s:-0}"; }) bytes" ;;
stop)
    if running; then
        : > $D/stop
        n=0; while [ -f $D/running ] && [ $n -lt 10 ]; do sleep 1; n=$((n+1)); done
        if [ -f $D/running ]; then echo "the spy did not end within 10 s"; exit 1; fi
        echo "stopped"
    else
        echo "was not running"
    fi
    [ -n "$CL" ] && sync ;;
dump)
    if [ -n "$CL" ] && [ -f "$CL" ]; then $B cat "$CL"; elif [ -f $T ]; then $B cat $T; else echo "no log"; exit 1; fi ;;
*)
    echo "usage: start <minutes> <group>... | mark <text> | since <bytes> | watch | status | stop | dump"; exit 2 ;;
esac
