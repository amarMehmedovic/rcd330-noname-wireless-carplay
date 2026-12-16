#!/bin/sh
# Fetches the pinned third-party sources this project builds against.
#   scripts/fetch-deps.sh          the sources of the default build (unchanged)
#   scripts/fetch-deps.sh codecs   only the audio codec sources for `scripts/build-all.sh codecs`
#                                  (docs/research/audio-format-research.md §9): FFmpeg and libopus release tarballs from
#                                  their official sites, into build/src/codecs/, checked against pinned SHA-256
#   scripts/fetch-deps.sh dropbear only the SSH server source for `scripts/build-all.sh dropbear` (debugging SSH
#                                  during the card test, docs/WCPTEST8-STEPS.md): the official release tarball from
#                                  matt.ucc.asn.au, into build/src/dropbear/, checked against a pinned SHA-256
set -e
cd "$(dirname "$0")/.."
if [ "${1:-}" = dropbear ]; then
    mkdir -p build/src/dropbear
    cd build/src/dropbear
    # Dropbear 2026.95 (MIT-style licence, see its LICENSE). The hash is the one published in the release folder's
    # signed https://matt.ucc.asn.au/dropbear/releases/SHA256SUM.asc; both that file and the tarball's own .asc were
    # checked with gpgv against https://matt.ucc.asn.au/dropbear/releases/dropbear-key-2015.asc, key
    # F7347EF2EE2E07A267628CA944931494F29C6773 ("Dropbear SSH Release Signing"), 14 Dec 2026.
    u=https://matt.ucc.asn.au/dropbear/releases/dropbear-2026.95.tar.bz2
    h=931b8ed5e8f5493951af656bf0e52164e7cc49a073f8942fabb580472680ad36
    n=$(basename "$u")
    [ -f "$n" ] || { curl -sSfL -o "$n.part" "$u" && mv "$n.part" "$n"; }
    echo "$h  $n" | sha256sum -c - >/dev/null || { echo "checksum mismatch: $n (removed)" >&2; rm -f "$n"; exit 1; }
    exit 0
fi
if [ "${1:-}" = codecs ]; then
    mkdir -p build/src/codecs
    cd build/src/codecs
    # FFmpeg 9.0.3 (LGPL-2.1-or-later as configured here). The hash was taken after checking the release
    # signature (ffmpeg-9.0.3.tar.xz.asc) with gpgv against https://ffmpeg.org/ffmpeg-devel.asc, key
    # FCF986EA15E6E293A5644F10B4322F04D67658D8 ("FFmpeg release signing key"), 14 Dec 2026.
    # libopus 1.6.1 (BSD-3-Clause): hash as published in https://downloads.xiph.org/releases/opus/SHA256SUMS.txt
    for f in "https://ffmpeg.org/releases/ffmpeg-9.0.3.tar.xz ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da" \
             "https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"; do
        set -- $f
        n=$(basename "$1")
        [ -f "$n" ] || curl -sSfL -o "$n.part" "$1" && { [ -f "$n" ] || mv "$n.part" "$n"; }
        echo "$2  $n" | sha256sum -c - >/dev/null || { echo "checksum mismatch: $n (removed)" >&2; rm -f "$n"; exit 1; }
    done
    exit 0
fi
[ -d carplayd ] || git clone https://github.com/lvalen91/carplayd carplayd
git -C carplayd checkout 4eb254499aa00f456aea91d00755cf150c7d18a4
[ -d build/linux ] || git clone --depth 1 -b imx_3.0.35_4.1.0 https://github.com/boundarydevices/linux-imx6 build/linux
[ -d build/rtl8821cu ] || git clone https://github.com/axiomware/RTL8821CU_driver_v5.8.1 build/rtl8821cu
git -C build/rtl8821cu checkout 978fa97543cd0b2cc32e7e8e075f4e92af632554
