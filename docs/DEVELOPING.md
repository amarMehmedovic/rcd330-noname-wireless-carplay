# Developer guide

For anyone who wants to build, test or continue this project. It describes the state of the work, how the parts
fit together, how to build and test them, and the rules every change has to keep. The [README](../README.md) is the
short version for users.

## 1. State of the project

The goal is native wireless CarPlay on the VW RCD 330 "Noname" 187B (part 6RD035187B, software 5614, CarPlay 210.81),
using an RTL8821CU Wi-Fi + Bluetooth USB dongle. **Cable CarPlay must keep working**: the wireless side only runs
when no cable iPhone is connected and steps aside as soon as one is plugged in.

| Evidence | What it covers |
|---|---|
| **Real iPhone** (from a laptop, not the radio) | Wireless AirPlay pairing: transient pair-setup, full pair-setup with a PIN, pair-verify, the encrypted channel ([airplay-pair-test.md](airplay-pair-test.md)) |
| **Emulator** running the radio's own, unmodified software | Kernel modules, Wi-Fi access point, Bluetooth pairing with a simulated iPhone, the translator with a fake iPhone (CarPlay page opens, video frames reach the screen plug-in, a cable takes over), the update packages installed and removed by the radio's own updater, the Phones button |
| **Car** | Nothing yet. No package has been flashed on a real radio |

Not seen anywhere yet: the real dongle, a real iPhone talking to the radio, the radio's Apple authentication chip,
the radio's video decoder, the restart at the end of a real update. Rough odds that it ends up fully working:
**30–50 %** (a judgment, not a measurement). Expect fixes after the first real run.

### The central finding

Desay's CarPlay software on the "Desay" variant of this radio (AirPlay 280.33) already contains wireless CarPlay:
HomeKit pairing (`/pair-setup`, `/pair-verify`) and Wi-Fi start hooks. mofman's Desay mod only switches them on.
**The Noname's CarPlay software (210.81) has none of this**: no `/pair-setup`, `/pair-verify`, HomeKit, Ed25519 or
ChaCha20. It only has the wired MFi-SAP `/auth-setup` and AES (Curve25519 exists, but only inside MFi-SAP; see
[phase3-airplay-server.md](phase3-airplay-server.md)). So this project adds a **translator**: a program that does the
pairing and encryption towards the iPhone over Wi-Fi and feeds the radio's own CarPlay software a session that looks
like a cable session. Details: [FINDINGS.md](FINDINGS.md), [translator-design.md](translator-design.md).

## 2. How the parts fit together

### The radio's CarPlay software

`carplay_App` (UI side; watches USB; links `libiap2`, `libCarPlayClient`, `libCarPlayPlatformDevice`) talks over
TCP 3722 to `carplayd`. `carplayd` runs the device state machine (`libCarPlayDevice`: connection → role switch →
iAP2 authentication → network activate) and, on `CarPlayStart`, the AirPlay server (`libAirPlay`).
`libCarPlayPlatform.so` loads the platform plug-ins `libCarPlayPlatformDevice/Screen/Audio/MFI/System.so` with
`dlopen`; video decoding (VPU) runs inside `carplayd`. The device plug-in takes the network interface name (falls
back to `usb0`). The screen software (`hmi`) asks for CarPlay over the radio's internal message bus (VMF). `iap2d`
does wired iAP2; `mfid` owns the Apple chip. Everything runs from `/opt`.
Details: [phase3-device-plugin.md](phase3-device-plugin.md), [phase3-airplay-server.md](phase3-airplay-server.md).

### What this project adds

```
iPhone ──Bluetooth + Wi-Fi──► RTL8821CU dongle ──► wcpd (pairing, encryption, translator)
                                                        │  looks like a cable session
                                                        ▼
                         plug-in wrapper (wcpdev.so) ► radio's own carplayd + CarPlay screen
```

| Part | Where | What it does |
|---|---|---|
| Kernel modules for the radio's 3.0.35 kernel | `kernel/` | cfg80211, Bluetooth, RFCOMM, btusb, crypto, and the RTL8821CU driver back-ported to 3.0; symbol checksums match the radio's kernel |
| Access point | `userland/`, `package/run.sh` | hostapd + busybox udhcpd on the dongle |
| `wcpd` | `wcpd/` | Bluetooth pairing, iAP2 over Bluetooth, Wi-Fi handover, AirPlay pairing (`hap.rs`), the listen test, the translator (`translate/`), the standby watcher (`power.rs`), remembered phones |
| `wcp-vmf` | `radio/vmf/` | Speaks the radio's message bus: tells the screen software about the phone, and yields to a cable |
| Plug-in wrapper `wcpdev.so` | `plugin/` | Sits in front of the stock device plug-in, passes every call through, and only adds "network ready" while a wireless session runs with no cable iPhone. `wcpbind` puts it in place at start-up (bind mount, 10 s watchdog) |
| Phones button | `wcpui/` | Separate add-on: a "Phones" button and list on the App-Connect screen, inside the radio's `hmi` |
| Update packages | `package/` | Install, remove and test scripts, package builders, the rehearsal |
| Tests | `test/` | Simulated iPhones and radio, the real-iPhone pairing test, the emulator kits |

How a wireless session reaches the screen: the translator sends the same bus messages a cable phone causes (device
added, authenticated, start CarPlay). The screen shows "New device detected… Connect" the first time, then
"Connecting through Apple CarPlay" and the CarPlay page; known phones connect straight away. The phone's ID for the
radio's list of known phones is `WCP-` plus its Bluetooth address (never random IDs, the list has 10 slots). A cable
iPhone makes the translator end its session and stay silent.

Sound: the radio's 210.81 takes **PCM only**. Over Wi-Fi the iPhone is expected to send AAC-LC (media) and Opus or
AAC-ELD (voice). The translator can decode (FFmpeg `aac_fixed`, libopus); which layout the iPhone accepts is chosen
on the SD card (`wcp-audio.txt`: `pcm`, `pcm-typed`, `opus`). See [audio-format-research.md](audio-format-research.md).

## 3. Repository layout

The README has a file-by-file table ("Everything in the repository"). In short:

| Path | Contents |
|---|---|
| `wcpd/` | The main program (Rust) |
| `plugin/`, `radio/vmf/`, `tools/`, `wcpui/` | Other programs that run on the radio |
| `kernel/` | Radio kernel config, patches, CRC tools |
| `userland/` | hostapd, busybox, wpa_supplicant (tests) and Dropbear build settings |
| `package/` | Update package scripts and builders |
| `scripts/` | Fetch, build, emulator, screenshot/tap/key helpers, QEMU patches |
| `test/` | Simulators, end-to-end tests, the real-iPhone pairing test, emulator kits |
| `docs/` | Research notes, designs, step-by-step sheets |
| `re/` | Small generic ARM disassembly helpers |
| `flash/` | Ready-to-flash packages (git-ignored except its README) |
| `build/`, `carplayd/` | Build output and the fetched lvalen91/carplayd sources (both git-ignored) |

## 4. Building

Everything is built from source inside a Docker container (Ubuntu 24.04 with the distribution's ARM cross
compilers). Do not use prebuilt toolchains or binaries from random repositories; build from source or use
distribution packages. You need your **own** 5614 update file (`std_plus_pss-6.5inch_5614_…tar`); nothing from it
goes into the repository.

```sh
docker build -t rcd330-build .
docker volume create rcd330-build          # case-sensitive build folder (macOS file systems are not)
docker run --rm -it -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro rcd330-build \
    bash -c 'scripts/fetch-deps.sh && FW=/fw/<your 5614 update>.tar scripts/build-all.sh'
```

`build-all.sh` builds the kernel modules, userland, `wcpd`, the plug-in, `wcp-vmf`, then the packages, and copies the
finished packages with `SHA256SUMS` into `flash/`. Single stages: append their names, e.g.
`scripts/build-all.sh wcpd package`. Extra stages that are not in the default run: `codecs wcpd_audio` (the audio
decoders). WCPFULL is built separately with `package/build_full.py <your update .tar> <WCPTEST8 .tar> build/packages`;
the next package stage copies it to `flash/` too. Manual steps and toolchain details: [BUILDING.md](BUILDING.md); Mac setup: [SETUP-MAC.md](SETUP-MAC.md).

What the build takes from your update file: the radio's kernel (to recover its symbol checksums), the radio's own
libraries (to link and check `wcpdev.so`, `wcp-vmf` and the Phones add-on against them; never shipped), the `hmi`
program (the Phones add-on's build-time checks) and `opt/stdplus.ini` (read by the updater, never installed).

Some 5614-only numbers (code positions used by emulator-only test patches and by the Phones add-on's build-time
checks) are reverse-engineering data and are **not** in the repository. The scripts that need them read gitignored
files under `build/re/` and stop with a clear message if they are missing.

## 5. Testing

| What | How | Where |
|---|---|---|
| `wcpd` unit tests | `cargo test --release` in `wcpd/` | build container |
| Pairing against an independent Python "iPhone" | `test/sim/fake_iphone_pairing.py` against `wcpd --listen-only` | build container |
| Translator end to end (fake iPhone, fake radio) | `test/sim/run_translator_e2e.py`, `run_translator_vmf_e2e.py`, `run_translator_audio_e2e.py` | build container |
| Plug-in wrapper | `plugin/test/run_host_test.sh` | build container |
| Phones list logic | host test in `wcpui/build.sh` (`wcpui/test/host_test.c`) | build container |
| Install/remove scripts | `package/rehearse.sh` (runs every script on a fake radio folder with busybox and checks every file) | build container |
| Real iPhone pairing | `test/airplay-pair-test/` ([docs](airplay-pair-test.md)) | a PC on the iPhone's Wi-Fi |
| Whole CarPlay flow in the radio's software | `test/full-emulator/phase3/` | emulator |
| Update packages through the radio's own updater | `test/full-emulator/update-test/` | emulator |

After changing `wcpd`: run the unit tests, the ARM build, the end-to-end tests and the emulator run; for pairing
changes also `fake_iphone_pairing.py`. After changing anything in `package/`: run the rehearsal.

The rehearsal from the repository root:

```sh
docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro -w /work rcd330-build sh package/rehearse.sh
```

### Emulator

The emulator is dmaniaa's [rcd330-fw](https://github.com/dmaniaa/rcd330-fw) with its QEMU fork; it boots the radio's
own software, screen and all. This project builds it natively on macOS (faster than Docker, with USB passthrough):

```sh
scripts/build-native-emulator.sh                   # work folder ~/rcd330-native-emu, outside the repository
scripts/run-native-emulator.sh [--usb-host VID:PID] # screen on VNC 127.0.0.1:5900, console in the terminal
```

Two QEMU fixes are applied by the build script (`scripts/patches/`): the ChipIdea USB port reports the device speed
and sets the "SOF received" status bit (the radio's kernel waits for it after resetting a high-speed device), and
the i.MX UART no longer flags a false overrun (typed or pasted console lines lost characters).

The CarPlay kit (details in [NATIVE-EMULATOR.md](NATIVE-EMULATOR.md), "Testing CarPlay on the native emulator"):

```sh
P3_PASSES=M test/full-emulator/phase3/emu3.sh layer lo --native   # layer built in the container, written to the native cache
scripts/run-native-emulator.sh                                    # then type `p3 help` in the radio's console
```

Headless runs: `RCD330_MEM=1024 scripts/native-console/boot.sh` (console in `~/rcd330-native-emu/run/console.log`),
type with `scripts/native-console/type.py`, tap with `scripts/emulator-tap.py x y`, screenshot with
`scripts/emulator-screenshot.py /abs/path.png`, hard keys with `scripts/emulator-key.py` (e.g. `SETUP 6` opens the
update menu), stop with `printf 'quit\n' | nc -U /tmp/mon.sock`.

Pitfalls found so far:
- `carplayd` crashes at start if the shell does not set `_`: start it as `_=/opt/carplayd ./carplayd`.
- The emulator's `/bin/mount` shim silently ignores mounts with `/dev/…` arguments; in the Docker image `cp` is
  `lsusb` (use busybox `cp`).
- Shared libraries built for the radio must be linked with `test/full-emulator/glibc213_compat.c`; a symbol missing
  from glibc 2.13 kills `hmi` without a signal.
- `gl_fb_shim` logs `eglSwapBuffers` only for the first frames that change pixels; one log line proves nothing.
- Some boots never reach `VPowerProxy::WS_RUNNING` (black screen); restart. Run one emulator at a time.
- With `mac80211_hwsim` the access point and the "phone" are in one kernel: bring `lo` up.
- Nothing persists across a QEMU restart (RAM root). Each native start restores a clean VIP flash.
- The emulated VIP never answers the update handshake. Only for the emulator, a test-layer copy of `sysupdate` is
  patched to continue (`test/full-emulator/update-test/patch_sysupdate_for_emulator.py`, data in gitignored
  `build/re/`). Never ship that.
- The stock MFi plug-in makes `carplayd` abort in the emulator (no Apple chip; `mfishim.c` stands in, emulator only).
- macOS shortens process names: use `pgrep qemu-system-`.

## 6. The update packages

| Package | What it does |
|---|---|
| `…_WCPTEST8.tar` | The wireless test package: adds `/opt/wcp` and two background lines to `/opt/launch.sh`. Does nothing unless an SD card holds `wcp-test`. Version mark `5614-WCP8` |
| `…_WCPFULL.tar` | The whole stock 5614 update plus WCPTEST8's wireless files; mark `5614-WCPF`. Built, emulator only, not recommended for a first try ([WCPFULL-STEPS.md](WCPFULL-STEPS.md)) |
| `…_WCPPHONES.tar` | Add-on: the Phones button on App-Connect, folder `/opt/wcpui`. Install only after a WCPTEST8 card test went well ([WCPPHONES-STEPS.md](WCPPHONES-STEPS.md)) |
| `…_WCPREMOVE.tar` | Removes everything WCPTEST7/8, WCPFULL's wireless part and WCPPHONES added; version back to `5614` |
| `…_WCPPHONESREMOVE.tar` | Removes only the Phones button |

Every package is named `std_plus_pss-6.5inch_5614_VW_PQ_ROW_<NAME>.tar` (the updater looks for
`std_plus_pss-6.5inch*.tar`). Only one may be on the USB stick. Packages are built from your own update file and are
**never** committed or published.

### Safety rules (do not relax)

- `config.txt`: `kernel_update:0`, `bootloader_update:0`, `vip_update:0`, `bt_update:0`, `middleware_update:1`, and
  only `[file]:[opt/wcp]` (or `opt/wcpui`). Never list `opt` itself (the updater then deletes `/pss1/stdplus.ini`).
  Never reuse the stock scripts (they wipe `/opt/gresfiles`, write the logo partition, wipe `/pss2/app_data`).
- `opt/stdplus.ini` in the package is your own file with only `AP_VER` changed (the updater refuses an equal
  version). It is read by the updater, never installed.
- The after-script checks every shipped file against `MANIFEST.sha256` before touching `/opt/launch.sh`, keeps a
  byte-exact copy, `sync`s before every `mv` that replaces a radio file, and leaves `launch.sh` untouched if anything
  fails.
- Every line added to `launch.sh` must be backgrounded or time-limited and do nothing unless our files check out. A
  hang there could stop the radio's apps; with no menu there is no way to flash the remover, and only the UART
  console is left.
- `run.sh` does nothing unless the SD card holds `wcp-test`. It renames the trigger before loading anything (one
  shot) and writes every log to the card (`wcp-result.txt`, `wcp-pairing.txt`, `wcp-wifi.txt`, …). Card options:
  `wcp-airplay.txt` (advertised AirPlay profile), `wcp-audio.txt` (audio layout), `wcp-nokey`, `wcp-listen`,
  `wcp-standby.txt`, `wcp-ssh-key.pub`, `wcp-ssh-off`. `wcpd` reads each with a size limit and checks every value.
- The test gate: boot 1 renames `wcp-test` to `wcp-test.armed`, writes a marker holding this boot's id and restarts
  once; boot 2 puts the plug-in wrapper in place (10 s watchdog) and runs the translator for 20 minutes.
- No fixed Wi-Fi password: a random one per test (or the first line of `wcp-test`), written to the card.
- SSH (Dropbear) only runs during a card test, only on the dongle's access point address, keys only (no password),
  keys from the card.
- The version mark (`CUSTM_PQ`/`CUSTM_MQB` in `/pss1/stdplus.ini`, at most 9 characters) shows the installed package
  in System information. The removers put every file back byte for byte.
- Recovery of last resort is the UART console inside the radio (3.3 V USB-serial adapter).

### The radio's update process (seen in the emulator with the radio's own `sysupdate`)

Hold the **Setup** key 5–6 s → Software update/versions → Update software → select the release → confirm. Normal
mode prepares and restarts into update mode, which mounts the USB stick, reads `PACK_NAME`, extracts
`opt/stdplus.ini`, `config.txt` and `script/`, checks the package type and version, parses `config.txt`, handshakes
with the VIP, runs `before_app_update.sh`, backs up `/opt`, extracts each `[file]` item, runs `after_app_update.sh`,
restores the coding into `/opt/stdplus.ini` and restarts. Details: [FINDINGS.md](FINDINGS.md),
`test/full-emulator/update-test/README.md`.

## 7. Conventions

- **Never publish VW, Visteon or Apple files**: firmware, the radio's binaries and libraries, its `stdplus.ini`,
  fonts, pictures, screenshots of the stock screens. Packages are rebuilt by each user from their own update file.
- **Reverse-engineering work files** (unpacked binaries, disassembly, code addresses, structure offsets, notes) live
  in the git-ignored `build/re/` (index: `build/re/NOTES.md`). Tracked files hold behavioural notes only: what a
  message or field means and what happens, never addresses, offsets or instruction words. Scripts that need such
  numbers read them from `build/re/` at build time.
- **Never claim something works that has not run on the real radio.** Mark findings as verified in code, seen in
  the emulator, or inferred, as the docs do.
- Every new package keeps the name pattern and the safety rules above, and goes through the rehearsal and, if
  possible, the emulator's updater.
- Licences: the project is GPL-3.0 (see [THIRD-PARTY.md](../THIRD-PARTY.md) for the code it builds on). Keep
  GPL-incompatible code (for example fdk-aac) out of published packages.

## 8. Where to continue

1. **First car run** with WCPTEST8 and the dongle, following [WCPTEST8-STEPS.md](WCPTEST8-STEPS.md): dongle IDs, driver
   load, access point channel, the Apple chip's certificate size, the listen log (which requests the iPhone sends
   over Wi-Fi, which AirPlay profile it accepts), and the translator's timing log.
2. If the iPhone does not connect with the default profile: rerun with `wcp-airplay.txt` holding `carplay-hk`, then
   `appletv`. Not done yet: dialling the iPhone's `_carplay-ctrl._tcp` (`GET /ctrl-int/1/connect`).
3. Audio on the car: try `opus` first (the layout reported working on the Desay mod), then `pcm-typed`, then `pcm`.
4. Open car-only questions: whether `wcpbind` can bind on the radio's root file system, whether a plain `reboot`
   works in normal mode, whether the VIP sends STANDBY at ignition off and whether the dongle keeps power, whether
   the radio has BSD ptys for SSH, the radio's real CPU headroom (i.MX6 Solo, 1 × Cortex-A9, 800 MHz).
5. Later: the Phones button package on the car (only after a good WCPTEST8 run).
