#!/bin/bash
# Runs the whole radio in the emulator (after scripts/emulator/build-emulator.sh), inside the build container,
# with the screen on VNC port 5900 and the VIP control port 4444 open to the Mac, and the QEMU
# monitor on /tmp/mon.sock (for scripts/emulator/emulator-screenshot.py). Start the container with
#   -p 127.0.0.1:5900:5900 -p 127.0.0.1:4444:4444
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT/build/emulator/rcd330-fw"
rm -f /tmp/mon.sock
# The upstream script starts QEMU with "&" from a non-interactive shell, so bash gives it /dev/null as stdin
# and nothing typed in this terminal reaches the radio's console shell. Run a copy that keeps stdin (<&0).
sed 's|^\( *\)"\${QEMU_CMD\[@\]}" &$|\1"${QEMU_CMD[@]}" <\&0 \&|' tools/run_rcd330.sh > tools/run_rcd330_tty.sh
chmod +x tools/run_rcd330_tty.sh
RCD330_VNC=1 RCD330_BIND=0.0.0.0 exec ./tools/run_rcd330_tty.sh \
    --fw original-fw/std_plus_pss-6.5inch_5614_VW_PQ_ROW.tar --headless --monitor /tmp/mon.sock "$@"
