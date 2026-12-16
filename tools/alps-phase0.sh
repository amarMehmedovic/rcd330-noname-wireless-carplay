#!/bin/bash
# Alps route, Phase 0 (docs/research/alps-route-plan.md §6): listen to the radio's own Bluetooth program on the radio's message
# bus while the iPhone reconnects, from the laptop, over SSH, during a WCPFULL card test. Owner steps:
# docs/car/alps-phase0-steps.md. No package change: the radio-side half (tools/alps-phase0-radio.sh) is sent over SSH at
# each call and runs from RAM; it only listens, and writes only to /tmp and the SD card.
#
#   tools/alps-phase0.sh                     start the spy, live view; type a note + Enter to mark the log
#                                            ("BT off 1"); Ctrl-C (or end of input) stops it and fetches the log
#   tools/alps-phase0.sh --minutes 45        spy time limit in the radio (default 15, max 180; it also
#                                            ends with the card test)
#   tools/alps-phase0.sh --host <address>    default 192.168.43.1 (the dongle's access point)
#   tools/alps-phase0.sh --groups "G G ..."  message groups (default: build/re/alps/phase0-groups.txt, not in the repo)
#   tools/alps-phase0.sh --cmd-sock <sock>   emulator rehearsal: the native emulator's command channel instead of SSH
#   tools/alps-phase0.sh stop|status|fetch   only that step (e.g. after the laptop lost the Wi-Fi)
# Output: build/alps-phase0/<date>/ (live.txt as seen, radio-log.txt = the radio's own copy, summary.txt).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RADIO=$ROOT/tools/alps-phase0-radio.sh
HOST=192.168.43.1
MIN=15
GROUPS_=
SOCK=
CMD=run
LABELS=$ROOT/build/re/alps/phase0-labels.txt
while [ $# -gt 0 ]; do
    case "$1" in
    --host) HOST=${2:?}; shift ;;
    --minutes) MIN=${2:?}; shift ;;
    --groups) GROUPS_=${2:?}; shift ;;
    --cmd-sock) SOCK=${2:?}; shift ;;
    stop|status|fetch) CMD=$1 ;;
    -h|--help) sed -n 2,17p "$0"; exit 0 ;;
    *) echo "unknown argument $1 (--help)" >&2; exit 1 ;;
    esac
    shift
done
case "$MIN" in ''|*[!0-9]*) echo "--minutes: a number" >&2; exit 1 ;; esac
case "$HOST" in *[!A-Za-z0-9.:-]*) echo "--host: an address" >&2; exit 1 ;; esac
if [ -z "$GROUPS_" ] && [ -f "$ROOT/build/re/alps/phase0-groups.txt" ]; then
    GROUPS_=$(grep -v '^#' "$ROOT/build/re/alps/phase0-groups.txt" | head -1)
fi
OUT=$ROOT/build/alps-phase0/$(date +%Y-%m-%d_%H%M%S)
KH=$HOME/.ssh/known_hosts_rcd330

radio() { # run one radio-side step
    if [ -n "$SOCK" ]; then
        GUEST_TIMEOUT=120 python3 -I "$ROOT/scripts/desk-test/guest.py" --sock "$SOCK" script "$RADIO" "$@"
    else
        ssh -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o BatchMode=yes \
            -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KH" "root@$HOST" sh -s -- "$@" < "$RADIO"
    fi
}
label() { # live lines: laptop time first, and a name for known group/message pairs (gitignored legend, if present)
    python3 -I -u -c '
import sys, time
names = {}
try:
    for l in open(sys.argv[1]):
        f = l.split(None, 2)
        if len(f) == 3 and not l.startswith("#"):
            names[(f[0], f[1])] = f[2].strip()
except OSError:
    pass
last, hid = {}, 0
for l in sys.stdin:
    l = l.rstrip("\n"); f = l.split()
    if len(f) > 3 and f[1] == "msg":
        k = (f[2], f[3])
        if last.get(k) == f[4:]:   # the same message as last time: only in the logs, not on the screen
            hid += 1
            continue
        last[k] = f[4:]
    n = names.get((f[2], f[3])) if len(f) > 3 and f[1] == "msg" else None
    more = f" ({hid} repeats hidden)" if hid else ""
    hid = 0
    print(time.strftime("%H:%M:%S"), l + ("   <- " + n if n else "") + more, flush=True)
' "$LABELS"
}
fetch() {
    mkdir -p "$OUT"
    if radio dump > "$OUT/radio-log.txt"; then echo "radio's log: $OUT/radio-log.txt ($(grep -c '' "$OUT/radio-log.txt") lines)"
    else echo "could not fetch the radio's log (it stays on the SD card as wcp-alps0.txt)"; fi
    python3 -I - "$OUT/radio-log.txt" "$LABELS" > "$OUT/summary.txt" <<'EOF' || true
import re, sys
names = {}
try:
    for l in open(sys.argv[2]):
        f = l.split(None, 2)
        if len(f) == 3 and not l.startswith('#'):
            names[(f[0], f[1])] = f[2].strip()
except OSError:
    pass
count, first, last, notes = {}, {}, {}, []
for l in open(sys.argv[1], errors='replace'):
    f = l.split()
    if len(f) >= 5 and f[1] == 'msg':
        k = (f[2], f[3]); count[k] = count.get(k, 0) + 1; first.setdefault(k, f[0]); last[k] = f[0]
    elif '==' in l:
        notes.append(l.rstrip())
print('Notes and marks (radio uptime in s):')
print('\n'.join('  ' + n for n in notes))
print('\nMessages per group and id: count, first and last uptime, name (if known)')
for k in sorted(count, key=lambda k: (int(k[0]), int(k[1]))):
    print(f'  {k[0]:>3} {k[1]:>3}  {count[k]:5}  {first[k]:>9} {last[k]:>9}  {names.get(k, "")}')
EOF
    echo "summary: $OUT/summary.txt"
}

case "$CMD" in
stop) radio stop; exit ;;
status) radio status; exit ;;
fetch) fetch; exit ;;
esac
[ -n "$GROUPS_" ] || { echo "no groups: --groups \"G G ...\" (the list is in build/re/alps/phase0-groups.txt on the build Mac)" >&2; exit 1; }
for g in $GROUPS_; do
    case "$g" in ''|*[!0-9]*) echo "group '$g' is not a number" >&2; exit 1 ;; esac
    [ "$g" -le 255 ] || { echo "group $g > 255" >&2; exit 1; }
done
mkdir -p "$OUT"
echo "starting the spy in the radio (groups $GROUPS_, at most $MIN min) ..."
# shellcheck disable=SC2086  # the group list is meant to be split into words
radio start "$MIN" $GROUPS_
W=
stop_all() {
    trap - INT TERM EXIT
    [ -z "$W" ] || { kill "$W" 2>/dev/null || true; wait "$W" 2>/dev/null || true; }
    echo; echo "stopping the spy ..."
    radio stop || echo "stop failed; the spy ends by itself after $MIN min"
    fetch
}
trap stop_all EXIT
trap 'exit 130' INT TERM
if [ -n "$SOCK" ]; then   # emulator: poll the live log
    (   N=0
        while :; do
            sleep 3
            radio since "$N" > "$OUT/.part" 2>/dev/null || continue
            S=$(wc -c < "$OUT/.part" | tr -d ' ')
            [ "$S" -gt 0 ] || continue
            N=$((N + S)); label < "$OUT/.part" | tee -a "$OUT/live.txt"
        done ) &
else                      # car: follow it over one SSH connection
    ( radio watch | label | tee -a "$OUT/live.txt" ) &
fi
W=$!
echo "live view below. Type a note and press Enter to mark the log (e.g. \"BT off 1\"); Ctrl-C to stop."
while IFS= read -r note; do
    [ -n "$note" ] || continue
    # over SSH the radio's shell reads the words again: only plain characters
    case "$note" in *[!A-Za-z0-9\ .,:+=_-]*) echo "(mark not sent: use letters, digits, spaces and . , : + = _ - only)"; continue ;; esac
    radio mark "$note" > /dev/null && echo "$(date +%H:%M:%S) == mark: $note" >> "$OUT/live.txt"
done
