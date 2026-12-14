#!/bin/sh
# BUILD-MACHINE TEST ONLY: builds wcpdev.c natively against a stand-in "stock" plug-in and runs the harness.
# Proves the wrapper logic (pass-through, guards), not anything about the radio. Run inside the build image:
#   docker run --rm -v "$PWD":/work -w /work rcd330-build plugin/test/run_host_test.sh
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d /tmp/wcpdev-test.XXXXXX)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/root/tmp" "$T/root/sys/class/net" "$T/root/sys/bus/usb/devices" "$T/lib" "$T/stock"
CF="-O2 -Wall -Wextra -Wno-unused-parameter -fPIC"
SONAME=-Wl,-soname,libCarPlayPlatformDevice.so   # both files carry the stock soname, as on the radio
# the stock stand-in under the alias name, the wrapper under the stock name (as after wcpbind)
gcc $CF -shared $SONAME -o "$T/stock/libCarPlayPlatformDevice.so" "$HERE/stub_orig.c"
D="-DWCP_TMP=\"$T/root/tmp\" -DWCP_SYS=\"$T/root/sys\" -DWCP_ETC=\"$T/root/etc\""
gcc $CF -fvisibility=hidden -shared $SONAME -o "$T/lib/libCarPlayPlatformDevice.so" "$HERE/../wcpdev.c" -ldl -lpthread \
    -DORIG_PATH="\"$T/stock/libCarPlayPlatformDevice.so\"" $D
# the same wrapper pointed at itself: Init must refuse (self-load guard)
gcc $CF -fvisibility=hidden -shared $SONAME -o "$T/wcpself.so" "$HERE/../wcpdev.c" -ldl -lpthread \
    -DORIG_PATH="\"$T/wcpself.so\"" $D
gcc -O2 -Wall -o "$T/harness" "$HERE/harness.c" -ldl
echo "== exported functions of the wrapper (must be exactly the 11)"
nm -D --defined-only "$T/lib/libCarPlayPlatformDevice.so" | awk '$2 ~ /^[TW]$/ {print $3}' | sort | tee "$T/exp"
[ "$(wc -l < "$T/exp")" -eq 11 ] || { echo "FAIL: export count"; exit 1; }
LD_LIBRARY_PATH="$T/lib" STUB="$T/stock/libCarPlayPlatformDevice.so" "$T/harness" libCarPlayPlatformDevice.so "$T/root"
cat > "$T/self.c" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int c, char **v) { void *h = dlopen(v[1], 1); int (*i)(void **, void *, char *, void *, void *) = dlsym(h, "CarPlayPlatformDeviceInit");
  void *o = 0; int r = i(&o, 0, 0, 0, 0); printf("self-load guard: Init -> %d (want -1)\n", r); return r == -1 ? 0 : 1; }
EOF
gcc -o "$T/self" "$T/self.c" -ldl
"$T/self" "$T/wcpself.so"
echo "== wcpbind: refuses a wrapper that is not exactly the built one (size + SHA-256 baked in at build time)"
W=$T/lib/libCarPlayPlatformDevice.so
gcc -O2 -Wall -Wextra -o "$T/wcpbind" "$HERE/../wcpbind.c" -DWCP_STOCK_SIZE=1 -DWCP_STOCK_REV='"test"' \
    -DWCP_WRAPPER_SIZE="$(stat -c %s "$W")" -DWCP_WRAPPER_SHA256="\"$(sha256sum "$W" | cut -d' ' -f1)\""
export WCP_BIND_LOG=$T/root/tmp/wcpbind.log
head -c $(( $(stat -c %s "$W") - 100 )) "$W" > "$T/trunc.so"           # as left by a full /opt
cp "$W" "$T/flip.so"; printf 'X' | dd of="$T/flip.so" bs=1 seek=200 conv=notrunc 2>/dev/null   # same size, one byte off
"$T/wcpbind" check "$W" || { echo "FAIL: wcpbind refused the built wrapper"; exit 1; }
for f in trunc flip; do
    if "$T/wcpbind" check "$T/$f.so"; then echo "FAIL: wcpbind accepted $f.so"; exit 1; fi
done
if "$T/wcpbind" check "$T/missing.so"; then echo "FAIL: wcpbind accepted a missing file"; exit 1; fi
# "on" refuses at the wrapper check, before looking at the stock file or mounting anything
"$T/wcpbind" on "$T/trunc.so" && { echo "FAIL: wcpbind on accepted trunc.so"; exit 1; }
grep -q "trunc.so is missing, damaged or not the built wrapper" "$WCP_BIND_LOG" || { echo "FAIL: no refusal logged"; exit 1; }
# the built wrapper passes that check and is refused only by the next one (this host build's marker names its test
# path, not /tmp/wcp/stock; and there is no 5614 stock file on this machine)
"$T/wcpbind" on "$W" && { echo "FAIL: wcpbind on accepted the host wrapper"; exit 1; }
grep -qE "libCarPlayPlatformDevice.so is (not a wrapper for|not the 5614 stock plug-in)" "$WCP_BIND_LOG" &&
    [ "$(grep -c "missing, damaged or not the built wrapper" "$WCP_BIND_LOG")" = 1 ] || { echo "FAIL: built wrapper did not pass the size/hash check"; exit 1; }
echo "wcpbind checks: OK (built wrapper accepted; truncated, one byte changed, missing refused)"
echo "== wrapper log (scratch SD file)"; tail -n 14 "$T/root/sd/wcp-plugin.txt"; echo "== RAM log (before plugin.conf named the SD file)"; cat "$T/root/tmp/devplugin.log"
