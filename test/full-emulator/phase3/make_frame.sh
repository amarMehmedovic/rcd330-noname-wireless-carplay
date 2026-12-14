#!/bin/bash
# EMULATOR ONLY. Makes build/phase3/frame.h264: three 800x480 H.264 pictures, IDR + 2 P (baseline, Annex B), for
# apclient (emu3.sh puts it into the test layer as /opt/phase3/frame.h264). Run inside the build container:
#   docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -w /work rcd330-build \
#       test/full-emulator/phase3/make_frame.sh
# Uses Ubuntu's x264 package (installed into the throw-away container only). The picture is a test
# pattern drawn here; the binary stays in the git-ignored build/ folder.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
OUT=$ROOT/build/phase3/frame.h264
mkdir -p "$(dirname "$OUT")"
command -v x264 >/dev/null || { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq x264 >/dev/null; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
python3 -I - "$T/in.y4m" <<'EOF'
import sys
W, H = 800, 480
bars = [(235,128,128),(210,16,146),(170,166,16),(145,54,34),(106,202,222),(81,90,240),(41,240,110),(16,128,128)]
def picture(shift):   # the bars move right by `shift` pixels, so the P pictures carry real motion
    y = bytearray(); u = bytearray(); v = bytearray()
    for row in range(H):
        for col in range(W):
            c = (col - shift) % W
            y.append(bars[c * 8 // W][0] if row < H * 3 // 4 else (col * 255 // W))
    for row in range(H // 2):
        for col in range(W // 2):
            c = (col * 2 - shift) % W
            b = bars[c * 8 // W] if row * 2 < H * 3 // 4 else (0, 128, 128)
            u.append(b[1]); v.append(b[2])
    return bytes(y) + bytes(u) + bytes(v)
with open(sys.argv[1], 'wb') as f:
    f.write(b'YUV4MPEG2 W800 H480 F30:1 Ip A1:1 C420jpeg\n')
    for k in range(3):
        f.write(b'FRAME\n' + picture(16 * k))
EOF
x264 --quiet --profile baseline --level 3.1 --preset veryfast --keyint 30 --no-scenecut --frames 3 -o "$OUT" "$T/in.y4m"
ls -l "$OUT"
