#!/bin/bash
# Emulator only. Boots the whole radio N times and checks that the stock 5614 screen redraws:
# per boot it waits for the first frame plus a settle time, takes a screenshot, turns the tuning knob
# (VIP "ENC TUNE 2"), waits, takes another screenshot, and keeps the console log.
# Run on the Mac (needs Docker and the rcd330-build image/volume):
#
#   test/full-emulator/hmi-screen/boot_test.sh [boots] [settle seconds]
#
# Output: build/shots/boot<N>-{before,after}.png and boot<N>.log
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
N=${1:-3}
SETTLE=${2:-45}
OUT=$ROOT/build/shots
mkdir -p "$OUT"
shot() { docker exec rcd330-emu python3 /work/scripts/emulator/emulator-screenshot.py "/tmp/$1.png" >/dev/null 2>&1
         docker cp "rcd330-emu:/tmp/$1.png" "$OUT/$1.png" >/dev/null 2>&1; }
for i in $(seq 1 "$N"); do
    docker rm -f rcd330-emu >/dev/null 2>&1 || true
    docker run -d --name rcd330-emu -p 127.0.0.1:5900:5900 -p 127.0.0.1:4444:4444 \
        -v "$ROOT":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro rcd330-build \
        scripts/emulator/run-emulator.sh --qmp /tmp/qmp.sock >/dev/null 2>&1
    t=0
    until docker logs rcd330-emu 2>&1 | grep -q "eglSwapBuffers #1"; do
        sleep 5; t=$((t + 5)); [ $t -lt 400 ] || { echo "boot $i: no first frame after 400 s"; break; }
    done
    sleep "$SETTLE"
    shot "boot$i-before"
    docker exec rcd330-emu python3 -c 'import socket,time
s=socket.create_connection(("127.0.0.1",4444)); s.sendall(b"ENC TUNE 2\n"); time.sleep(0.5)' >/dev/null 2>&1 || true
    sleep 6
    shot "boot$i-after"
    docker logs rcd330-emu > "$OUT/boot$i.log" 2>&1
    if cmp -s "$OUT/boot$i-before.png" "$OUT/boot$i-after.png"; then r="NO CHANGE after knob"; else r="redrew after knob"; fi
    echo "boot $i: $r; pages: $(grep -o 'ShowPage [0-9]*' "$OUT/boot$i.log" | awk '{print $2}' | tr '\n' ' ')"
done
docker rm -f rcd330-emu >/dev/null 2>&1 || true
