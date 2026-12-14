# Running the whole radio in the emulator

[dmaniaa/rcd330-fw](https://github.com/dmaniaa/rcd330-fw) can boot the complete 5614 system (its
`run_rcd330.sh` with `--headless`), including `carplay_App`, `iap2d`, `mfid` and `mdnsd`. Notes from doing
that here:

- Build `qemu-system-arm` **and** `qemu-system-rh850` from its QEMU fork (the VIP chip runs in the second).
- `build_rootfs.sh` unpacks the update with `tar`; where a sandbox refuses links pointing outside the
  folder, use `safe_extract.py`, which rewrites absolute link targets to stay inside the stage.
- Build the guest shims from source: `tools/arm_init/init.c` with a static musl compiler, and
  `hal_gpio_shim.c` against the update's own `lib/libc.so.6`.
- **`carplayd` crashes at boot in the emulator**: `CarPlaySystemInit` calls `strstr(getenv("_"), "carplayd")`
  and the emulator's shell does not set `_`. Starting it as `_=/opt/carplayd ./carplayd` works. On the radio
  the stock shell sets it.
- Running, `carplayd` listens on TCP **3722** (the IPC between `carplay_App` and `carplayd`). There is no
  AirPlay port until a session starts (`early_server=no`).
- `/carplay/bin` does not exist, so `start_carplay.sh`'s `cd` fails and the programs run from `/opt`.
- IPv6 is up in the full system (`::1`, mdnsd on `:::port`), unlike the bare-kernel test boot.
- Diagnostics: append a second gzip'd cpio to the initramfs (the kernel unpacks both) holding a changed
  `opt/launch.sh` that starts `diag.sh`, which writes process, socket and interface lists to the console.
