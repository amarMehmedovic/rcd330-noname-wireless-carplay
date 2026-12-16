#!/bin/bash
# TEST ONLY. Builds the Rust fake wireless iPhone (host build + unit tests, then a static ARM build) and an ARM
# wcpd beside it, into build/fake-iphone/ (the emulator run of docs/design/translator-design.md §10 takes both from
# there). Run inside the build container, after scripts/build/build-all.sh has made the musl sysroot:
#
#   docker run --rm -v "$PWD":/work -v rcd330-build:/work/build rcd330-build test/sim/fake-iphone-rs/build.sh
#
# WCPD_SRC=<dir> builds wcpd from another copy of wcpd/ (for example `git archive HEAD wcpd` unpacked into a
# folder that also holds a `carplayd` link to the repo's carplayd/), e.g. while the working tree is half-edited.
# JOBS (default 2) limits the compile jobs so a running emulator is not starved.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SYS=$ROOT/build/sysroot
OUT=$ROOT/build/fake-iphone
WCPD_SRC=${WCPD_SRC:-$ROOT/wcpd}
J=${JOBS:-2}
export REALGCC=arm-linux-gnueabi-gcc-9 RUSTC_BOOTSTRAP=1 RUSTC=/usr/lib/rust-1.91/bin/rustc
CARGO=/usr/lib/rust-1.91/bin/cargo
T=armv7-unknown-linux-musleabi
ARM=(--target $T -Zbuild-std=std,panic_abort)
export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_LINKER=$SYS/bin/musl-gcc
export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_RUSTFLAGS="-C target-feature=+crt-static -C link-self-contained=no -C link-arg=-lc"
mkdir -p "$OUT"
cd "$ROOT/test/sim/fake-iphone-rs"
env -u CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_LINKER $CARGO test -q --release -j "$J" 2>&1 | grep "test result"
$CARGO build -q --release -j "$J"
$CARGO build -q --release -j "$J" "${ARM[@]}"
cp "target/$T/release/fake-iphone" "$OUT/fake-iphone"
cd "$WCPD_SRC"
rm -f "$ROOT/build/fake-iphone/wcpd-target/$T/release/wcpd" "$OUT/wcpd"   # never ship an old wcpd after a failed build
CARGO_TARGET_DIR=$ROOT/build/fake-iphone/wcpd-target $CARGO build -q --release -j "$J" "${ARM[@]}" 2>&1 | { grep -E "^error" || true; }
cp "$ROOT/build/fake-iphone/wcpd-target/$T/release/wcpd" "$OUT/wcpd"
file "$OUT/fake-iphone" "$OUT/wcpd"
sha256sum "$OUT/fake-iphone" "$OUT/wcpd"
echo "host build: test/sim/fake-iphone-rs/target/release/fake-iphone"
echo "checks: FAKE_IPHONE_BIN=<fake-iphone> python3 test/sim/run_translator_e2e.py <wcpd> /tmp/e2e"
