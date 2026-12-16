#!/bin/sh
# Raises WCPFULL's build number (package/WCPFULL_BUILD) by one. The version mark the radio shows in System information
# is 5614-W<number> (3 digits; pwr_agent keeps at most 9 characters). Run this once before building a WCPFULL that goes
# to the owner with changed contents; build_full.py never raises it by itself (a plain rebuild of the same sources keeps
# its number), but it warns when the payload differs from the one first built under the current number.
set -eu
F=$(cd "$(dirname "$0")/.." && pwd)/package/WCPFULL_BUILD
n=$(sed -n 1p "$F")
case "$n" in [0-9][0-9][0-9]) ;; *) echo "bad build number '$n' in $F" >&2; exit 1 ;; esac
v=${n#0}; v=${v#0}; n=$(printf '%03d' $((v + 1)))   # (leading zeros off: not octal)
[ "$n" != 1000 ] || { echo "build number past 999: the 9-character mark has no room" >&2; exit 1; }
printf '%s\n' "$n" > "$F"   # the payload line goes: the next build records its own
echo "WCPFULL build number now $n (mark 5614-W$n)"
