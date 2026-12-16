# Developer guide

For anyone who wants to build, test or continue this project. It describes the state of the work, how the parts
fit together, how to build and test them, and the rules every change has to keep. The [README](../../README.md) is the
short version for users.

## 1. State of the project

The goal is native wireless CarPlay on the VW RCD 330 "Noname" 187B (part 6RD035187B, software 5614, CarPlay 210.81),
using an RTL8821CU Wi-Fi + Bluetooth USB dongle. **Cable CarPlay must keep working**: the wireless side only runs
when no cable iPhone is connected and steps aside as soon as one is plugged in.

| Evidence | What it covers |
|---|---|
| **Real iPhone** (from a laptop, not the radio) | Wireless AirPlay pairing: transient pair-setup, full pair-setup with a PIN, pair-verify, the encrypted channel ([airplay-pair-test.md](../car/airplay-pair-test.md)) |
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
[phase3-airplay-server.md](../design/phase3-airplay-server.md)). So this project adds a **translator**: a program that does the
pairing and encryption towards the iPhone over Wi-Fi and feeds the radio's own CarPlay software a session that looks
like a cable session. Details: [FINDINGS.md](../research/FINDINGS.md), [translator-design.md](../design/translator-design.md).

## 2. How the parts fit together

### The radio's CarPlay software

`carplay_App` (UI side; watches USB; links `libiap2`, `libCarPlayClient`, `libCarPlayPlatformDevice`) talks over
TCP 3722 to `carplayd`. `carplayd` runs the device state machine (`libCarPlayDevice`: connection → role switch →
iAP2 authentication → network activate) and, on `CarPlayStart`, the AirPlay server (`libAirPlay`).
`libCarPlayPlatform.so` loads the platform plug-ins `libCarPlayPlatformDevice/Screen/Audio/MFI/System.so` with
`dlopen`; video decoding (VPU) runs inside `carplayd`. The device plug-in takes the network interface name (falls
back to `usb0`). The screen software (`hmi`) asks for CarPlay over the radio's internal message bus (VMF). `iap2d`
does wired iAP2; `mfid` owns the Apple chip. Everything runs from `/opt`.
Details: [phase3-device-plugin.md](../design/phase3-device-plugin.md), [phase3-airplay-server.md](../design/phase3-airplay-server.md).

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
on the SD card (`wcp-audio.txt`: `pcm`, `pcm-typed`, `opus`); the decoders are in the install package's `wcpd`.
See [audio-format-research.md](../research/audio-format-research.md).

Load: during every card test (also without the dongle) `wcpd --load-log` writes the radio's CPU, memory and busiest
processes every 10 s to `/tmp/wcp/load.log`, (our own RAM disk), copied to the card as `wcp-load.txt` (`wcpd/src/loadlog.rs`).

## 3. Repository layout

The README has a file-by-file table ("Everything in the repository"). In short:

| Path | Contents |
|---|---|
| `wcpd/` | The main program (Rust) |
| `plugin/`, `radio/vmf/`, `tools/`, `wcpui/` | Other programs that run on the radio |
| `kernel/` | Radio kernel config, patches, CRC tools |
| `userland/` | hostapd, busybox, wpa_supplicant (tests) and Dropbear build settings |
| `package/` | Update package scripts and builders |
| `scripts/` | `build/` (build, quick build, build number), `emulator/` (emulator, screenshot/tap/key, QEMU patches), desk test |
| `test/` | Simulators, end-to-end tests, the real-iPhone pairing test, emulator kits |
| `docs/` | Research notes, designs, step-by-step sheets |
| `tools/re/` | Small generic ARM disassembly helpers |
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
    bash -c 'scripts/build/fetch-deps.sh && FW=/fw/<your 5614 update>.tar scripts/build/build-all.sh'
```

`build-all.sh` builds the kernel modules, userland, `wcpd`, the plug-in, `wcp-vmf`, then the packages, and copies the
finished packages with `SHA256SUMS` into `flash/`. Single stages: append their names, e.g.
`scripts/build/build-all.sh wcpd package`. The audio decoders are stages `codecs` (FFmpeg `aac_fixed` and libopus from
their pinned release tarballs) and `wcpd_audio` (`build/out/wcpd-audio`); since 15 Dec 2026 they are in the default
run and the packages ship `wcpd-audio` as `wcpd` (inside `/opt/wcp/programs.tar.xz`; without `wcp-audio.txt` on the card it behaves exactly
like the plain `wcpd`, which stage `wcpd` still builds for tests). The package stage builds WCPTEST8 (now only an intermediate), then WCPFULL from your update file and
WCPTEST8 with `package/build_full.py`, and copies WCPFULL, WCPPHONES and WCPPHONESREMOVE (never WCPTEST8)
to `flash/` with their `SHA256SUMS`. `build_full.py` first refuses any input that is not a whole 5614 6.5" VW PQ ROW
update (`config.txt`, `opt/stdplus.ini`, `opt/feature_config.ini`, the updater's own file pattern), prints the
input's sha256 and warns loudly if it is not one of the tested files (its `KNOWN` list). Manual steps and toolchain details: [BUILDING.md](BUILDING.md); Mac setup: [SETUP-MAC.md](SETUP-MAC.md).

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
| Real iPhone pairing | `test/airplay-pair-test/` ([docs](../car/airplay-pair-test.md)) | a PC on the iPhone's Wi-Fi |
| Whole CarPlay flow in the radio's software | `test/full-emulator/phase3/` | emulator |
| Update packages through the radio's own updater | `test/full-emulator/update-test/` | emulator |

After changing `wcpd`: run the unit tests, the ARM build, the end-to-end tests and the emulator run; for pairing
changes also `fake_iphone_pairing.py`. After changing anything in `package/`: run the rehearsal.

The rehearsal from the repository root:

```sh
docker run --rm --tmpfs /small:size=80m,exec -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro -w /work \
    rcd330-build sh package/rehearse.sh
```

The `--tmpfs` is a small real file system for WCPFULL's "too little room" checks; without it those checks fail.

### Emulator

The emulator is dmaniaa's [rcd330-fw](https://github.com/dmaniaa/rcd330-fw) with its QEMU fork; it boots the radio's
own software, screen and all. This project builds it natively on macOS (faster than Docker, with USB passthrough):

```sh
scripts/emulator/build-native-emulator.sh                   # work folder ~/rcd330-native-emu, outside the repository
scripts/emulator/run-native-emulator.sh [--usb-host VID:PID] # screen on VNC 127.0.0.1:5900, console in the terminal
```

Two QEMU fixes of ours are in dmaniaa's qemu-rcd330 since `95c4ccd8a3` (the build script stops on an older QEMU): the ChipIdea USB port reports the device speed
and sets the "SOF received" status bit (the radio's kernel waits for it after resetting a high-speed device), and
the i.MX UART no longer flags a false overrun (typed or pasted console lines lost characters).

The CarPlay kit (details in [NATIVE-EMULATOR.md](NATIVE-EMULATOR.md), "Testing CarPlay on the native emulator"):

```sh
P3_PASSES=M test/full-emulator/phase3/emu3.sh layer lo --native   # layer built in the container, written to the native cache
scripts/emulator/run-native-emulator.sh                                    # then type `p3 help` in the radio's console
```

Headless runs: `RCD330_MEM=1024 scripts/emulator/native-console/boot.sh` (console in `~/rcd330-native-emu/run/console.log`),
type with `scripts/emulator/native-console/type.py`, tap with `scripts/emulator/emulator-tap.py x y`, screenshot with
`scripts/emulator/emulator-screenshot.py /abs/path.png`, hard keys with `scripts/emulator/emulator-key.py` (e.g. `SETUP 6` opens the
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
| `…_WCPFULL.tar` | **The only install package** (owner's decision, 15 Dec 2026): the whole stock 5614 update plus the wireless files (`/opt/wcp`, two background lines in `/opt/launch.sh`, nothing runs without `wcp-test` on an SD card); mark `5614-W<build>`. Tested on 5614; never from newer software ([WCPFULL-STEPS.md](../car/WCPFULL-STEPS.md)) |
| `…_WCPPHONES.tar` | Add-on: the Phones button on App-Connect, folder `/opt/wcpui`. Goes on after WCPFULL, once a card test went well; reflashing WCPFULL turns it off ([WCPPHONES-STEPS.md](../car/WCPPHONES-STEPS.md)) |
| *(no remover)* | Back to stock: flash your plain VW 5614 update (accepted since W007; WCPREMOVE was deleted then). VW's `launch.sh` and `stdplus.ini` come back; `/opt/wcp`, `/opt/wcpui`, `/pss2/wcp` stay, unused |
| `…_WCPPHONESREMOVE.tar` | Removes only the Phones button |

WCPTEST8 (`/opt/wcp` only, all chip flags 0) is still built, but only as the intermediate `build_full.py` takes
`opt/wcp` and the install steps from. It is not offered for flashing.

Every package is named `std_plus_pss-6.5inch_5614_VW_PQ_ROW_<NAME>.tar` (the updater looks for
`std_plus_pss-6.5inch*.tar`). Only one may be on the USB stick. Packages are built from your own update file and are
**never** committed or published.

### Safety rules (do not relax)

**The full image is the install (owner's decision, 15 Dec 2026),** so that every radio ends up on the same base:
stock 5614 plus our files. Tested on radios already on 5614; from older software it acts as VW's own 5614 update; never from newer (see "Who WCPFULL is for" below). The full image
still follows these rules:
- Every stock member of the update file is kept byte for byte, in the same order (`build_full.py --compare`).
  Only `opt/stdplus.ini` (`AP_VER` 7.4.0.3 → 7.4.0.4, same size) and `script/after_app_update.sh` change;
  `after_app_update.stock.sh` and our files are added.
- **Our files are a payload, never a `[file]` item.** They sit under the top folder `wcp/`, after the last stock
  member. No step of the updater unpacks `wcp/` (it names its `[file]` items `opt etc usr mirrorlink lib/firmware`,
  and takes only `opt/stdplus.ini`, `config.txt`, `script/`, `vipImage.bin`, `bt_ac_firm`, `kernelImage`,
  `u-boot.bin`, `compatlist.ini` into `/sysupdate/system`). The package has no `opt/wcp` member. Reason: `/opt`,
  `/usr`, `/lib` and `/sysupdate` are all on the radio's root UBIFS (208 MiB NAND partition; a real radio had
  31452 KiB free after a whole 5614 update, see "Flash budget"),
  and a full root during the updater's own extraction could leave the radio's files half-written (`script/` is no
  better: it is unpacked to `/sysupdate/system` on the same root before the radio's files).
- **The after-script installs the payload only after a space check**, once the stock after-script ended with
  status 0 (all radio files are in place by then): it removes an earlier `/opt/wcp`, takes `wcp/busybox` alone from
  the package on the stick (`/sysupdate/mntPoint/<PACK_NAME>`, else any `std_plus_pss-6.5inch*.tar` up to one
  folder deep) into `/tmp` (RAM) and checks its SHA-256 (it supplies `df` and `sha256sum`; the radio's own tools are
  not known to have them; about 260 KiB, the only thing of ours that ever goes into the radio's 5 MB `/tmp`), reads
  the free space of the root file system (`df -P -k /opt`), and needs our files' size on flash (`PAYLOAD_KB`, every
  file rounded up to 4 KiB plus 4 KiB per entry: 2728 KiB, see "Flash budget") **plus 24 MiB**
  (`MARGIN_KB`: the updater copies about 15 MiB of its own programs to `/sysupdate/backup` on the same file system
  (counted in the emulator's root; about 17.5 MiB if the radio's libQtCore is a real file; the radio's `/lib` unknown)
  at every later update). Only then `tar -xvf <pkg> wcp -C /opt`, every file checked against the manifest. Any
  failure (no package, unreadable or too little space, a damaged file, tar failing) removes `/opt/wcp` again:
  `launch.sh` stays the update file's, the mark is plain `5614`. Reason and numbers go to the console and to
  `wcp-install.txt` on the stick. The shipped script takes no setting from outside (only `R`, the rehearsal's test
  root); the rehearsal checks that.
- **Flash budget: our files take at most 6 MiB on the radio's flash** (`build_full.py` refuses more; now 2728 KiB, so 27304 KiB are needed).
  Measured on the owner's radio (15 Dec 2026, `wcp-install.txt`): **31452 KiB (30.7 MiB) free** on the root file
  system after a whole 5614 update. 24 MiB of that stay free for the updater's own backup at every later update, so
  about 6 MiB are ours. The first WCPFULL with the space check (7896 KiB of files, 32472 KiB needed) was 1020 KiB
  short there and, as designed, installed nothing. So:
  - On flash (`/opt/wcp`), uncompressed, only what is needed before the unpacking: `run.sh`, `boot.sh`, our
    `busybox` (with `tar`, `unxz`, `sha256sum`, `df`, `timeout`), `plugin/` (bound early in the test boot),
    `MANIFEST.sha256`, and **one archive, `programs.tar.xz`** (2.4 MB) with everything else (modules, `wcpd`,
    `hostapd`, Dropbear, firmware, small tools; 7.6 MB unpacked) and a manifest of its own. `build.py` makes it
    for busybox's small xz decoder: CRC32 check, plain LZMA2 (no ARM filter), 8 MiB dictionary.
  - **Nothing of ours goes into the radio's own `/tmp`** (a 5 MB tmpfs shared with its programs) except one link
    (`/tmp/run/wcp`) and, during an install, our busybox. `boot.sh` or `run.sh`, whichever comes first, mounts
    **our own tmpfs at `/tmp/wcp`** (24 MiB at most): only the one that creates the folder mounts on it (never over
    files), "mounted" is read from `/proc/mounts` only, and only if `MemFree + Cached` is at least 24 + 64 MiB
    (90112 KiB; unreadable counts as too little). No tmpfs, or too little RAM: nothing is bound, unpacked or
    started, the trigger becomes `wcp-test.failed`, the reason is on the card. A boot without the card trigger
    mounts nothing.
  - At the start of the test boot `run.sh` checks the archive's SHA-256 against the install-time manifest, unpacks
    it into `/tmp/wcp/bin` with our busybox, checks every file against the manifest inside the archive, logs the
    time (1.4–1.9 s in the native emulator; the radio is about 3–5 times slower) and the free RAM before and after
    (`Cached` counts tmpfs pages too, so the "after" figure hardly moves: the real cost is the "RAM disk used" figure), and runs everything from there. Any failure: logged, folder removed,
    nothing of ours runs. At the end the unpacked folder is removed; the tmpfs stays mounted until power-off (the
    bound plug-in keeps the stock file's alias, its flag and its log there).
  - `wcpd`'s fixed folder `/tmp/run/wcp` (sockets, `ui-state` for the Phones button, `ap.env`) is a link into the
    tmpfs, so WCPPHONES needed no change.
  - A reflash over an installed WCPFULL: the updater's backup (15–17.5 MiB) is made while our old 2.7 MiB are still
    there, from at least 24 MiB kept free, so 6.5 MiB or more stay spare.
- **The after-script also writes a read-only system report** into `wcp-install.txt` ("== system"), on every path
  (installed, not installed, stock script failed): uptimes, `/proc` (version, cmdline, meminfo, cpuinfo, mtd,
  mounts, modules), `df` of six folders, UBI numbers, `du` of `/sysupdate/{system,backup}`, a fixed list of
  `stdplus.ini` keys, `flag.ini`, `update_info.ini`, which tools the radio has, device nodes (listed, never
  opened), USB speed, the last 60 kernel lines. Each command runs under our busybox's `timeout` (3 s, KILL), the
  whole in the background with a 10 s kill, cut at 64 KiB; it changes nothing about the install. The file is the
  owner's (it names the radio): never commit or publish it.
- The stock scripts are unchanged: `config.txt` and `before_app_update.sh` are the update file's; the stock
  `after_app_update.sh` is kept byte for byte as `after_app_update.stock.sh` and runs first.
- Our steps run only after the stock after-script ended with status 0; on every path `AP_VER` then becomes 7.4.0.5 (W007;
  7.4.0.3 before).
- At run time nothing of ours starts without the SD card trigger (rules below).

The removers and the Phones add-on are small packages:
- `config.txt`: `kernel_update:0`, `bootloader_update:0`, `vip_update:0`, `bt_update:0`, `middleware_update:1`, and
  only `[file]:[opt/wcp]` (or `opt/wcpui`). Never list `opt` itself there (the updater then deletes
  `/pss1/stdplus.ini`). Never reuse the stock scripts in them (they wipe `/opt/gresfiles`, write the logo partition,
  wipe `/pss2/app_data`).
- `opt/stdplus.ini` in such a package is your own file with only `AP_VER` changed (the updater refuses an equal
  version). It is read by the updater, never installed.

Rules for our files and scripts (all packages):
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
- The version mark (`CUSTM_PQ`/`CUSTM_MQB`, at most 9 characters) shows the installed package in System
  information (`5614-W<build>`). The install also sets `AP_VER` to 7.4.0.5 on the radio (since W007; the package says
  7.4.0.4, the plain VW update 7.4.0.3): the updater's menu refuses only an equal version, so both the plain VW update
  (back to stock: VW's `launch.sh`, mark `5614`) and any WCPFULL are accepted afterwards. Static check (16 Dec 2026): only
  `sysupdate` compares `AP_VER` (plus a BT-only compatibility path not traced); `pwr_agent` passes the four numbers on in
  a version message whose consumers were not traced; the radio has never run with 7.4.0.5 (car-only unknown).
  `wcp-install.txt` still shows 7.4.0.4: its report is taken before the change.
- Recovery of last resort is the UART console inside the radio (3.3 V USB-serial adapter).

### The radio's update process (seen in the emulator with the radio's own `sysupdate`)

Hold the **Setup** key 5–6 s → Software update/versions → Update software → select the release → confirm. Normal
mode prepares and restarts into update mode, which mounts the USB stick, reads `PACK_NAME`, extracts
`opt/stdplus.ini`, `config.txt` and `script/`, checks the package type and version, parses `config.txt`, handshakes
with the VIP, runs `before_app_update.sh`, backs up the updater's own programs and libraries (about 15 MiB, to
`/sysupdate/backup` on the root file system), extracts each `[file]` item in `config.txt` order with
`tar -xvf "<pkg>" <item> -C /`, removes the backup, runs `after_app_update.sh`, restores the coding into
`/opt/stdplus.ini` and restarts. If one `tar` fails, the updater stops right there (later items not extracted, no
after-script) and leaves `FLAG_UPDATE_HOST_ERROR`: the next start restores the backup and comes back into the
updater, with the radio's files possibly half-written. Details: [FINDINGS.md](../research/FINDINGS.md),
`test/full-emulator/update-test/README.md`.

### What the updater checks, and who WCPFULL is for (read from the updater's code, 15 Dec 2026)

Behaviour only; the code positions are in the git-ignored `build/re/NOTES.md`.

- **Accepting a package** (normal mode, from the menu):
  - The package's `PACK_TYPE` must match the radio's brand and platform from its own `stdplus.ini` (VW PQ; VW PQ
    with high-speed CAN, MQB and Skoda are other types). Mismatch: error 6, "Variant conflict".
  - `AP_VER` must differ from the radio's. The compare finds the first differing number: newer and older are both
    accepted. **There is no downgrade protection.** An equal version is refused in normal mode only (error 6);
    in update mode it passes.
  - **Nothing else:** no part number, hardware version or region is compared. The package's `stdplus.ini` has no
    such fields, and the part number is only read for display. The 6.5" screen size only enters through the file
    name the updater looks for (`std_plus_pss-6.5inch*.tar`).
- **Chip parts** (each only if its `config.txt` flag is 1): kernel and bootloader are compared with the versions
  actually running (the updater writes them into `/opt/stdplus.ini` first), Bluetooth with the radio's `[VIP]
  BT_VER`, the VIP bootloader and program with the radio's `[VIP] VIPBL_VER`/`VIPAP_VER`. **Equality only:** any
  difference, older or newer, means a flash, and a missing VIP value means a flash too.
- **Scripts:** the updater runs `before_app_update.sh` before any kernel, bootloader or VIP write, and
  `after_app_update.sh` after the copy. It ignores the exit status of both. So a package script cannot stop an
  update cleanly; killing the updater would leave the update flag set (the next start goes straight back into the
  updater). That is why WCPFULL has no radio-side guard.
- **Which radios the 5614 file covers:** its VIP image lists 12 part numbers of the 035187 family (VW and Skoda PQ,
  among them 6RD035187, 6RD035187A and 6RD035187B). Whether the VIP itself refuses a foreign part number is unknown
  (it can report an error code).
- **Consequences:**
  - On a radio already on 5614 (same kernel, bootloader, Bluetooth and VIP versions) every chip step is skipped.
    Seen in the emulator for kernel, bootloader and Bluetooth; for the VIP inferred from the code (the emulated VIP
    has other numbers and was planned for a flash).
  - On any other VW PQ 6.5" radio it is accepted and acts like VW's own 5614 update: VIP, bootloader, kernel and
    Bluetooth go to the 5614 versions. From older software that is VW's normal update path (not tried here); from
    newer software a downgrade on hardware never tried, which can brick the radio, possibly beyond UART.
  - Hence the rule in every user document: **Noname 6RD035187B; tested on 5614; older acts like VW's 5614 update;
    newer: don't.** 6RD035187B is also the Desay version's part number; the Desay uses `.bin` updates and should
    ignore our `.tar` (inferred).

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
- Licences: the project is GPL-3.0 (see [THIRD-PARTY.md](../../THIRD-PARTY.md) for the code it builds on). Keep
  GPL-incompatible code (for example fdk-aac) out of published packages.

## 8. Where to continue

1. **First car run** with WCPFULL and the dongle, following [WCPFULL-STEPS.md](../car/WCPFULL-STEPS.md): dongle IDs, driver
   load, access point channel, the Apple chip's certificate size, the listen log (which requests the iPhone sends
   over Wi-Fi, which AirPlay profile it accepts), and the translator's timing log.
2. If the iPhone does not connect with the default profile: rerun with `wcp-airplay.txt` holding `carplay-hk`, then
   `appletv`. Not done yet: dialling the iPhone's `_carplay-ctrl._tcp` (`GET /ctrl-int/1/connect`).
3. Audio on the car: try `opus` first (the layout reported working on the Desay mod), then `pcm-typed`, then `pcm`.
4. Open car-only questions: whether `wcpbind` can bind on the radio's root file system, whether a plain `reboot`
   works in normal mode, whether the VIP sends STANDBY at ignition off and whether the dongle keeps power, whether
   the radio has BSD ptys for SSH, the radio's real CPU headroom (i.MX6 Solo, 1 × Cortex-A9, 800 MHz; the card
   test's `wcp-load.txt` measures it, also on a drive without the dongle).
5. Later: the Phones button package on the car (only after a good WCPFULL card run).
