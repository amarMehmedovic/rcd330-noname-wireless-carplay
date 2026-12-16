#!/bin/bash
# Native emulator for scripted runs (Claude): scripts/emulator/run-native-emulator.sh on its own pty, console appended to
# ${RCD330_NATIVE_DIR:-~/rcd330-native-emu}/run/console.log (the previous log is kept as console.log.prev), typing
# through run/in.fifo (scripts/emulator/native-console/type.py). Arguments go to run-native-emulator.sh. Blocks until the
# emulator ends (start it in the background). Stop: printf 'quit\n' | nc -U /tmp/mon.sock
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
RUN=${RCD330_NATIVE_DIR:-$HOME/rcd330-native-emu}/run
mkdir -p "$RUN"
cd "$RUN"
[ ! -f console.log ] || mv -f console.log console.log.prev
exec python3 "$HERE/ptyrun.py" console.log in.fifo "$HERE/../run-native-emulator.sh" "$@"
