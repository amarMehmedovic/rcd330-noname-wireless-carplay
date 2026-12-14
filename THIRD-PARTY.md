# Third-party code and licences

This project as a whole is licensed under the **GNU General Public License, version 3** ([LICENSE](LICENSE);
`GPL-3.0-only`, see "Licence identifier" below). It builds on the work listed here. Each entry says what is used,
where it ends up, and under which licence.

No files from Volkswagen, Visteon or Apple are in this repository or in anything it publishes. The update packages
are built by each user from their own radio update file and must not be shared.

## Code in this repository that comes from other projects

| Origin | Licence | Used in |
|---|---|---|
| **wcp** from [mofman/vw-rcd330-desay-b-version-air](https://github.com/mofman/vw-rcd330-desay-b-version-air) (wireless CarPlay for the Desay RCD 330) | GPL-3.0 | `wcpd` started as a port of it: `main.rs`, `bt.rs`, `session.rs`, `proto.rs`, `control.rs`, `ui.rs`, `phones.rs`, `ssp_agent.rs` (marked in their first lines), and `tools/rtk-btfw/`, `tools/wcp-eject/`. All modified for this radio. Other files of the first `wcpd` (`hci.rs`, `mfi.rs`) may also carry code from it |
| [lvalen91/carplayd](https://github.com/lvalen91/carplayd) | Public domain (Unlicense-style dedication) | `wcpd/src/ssp_agent.rs` originally comes from it (via wcp). At build time, `scripts/fetch-deps.sh` clones it (pinned commit) into the gitignored `carplayd/`: `wcpd` links its iAP2 library (`carplay-iap2-core`) and compiles three of its Bluetooth modules (`bt_bringup.rs`, `rfcomm.rs`, `sdp_server.rs`). Several docs cite its code as a protocol reference |
| Linux kernel (`include/linux/compiler-gcc4.h`) | GPL-2.0 | `kernel/patches/compiler-gcc9.h` is an adapted copy, so the 3.0 kernel builds with GCC 9 |
| Linux kernel (`drivers/bluetooth/btrtl.c`) | see that file in the kernel sources | `tools/rtk-btfw/rtk_btfw.c` follows its firmware selection and download steps |

## Patches against other projects (in this repository)

| Patches | Target | Licence |
|---|---|---|
| `kernel/patches/0*.patch` | Linux 3.0.35 (boundarydevices/linux-imx6, `imx_3.0.35_4.1.0`) | GPL-2.0, as the kernel ([kernel/patches/README.md](kernel/patches/README.md)) |
| `kernel/patches/10-rtl8821cu-for-linux-3.0.patch` | Realtek RTL8821CU driver ([axiomware/RTL8821CU_driver_v5.8.1](https://github.com/axiomware/RTL8821CU_driver_v5.8.1)) | GPL-2.0, as the driver |
| `scripts/patches/qemu-*.patch` | QEMU (dmaniaa's fork [qemu-rcd330](https://github.com/dmaniaa/qemu-rcd330)) | GPL-2.0-or-later, as QEMU ([scripts/patches/README.md](scripts/patches/README.md)) |
| `userland/dropbear-keydir-perms.patch`, `userland/dropbear-localoptions.h` | Dropbear SSH 2026.95 | MIT, as Dropbear |
| `userland/*.config` | build configurations for busybox, hostapd, wpa_supplicant | configuration files for those projects |

## Built from source and shipped in the update packages (not in this repository)

These are downloaded from their official sources by `scripts/fetch-deps.sh` (versions and checksums pinned there)
and built inside the build container. Anyone who distributes a built package must also offer the corresponding
sources, as these licences require.

| Project | Licence | Where it goes |
|---|---|---|
| Linux 3.0.35 modules (cfg80211, Bluetooth, RFCOMM, btusb, crypto) | GPL-2.0 | `/opt/wcp/*.ko` |
| RTL8821CU driver (axiomware/RTL8821CU_driver_v5.8.1) | GPL-2.0 | `/opt/wcp/8821cu.ko` |
| busybox 1.36.1 | GPL-2.0 | `/opt/wcp/busybox` |
| hostapd 2.10 (with libnl 3.7.0) | BSD-3-Clause (hostapd); LGPL-2.1 (libnl) | `/opt/wcp/hostapd` |
| Dropbear SSH 2026.95 | MIT | `/opt/wcp/dropbearmulti` (debugging rounds only) |
| musl 1.2.4 | MIT | statically linked into the programs above |
| Rust crates (RustCrypto `ed25519-dalek`, `x25519-dalek`, `chacha20poly1305`, `hkdf`, `sha1`, `sha2`, `aes`, `ctr`; `num-bigint`; `libc`; see `wcpd/Cargo.lock`) | MIT or Apache-2.0 (and BSD-3-Clause for the dalek crates) | statically linked into `wcpd` |
| Realtek Bluetooth firmware `rtl8821c_fw.bin`, `rtl8821c_config.bin` (linux-firmware) | Realtek's firmware licence in linux-firmware (redistributable, not GPL) | `/opt/wcp/` |
| FFmpeg 9.0.3, only the fixed-point AAC decoder `aac_fixed` | LGPL-2.1-or-later (built without `--enable-gpl`/`--enable-nonfree`) | optional audio build of `wcpd` (`scripts/build-all.sh codecs wcpd_audio`); in no package yet |
| libopus 1.6.1 (fixed point) | BSD-3-Clause | optional audio build of `wcpd`; in no package yet |
| FreeType 2.4.8 headers | FreeType Licence (FTL) or GPL-2.0 | headers only, to compile the Phones add-on against the radio's own FreeType library (the library itself is the radio's and is not shipped) |

## Used for testing only (not shipped)

| Project | Licence | Use |
|---|---|---|
| [dmaniaa/rcd330-fw](https://github.com/dmaniaa/rcd330-fw) | MIT | the emulator that boots the radio's own software |
| [dmaniaa/qemu-rcd330](https://github.com/dmaniaa/qemu-rcd330) (QEMU) | GPL-2.0 (QEMU as a whole) | the emulator's machine model |
| wpa_supplicant 2.10 | BSD-3-Clause | the pretend phone in simulated Wi-Fi tests |
| Python packages, the distribution's `ffmpeg` (test clips in `test/sim/audio/` are synthetic tones made with it) | various | tests |

## Licence identifier

mofman's project states GPL-3.0, but no copy available to this project says whether "or any later version"
applies. This project therefore uses the narrower `GPL-3.0-only` (e.g. in `wcpd/Cargo.toml`). If mofman's project
allows later versions, this can be widened.

The GPL-2.0-only kernel code is used only in the kernel modules and kernel patches, which are separate works
licensed under GPL-2.0 like the kernel. `tools/rtk-btfw` is a separate userspace program that follows the steps of
the kernel's `btrtl.c` (firmware selection and download) and is credited to that file. Whether any text was copied
from `btrtl.c` (GPL-2.0) has not been checked against the kernel sources; that should be reviewed before relying on
the GPL-3.0 terms for this one file.
