# Building

Done on Ubuntu (x86-64) with the distribution's ARM cross compiler. Run `scripts/build/fetch-deps.sh` first.

## Toolchain

```sh
apt install gcc-9-arm-linux-gnueabi binutils-arm-linux-gnueabi rustc-1.91 cargo-1.91 rust-1.91-src zstd
```

Static userland programs use a small musl sysroot (`musl-1.2.4`, built with `--host=arm-linux-gnueabi`,
installed to `$SYSROOT`, with static `libnl-3` / `libnl-genl-3` 3.7.0 added). Use its `musl-gcc` with
`REALGCC=arm-linux-gnueabi-gcc-9`. Copy `libgcc_eh.a` from the cross compiler to `$SYSROOT/lib/libunwind.a`
for Rust.

## Kernel modules

```sh
cd build/linux
cp ../../kernel/patches/compiler-gcc9.h include/linux/
git apply ../../kernel/patches/0*.patch
cp ../../kernel/config-modules .config
M="ARCH=arm CROSS_COMPILE=arm-linux-gnueabi- CC=arm-linux-gnueabi-gcc-9 HOSTCFLAGS=-fcommon"
make $M oldconfig prepare modules_prepare
# Module.symvers must hold the radio's CRCs: see kernel/tools/README.md (rec.py writes radio.symvers)
make $M M=crypto modules        # arc4 hmac sha256_generic ccm
make $M M=net/wireless modules  # cfg80211
make $M M=net/bluetooth modules # bluetooth, rfcomm
make $M M=drivers/bluetooth KBUILD_EXTRA_SYMBOLS=$PWD/net/bluetooth/Module.symvers modules  # btusb

cd ../rtl8821cu && git apply ../../kernel/patches/10-rtl8821cu-for-linux-3.0.patch
make -C ../linux $M M=$PWD CONFIG_RTL8821CU=m CONFIG_PLATFORM_I386_PC=n \
  USER_EXTRA_CFLAGS="-DCONFIG_LITTLE_ENDIAN -DCONFIG_IOCTL_CFG80211 -Wno-error -Wno-date-time"
```

Strip debug info (`arm-linux-gnueabi-strip --strip-debug`) and check with `kernel/tools/crc.py` that every
imported CRC matches the radio.

## Userland

- hostapd 2.10: `userland/hostapd.config` as `hostapd/.config`, `make SYSROOT=$SYSROOT CC=$SYSROOT/bin/musl-gcc hostapd`.
- busybox 1.36.1: `userland/busybox.config`, `make CC=$SYSROOT/bin/musl-gcc CROSS_COMPILE=arm-linux-gnueabi- busybox`.
- Dropbear 2026.95 (SSH for the debugging rounds, docs/car/WCPFULL-STEPS.md "SSH"): the official release tarball
  (`scripts/build/fetch-deps.sh dropbear`, SHA-256 pinned, signature checked once), `patch -p1 <
  userland/dropbear-keydir-perms.patch`, `userland/dropbear-localoptions.h` as `localoptions.h`, then
  `./configure --host=arm-linux-gnueabi CC=$SYSROOT/bin/musl-gcc --enable-static --disable-zlib --disable-openpty …`
  (`--disable-openpty` matters: the radio's kernel has no /dev/ptmx, only two old BSD ptys) and
  `make PROGRAMS="dropbear dropbearkey" MULTI=1` → `dropbearmulti` (`scripts/build/build-all.sh dropbear`).
- `tools/rtk-btfw`, `tools/wcp-eject`: `$SYSROOT/bin/musl-gcc -march=armv7-a -static -Os -s -o … ….c`.
- Realtek Bluetooth firmware: `rtl_bt/rtl8821c_fw.bin` and `rtl8821c_config.bin` from linux-firmware.
- wcpd:

```sh
export RUSTC_BOOTSTRAP=1 RUSTC=/usr/lib/rust-1.91/bin/rustc
export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_LINKER=$SYSROOT/bin/musl-gcc
export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABI_RUSTFLAGS="-C target-feature=+crt-static -C link-self-contained=no -C link-arg=-lc"
cd wcpd && /usr/lib/rust-1.91/bin/cargo build --release --target armv7-unknown-linux-musleabi -Zbuild-std=std,panic_abort
/usr/lib/rust-1.91/bin/cargo test --release   # on the build machine
```

## Packages

Put all built files in one folder, then:

```sh
package/build.py <your 5614 update .tar> <that folder> [output folder]
```

## Emulator

[dmaniaa/rcd330-fw](https://github.com/dmaniaa/rcd330-fw) with its QEMU fork (`-M rcd330`) boots the radio's
own kernel (`kernelImage` minus its 64-byte header). `test/emulator/` holds the init scripts used; the
simulated Wi-Fi uses `mac80211_hwsim` (test only) and the simulated Bluetooth controller `hci_vhci`
with `test/sim/fake_bt_controller.c`.
