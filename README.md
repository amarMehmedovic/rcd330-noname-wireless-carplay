# Wireless CarPlay for the VW RCD 330 "Noname" 187B (work in progress)

This project adds wireless Apple CarPlay to the **VW RCD 330 "Noname" (Visteon-style) 187B** car radio, using a
small **RTL8821CU** USB Wi-Fi + Bluetooth dongle. It was built for part number **6RD035187B, software 5614**
(Linux 3.0.35, CarPlay 210.81). It is inspired by
[mofman's wireless CarPlay mod for the Desay 187B](https://github.com/mofman/vw-rcd330-desay-b-version-air).
**Cable CarPlay keeps working**: the wireless side only runs when no iPhone is connected by cable, and it steps
aside when one is plugged in.

> **Status (December 2026): the base runs on a real radio; wireless CarPlay itself is not tested yet.**
> - **Proven on the real radio (without the dongle):** the install, the SD-card test switch, loading our plug-in
>   before CarPlay starts, cable CarPlay through it with normal sound, the logs.
> - **Proven with a real iPhone:** the wireless pairing and encryption code (tested from a laptop, not the radio).
> - **Emulator only:** everything with the dongle (Wi-Fi, Bluetooth, the translator, the picture), run against the
>   radio's own, unmodified software in an emulator. The first dongle test in the car is next.
>
> Rough odds that it ends up fully working: **30–50 %** (a judgment, not a measurement).

**Contents:**
[How it works](#how-it-works) ·
[What works so far](#what-works-so-far) ·
[What you need](#what-you-need) ·
[The packages](#the-packages) ·
[Features](#features) ·
[Safety design](#safety-design) ·
[Trying it](#trying-it-at-your-own-risk) ·
[Building](#building) ·
[Emulator](#emulator) ·
[Documentation](#documentation) ·
[Repository](#everything-in-the-repository) ·
[Credits](#credits-and-licences) ·
[Disclaimer](#disclaimer)

## How it works

The Desay mod only switches on wireless code that Desay's CarPlay software (AirPlay 280.33) already has. The
Noname's CarPlay software (210.81) has none of it: no wireless pairing and no encryption for Wi-Fi. So this
project adds a **translator**:

```
iPhone ──Bluetooth + Wi-Fi──► RTL8821CU dongle ──► wcpd (pairing, encryption, translator)
                                                        │  looks like a cable session
                                                        ▼
                                        radio's own carplayd + CarPlay screen
```

1. **Bluetooth:** `wcpd` pairs with the iPhone and tells it the Wi-Fi name and password (iAP2 over Bluetooth),
   the way every wireless CarPlay head unit does.
2. **Wi-Fi:** the dongle runs an access point (hostapd + DHCP), and the iPhone joins it.
3. **Pairing and encryption:** the iPhone expects wireless-era AirPlay pairing (pair-setup, pair-verify, an
   encrypted channel). `wcpd` does that part itself, because the radio's 210.81 software can't.
4. **Translation:** `wcpd --translate` feeds the radio's own CarPlay program (`carplayd`) a session that looks
   like a cable connection. Video and controls pass through, re-encrypted the way the radio expects.
5. **Screen:** `wcp-vmf` sends the radio's screen software the same messages it gets for a cable phone. You see
   the usual "New device detected… Connect" page, then CarPlay. Known phones connect straight away.
6. **Plug-in wrapper:** `wcpdev.so` sits in front of the radio's CarPlay device plug-in. It passes every call
   through unchanged and only adds a "network ready" signal while a wireless session runs with no cable iPhone.

Sound is the biggest open question. The radio's CarPlay software takes plain PCM only; over Wi-Fi the iPhone
probably sends AAC or Opus, so the translator can decode them (see [Features](#features)).

## What works so far

| Part | State |
|---|---|
| Install package on the real radio (version mark `5614-W…`), SD-card test switch, plug-in loaded before CarPlay, cable CarPlay through it | **Real radio** (no dongle): works, sound normal with the two-knob restart |
| Kernel modules for the radio's 3.0 kernel (cfg80211, Bluetooth, btusb, RTL8821CU) | Load in the emulator; symbol checksums match the radio's kernel |
| Wi-Fi access point (hostapd, WPA2) + DHCP | A simulated phone joins and gets an address |
| Bluetooth pairing, iAP2, Wi-Fi handover (`wcpd`) | A simulated iPhone pairs |
| Wireless AirPlay pairing (pair-setup / pair-verify, encrypted channel) | **A real iPhone paired** (tested from a laptop, not the radio) |
| Translator + plug-in wrapper + screen messages, with a fake iPhone | Emulator: CarPlay page opens, video frames reach the radio's screen code, the phone is remembered, a cable takes over |
| Update packages | Emulator: **installed and removed by the radio's own updater**; after removal the radio's files are byte-identical to stock |
| Phones button | Emulator: drawn, touched and removed safely; real `wcpd` answered it |
| Sound | Decoders in the install package (picked with `wcp-audio.txt`), tested off-radio and in the emulator; what the iPhone sends over Wi-Fi to this radio is unknown |

Not yet seen anywhere: the real dongle, a real iPhone talking to the radio over Wi-Fi, the radio's Apple
authentication chip in use, and the radio's video decoder with a wireless stream.

## What you need

- **The radio:** VW RCD 330 "Noname" 187B whose System information shows **Software 5614**, **Part number
  6RD035187B** and **Bluetooth C210**. **Only these radios.** The install package is a whole 5614 update: on
  another software version it would rewrite (downgrade, on newer radios) the radio's chips and could brick it, and
  it cannot refuse such a radio by itself (see [The packages](#the-packages)). 6RD035187B is also the part number
  of the Desay version, which this project is not for.
- **Your own radio update file** for that software (`std_plus_pss-6.5inch_5614_…tar`). Nothing from it is in
  this repository, and the packages are built from it on your machine.
- **An RTL8821CU USB dongle** with Wi-Fi and Bluetooth, for example the ALFA AWUS036EACS or a similar
  RTL8821CU stick (USB ID `0bda:c820`; many first show up as a virtual CD, `0bda:1a2b`, which `wcp-eject` handles).
- An **SD card** (to switch the test on and to collect the logs) and a **FAT32 USB stick** (for the package).
- A computer with Docker to build (Linux or a Mac; see [docs/dev/SETUP-MAC.md](docs/dev/SETUP-MAC.md)).
- For emergencies: a 3.3 V USB-serial adapter for the radio's UART console.

## The packages

None of these are published. You build them yourself from your own update file (see [Building](#building)); they
land in the git-ignored [`flash/`](flash/README.md) folder. Put **exactly one** on the USB stick.

| Package | What it does |
|---|---|
| **WCPFULL** | **The install package.** Your whole stock 5614 update plus the wireless files: `/opt/wcp` and two background lines in the start script, which do nothing unless an SD card holds `wcp-test`. System information then shows **5614-W** and the build number (e.g. 5614-W007). Car steps on one page: [docs/car/CAR-STEPS.md](docs/car/CAR-STEPS.md); full reference and risks: [docs/car/WCPFULL-STEPS.md](docs/car/WCPFULL-STEPS.md) |
| **WCPPHONES** | Add-on: the Phones button on the App-Connect screen. Goes on after WCPFULL, once a card test went well; flashing WCPFULL again turns it off. [docs/car/WCPPHONES-STEPS.md](docs/car/WCPPHONES-STEPS.md) |
| *(no remover)* | **Back to stock: flash your plain VW 5614 update** (accepted since W007; WCPREMOVE is gone). It brings back VW's start script (our lines and the Phones button off) and the version 5614; our folders stay on the radio, unused. Leaving the SD card out already turns our part off |
| **WCPPHONESREMOVE** | Undo of the Phones button only (the wireless part stays) |

**WCPFULL: read this before flashing.**
- **Only for radios already showing Software 5614, Part number 6RD035187B and Bluetooth C210** in System
  information (or hold Setup 5–6 s → Software update/versions). Check before flashing.
- **The package cannot enforce this.** The radio's updater only checks brand and platform (VW PQ) and that the
  version is *different* from the radio's (older and newer both pass). It checks no part number, hardware version
  or region, and it ignores whether the update's scripts fail.
- **On any other software version it rewrites the chips** (VIP bootloader and program, bootloader, kernel,
  Bluetooth) with the 5614 ones, a **downgrade** on newer radios, onto hardware they were never tried on. That
  could brick the radio, possibly beyond what the UART console can fix.
- **Desay radios:** 6RD035187B is also the Desay version's part number. Desays use `.bin` updates and should ignore
  this file; this project is for the Noname only.
- **On a 5614 radio** the chip parts are skipped because their versions are equal (seen in the emulator for kernel,
  bootloader and Bluetooth; for the VIP inferred from the updater's code, since the real radio's VIP versions were
  never read).
- Like any full reinstall it **wipes paired phones** and the phonebook, and it rewrites the boot logo partition.
- **Keep the power on** (engine running or a charger) until the radio has restarted by itself.

## Features

- **Wireless CarPlay translator** with cable priority: a cable iPhone always wins, and the wireless side stays out
  of the way.
- **Phone name on the App-Connect tile:** the radio's App-Connect tile and "Connecting" page show the iPhone's
  name, as for a cable phone.
- **Phones button** (separate add-on): a list of up to 5 known phones on the App-Connect screen, to switch phones,
  forget one or add a new one.
- **Audio presets** on the SD card (`wcp-audio.txt`): `pcm` (default), `pcm-typed`, or `opus` (decodes AAC-LC
  media and Opus voice to PCM for the radio, and encodes the microphone to Opus). The decoders (FFmpeg `aac_fixed`,
  libopus) are in the install package's `wcpd`; without the file it behaves exactly as before.
- **Load log** during an SD-card test (`wcp-load.txt`): the radio's CPU, memory and busiest programs every 10 s,
  also on a test drive without the dongle, to measure the stock radio (FM, USB music, cable CarPlay).
- **Standby grace time:** when the car goes to standby, the session ends cleanly; Wi-Fi and Bluetooth stay up for
  a while (120 s by default, set with `wcp-standby.txt`) so a quick restart reconnects.
- **SSH for testing only:** Dropbear runs only during an SD-card test, only on the dongle's own Wi-Fi, and only
  with a key from the card (no passwords). See [SECURITY.md](SECURITY.md).
- **AirPlay profiles** on the SD card (`wcp-airplay.txt`), to try what the iPhone accepts.
- Logs, including a timing log of the video stream, are written to the SD card.

## Safety design

- WCPFULL is your own stock 5614 update, every original file byte for byte, with the radio's own scripts unchanged
  and run first; our steps run only after the radio's after-script ended with status 0. Our part adds one folder
  and two lines to the radio's start-up script, and keeps a copy of the original. The removers and the Phones
  add-on change no kernel, bootloader, VIP or Bluetooth firmware.
- Our files are never unpacked by the radio's updater. The after-script copies them only once all of the radio's own
  files are in place, and only if the radio has room for them plus 24 MiB to spare; otherwise nothing of ours is
  installed and the radio is a plain 5614 (see [WCPFULL-STEPS.md](docs/car/WCPFULL-STEPS.md)).
- The build refuses any update file that is not a whole 5614 6.5" VW PQ ROW update, and warns if it is not the
  tested one.
- Every file is checked against a checksum list before the start-up script is touched.
- **Without an SD card holding a file named `wcp-test`, nothing of ours runs.** One small script watches the
  radio's list of mounted cards (in memory) and looks at a card's files only when it goes in.
- The test runs once per trigger: the script renames `wcp-test` before doing anything, and the logs go to the card
  (copied about once a minute).
- **The radio never restarts itself.** A plain restart by our script upset the radio's sound (the restart did not go
  through the VIP, the chip that runs the amplifier). You restart it with the two knobs to start the test.
- The Wi-Fi password is random for each test (or your own, from the card).
- Back to stock = flash your plain VW 5614 update (accepted since W007: WCPFULL leaves the software version 7.4.0.5 on
  the radio, and the menu refuses only an equal version). VW's start script comes back byte for byte, the version mark
  is 5614 again; our folders stay on the radio, unused.
- Last-resort recovery is the radio's UART console (a 3.3 V USB-serial adapter).
- No VW, Visteon or Apple files are in this repository. The packages are built from your own update file.

## Trying it (at your own risk)

Read the [Disclaimer](#disclaimer) first.

1. Check System information: **Software 5614, Part number 6RD035187B, Bluetooth C210**. Anything else: stop.
2. Build the packages from your own 5614 update file (see [Building](#building)).
3. Copy **only** `…WCPFULL.tar` to a FAT32 USB stick and check its checksum against `flash/SHA256SUMS`. Engine
   running or a charger on. In the car, hold **Setup for 5–6 s** → Software update/versions → Update software →
   select the release → confirm. Wait until the radio has restarted by itself.
4. System information then shows software **5614-W** and the build number (e.g. 5614-W007). Pair your phone again
   (the update wiped the list).
5. Follow [docs/car/CAR-STEPS.md](docs/car/CAR-STEPS.md) (one page; full reference [docs/car/WCPFULL-STEPS.md](docs/car/WCPFULL-STEPS.md)): the SD card trigger, the dongle, and what to bring back.
   Leaving the SD card out turns our part off.

If you try it, please report what happened (see [CONTRIBUTING.md](CONTRIBUTING.md)); every real-radio log helps.

## Building

Everything is built from source in a Docker container (Ubuntu 24.04), as described in
[docs/dev/SETUP-MAC.md](docs/dev/SETUP-MAC.md) and [docs/dev/BUILDING.md](docs/dev/BUILDING.md):

```sh
docker build -t rcd330-build .
docker volume create rcd330-build
docker run --rm -it -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro rcd330-build \
    bash -c 'scripts/fetch-deps.sh && FW=/fw/<your 5614 update>.tar scripts/build-all.sh'
```

`fetch-deps.sh` downloads the Linux 3.0 tree (i.MX6), the RTL8821CU driver, the iAP2 library and the other
sources (versions pinned). `build-all.sh` builds the kernel modules, userland, `wcpd` (with the audio decoders:
FFmpeg's `aac_fixed` and libopus, from their release tarballs), the plug-in and `wcp-vmf`, then the packages into
`flash/`. The install package WCPFULL is made by `package/build_full.py` from your update
file; it refuses anything but a whole 5614 6.5" VW PQ ROW update.

The build reads the radio's kernel from your update file (to match symbol checksums), links the plug-in and
`wcp-vmf` against the radio's own libraries (never shipped), and takes the version file for the package. Nothing
from it goes into this repository.

## Emulator

**The emulator is dmaniaa's work, not this project's.** [dmaniaa/rcd330-fw](https://github.com/dmaniaa/rcd330-fw)
and its QEMU fork [dmaniaa/qemu-rcd330](https://github.com/dmaniaa/qemu-rcd330) emulate the RCD 330's main chip
(i.MX6) and its VIP microcontroller (RH850) well enough to boot the radio's own, unmodified software, screen and
all. Without it none of the testing here would have been possible.

What this project added on top:
- two QEMU fixes, as patches in [`scripts/patches/`](scripts/patches/README.md) and in the fork
  [amarMehmedovic/qemu-rcd330](https://github.com/amarMehmedovic/qemu-rcd330/tree/wireless-carplay-fixes) (branch
  `wireless-carplay-fixes`; offered upstream, under review): USB devices at high speed, and typed or pasted
  console lines no longer losing characters;
- a native macOS build with USB passthrough (a real USB device can be handed to the emulated radio);
- small tools to take screenshots, tap the screen and press the radio's buttons, plus the CarPlay and update test
  kits in `test/full-emulator/`.

```sh
scripts/build-native-emulator.sh          # ~2.5 min; work folder ~/rcd330-native-emu (outside the repo)
scripts/run-native-emulator.sh            # screen on VNC 127.0.0.1:5900, console in the terminal
scripts/run-native-emulator.sh --usb-host VID:PID   # pass a real USB device (e.g. the dongle) to the radio
```

See [docs/dev/NATIVE-EMULATOR.md](docs/dev/NATIVE-EMULATOR.md) and [docs/dev/DEVELOPING.md](docs/dev/DEVELOPING.md) (testing).

## Documentation

All documents, sorted by folder: [docs/README.md](docs/README.md).

| Document | What it covers |
|---|---|
| [CAR-STEPS.md](docs/car/CAR-STEPS.md) | **For the car, one page:** flash, card test, two-knob restart, what to bring back |
| [DONGLE-TRIP.md](docs/car/DONGLE-TRIP.md) | The first wireless try with the dongle (checklist) |
| [DEVELOPING.md](docs/dev/DEVELOPING.md) | **Start here to work on the project:** state, architecture, building, testing, package safety rules, conventions, next steps |
| [FINDINGS.md](docs/research/FINDINGS.md) | What the radio's software contains and why the translator is needed |
| [translator-design.md](docs/design/translator-design.md) | How the translator works, step by step; its logs |
| [dual-mode-plugin.md](docs/design/dual-mode-plugin.md) | The plug-in wrapper, and how cable CarPlay stays untouched |
| [phase3-airplay-server.md](docs/design/phase3-airplay-server.md) | How the radio's AirPlay server and screen software behave (emulator runs) |
| [phase3-device-plugin.md](docs/design/phase3-device-plugin.md) | How the radio's CarPlay device plug-in and client library behave |
| [audio-format-research.md](docs/research/audio-format-research.md) | Sound formats: what the radio takes vs what the iPhone sends |
| [alps-route-plan.md](docs/research/alps-route-plan.md) | Plan: the Bluetooth start over the radio's own Bluetooth module instead of the dongle's (research: [alps-bluetooth-research.md](docs/research/alps-bluetooth-research.md)) |
| [auto-reconnect-plan.md](docs/research/auto-reconnect-plan.md) | Plan: CarPlay coming back by itself after a start |
| [phones-button-research.md](docs/research/phones-button-research.md) | The Phones button: research, design and test results |
| [airplay-pair-test.md](docs/car/airplay-pair-test.md) | Pairing a real iPhone from a laptop |
| [WCPFULL-STEPS.md](docs/car/WCPFULL-STEPS.md) | **The owner sheet:** who it is for, installing, the car test, the risks, reading the logs, undo |
| [WCPPHONES-STEPS.md](docs/car/WCPPHONES-STEPS.md) | Installing and removing the Phones button |
| [BUILDING.md](docs/dev/BUILDING.md) | Manual build steps and the toolchain |
| [SETUP-MAC.md](docs/dev/SETUP-MAC.md) | Setting up a Mac (Docker, build volume, Docker-based emulator) |
| [NATIVE-EMULATOR.md](docs/dev/NATIVE-EMULATOR.md) | The native Mac emulator, USB passthrough, testing with it |
| [flash/README.md](flash/README.md) | The ready-to-flash files and putting one on a USB stick |
| [kernel/tools/README.md](kernel/tools/README.md) | Recovering the radio kernel's symbol checksums |
| [test/full-emulator/README.md](test/full-emulator/README.md), [update-test/README.md](test/full-emulator/update-test/README.md) | The emulator test kits |
| [THIRD-PARTY.md](THIRD-PARTY.md) | Third-party code and licences |
| [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md) | Reporting results, contributing, security |

## Everything in the repository

### Top level

| Path | What it is |
|---|---|
| `README.md` | This file |
| `Dockerfile` | The build environment (Ubuntu 24.04 with the cross compilers) |
| `LICENSE`, `THIRD-PARTY.md` | GPL-3.0; third-party code and licences |
| `CONTRIBUTING.md`, `SECURITY.md`, `.github/` | How to report and contribute; issue template |
| `.gitignore` | Keeps build output, packages, kernel modules and `flash/` contents out of git |

### `wcpd/`: the main program (Rust, runs on the radio)

| File | What it does |
|---|---|
| `main.rs` | Start-up, command-line modes (pairing, listen test, `--translate`, `--power-watch`) |
| `hci.rs` | Brings up the Bluetooth adapter without the BlueZ tools |
| `bt.rs`, `ssp_agent.rs`, `phones.rs` | Bluetooth pairing (auto-accept), remembered phones, the last phone |
| `session.rs`, `proto.rs` | iAP2 over Bluetooth: framing, retransmission, the wireless CarPlay messages (Wi-Fi details) |
| `mfi.rs` | Reads the radio's Apple authentication chip (`/dev/i2c-2`) |
| `control.rs`, `ui.rs` | Control socket and multi-phone handling (`ui.sock` for the Phones button), carried over from mofman's wcp |
| `airplay.rs`, `probe.rs` | The listen test: AirPlay stand-in, mDNS (`_airplay._tcp`), request log; the advertised profiles |
| `hap.rs` | Wireless pairing: pair-setup (SRP-6a), pair-verify, the encrypted channel |
| `translate/mod.rs` | The translator: one wireless session in, one wired-style session out |
| `translate/radio.rs`, `rtsp.rs` | The connection to the radio's own AirPlay server (TCP 5000) |
| `translate/info.rs`, `plist.rs` | The `/info` answer the iPhone gets; binary property lists |
| `translate/keys.rs` | Every key and cipher, on both sides |
| `translate/media.rs` | Relays timing, screen (re-keyed) and audio |
| `translate/audio.rs`, `audio_session.rs`, `codec.rs`, `transcode.rs` | Audio presets, stream ownership, decoders and the microphone encoder |
| `translate/events.rs` | The event channel (Siri, mode changes) between iPhone and radio |
| `translate/vmf.rs` | Drives `wcp-vmf`: tells the radio's screen software about the phone and its name, and yields to a cable |
| `translate/stats.rs` | The timing log (`stat` lines every 2 s) |
| `power.rs` | Standby watcher (`--power-watch`): follows the radio's power mode for the standby grace time |
| `codec/wcp_codec.c`, `build.rs` | C glue for the optional audio decoders |

### Other programs that run on the radio

| Path | What it is |
|---|---|
| `plugin/wcpdev.c` | The plug-in wrapper (`wcpdev.so`) in front of the radio's CarPlay device plug-in |
| `plugin/wcpbind.c` | Puts the wrapper in place at start-up (bind mount, with a timeout) and takes it away |
| `plugin/wcp-radio-hook.sh` | Hook script the translator can call at session start and end |
| `plugin/build.sh`, `plugin/test/` | Build, and a host test with a stand-in for the stock plug-in |
| `radio/vmf/wcp-vmf.c`, `build.sh` | Speaks the radio's internal message bus (VMF) for the translator |
| `wcpui/` | The Phones button add-on (`libwcpui.so`, `libwcpui-hmi.so`, `check.sh`), its build and host test |
| `tools/rtk-btfw/` | Loads the Realtek Bluetooth firmware into the dongle (from mofman's wcp) |
| `tools/wcp-eject/` | CD-mode eject for dongles that start as a virtual CD (from mofman's wcp) |
| `userland/dropbear-*` | Build options and a small patch for Dropbear (SSH for test rounds; key login only, test window only) |

### `package/`: the update packages

| File | What it is |
|---|---|
| `build.py` | Builds WCPPHONES and WCPPHONESREMOVE, and WCPTEST8 (only a build step for WCPFULL), from your own update file (only the version file is taken from it) |
| `build_full.py`, `full_after.sh` | Builds WCPFULL, the install package (the whole stock update plus the wireless files; input check first), and its after-script wrapper |
| `after_install.sh` | Run by the radio's updater (inside WCPFULL's after-script): adds our start-up lines |
| `phones_install.sh`, `phones_remove.sh` | The same for the Phones button add-on |
| `boot.sh` | Second start of a test: puts the plug-in wrapper in place (10 s limit) |
| `run.sh` | Looks for the SD card trigger; loads drivers, starts Wi-Fi, Bluetooth, SSH and the translator; writes logs to the card |
| `rehearse.sh` | Runs the install and remove scripts on a fake radio folder and checks every file |

### `kernel/`: drivers for the radio's kernel

| Path | What it is |
|---|---|
| `config-radio-5614`, `config-modules` | The radio's own kernel configuration, plus what we add as modules |
| `linux-commit.txt`, `rtl8821cu-commit.txt` | Exact source versions used |
| `patches/` | Kernel and driver patches, GPL-2.0 ([README](kernel/patches/README.md)) |
| `tools/` | Scripts that unpack the radio's kernel, recover its symbol checksums and check our modules match ([README](kernel/tools/README.md)) |

### `userland/`

Build configurations for hostapd (Wi-Fi access point), busybox (for the radio and the emulator tests),
wpa_supplicant (the pretend phone in tests) and Dropbear. All static, built with musl.

### `scripts/`

| File | What it does |
|---|---|
| `fetch-deps.sh`, `build-all.sh` | Download sources; build everything (`FW=` your update file) |
| `build-emulator.sh`, `run-emulator.sh` | The older Docker-based emulator |
| `build-native-emulator.sh`, `run-native-emulator.sh` | The native Mac emulator with USB passthrough |
| `patches/qemu-*.patch` | Our QEMU fixes (USB port speed, console typing) ([README](scripts/patches/README.md)) |
| `native-console/` | Start the native emulator in the background and type into its console |
| `emulator-screenshot.py`, `emulator-tap.py`, `emulator-key.py` | Screenshot, touch, and hard keys (e.g. hold Setup) for the emulated radio |

### `test/`

| Path | What it is |
|---|---|
| `sim/` | Pretend iPhones (Python and `fake-iphone-rs` in Rust), a pretend radio, a pretend Bluetooth controller, synthetic audio clips, and the end-to-end tests |
| `airplay-pair-test/` | Small program that lets a real iPhone pair over Wi-Fi from a laptop |
| `emulator/` | Boot scripts for the bare radio kernel (module loading, Bluetooth pairing) |
| `full-emulator/phase3/` | The CarPlay test kit inside the radio's software: stand-in client and plug-ins, the `p3` commands |
| `full-emulator/update-test/` | Runs our packages through the radio's own updater (emulator-only patches stay in the test) |
| `full-emulator/hmi-screen/`, `phones-poc/` | Screen layer helpers, the screen boot test, the Phones button proofs of concept |
| `full-emulator/` (other files) | Shared helpers: native install, safe unpacking, a glibc shim, diagnostics |

### Other folders

| Path | What it is |
|---|---|
| `docs/` | See [Documentation](#documentation) |
| `flash/` | Ready-to-flash packages (git-ignored except its [README](flash/README.md)) |
| `re/` | Small generic ARM disassembly helpers |
| `build/`, `carplayd/` | Build output and reverse-engineering notes; the fetched lvalen91/carplayd sources (both git-ignored, never published) |

## Credits and licences

- **mofman** — [vw-rcd330-desay-b-version-air](https://github.com/mofman/vw-rcd330-desay-b-version-air) (GPL-3.0):
  the wireless CarPlay mod for the Desay 187B that inspired this project. `wcpd`'s Bluetooth, iAP2 and Wi-Fi
  handover core and the `rtk-btfw` / `wcp-eject` tools are ported from its `wcp`. This repository is GPL-3.0 too.
- **dmaniaa** — the emulator [rcd330-fw](https://github.com/dmaniaa/rcd330-fw) (MIT) and the QEMU fork
  [qemu-rcd330](https://github.com/dmaniaa/qemu-rcd330) (QEMU, GPL-2.0). This project's two QEMU fixes are in
  [amarMehmedovic/qemu-rcd330](https://github.com/amarMehmedovic/qemu-rcd330/tree/wireless-carplay-fixes) and offered
  upstream (pull request under review).
- **lvalen91** — [carplayd](https://github.com/lvalen91/carplayd) (public domain): the iAP2 library and Bluetooth
  modules `wcpd` builds on, fetched by `scripts/fetch-deps.sh`, and a protocol reference throughout.
- **Dropbear SSH** (MIT), **FFmpeg** `aac_fixed` (LGPL-2.1-or-later; statically linked into `wcpd`, exact sources
  and build settings in [THIRD-PARTY.md](THIRD-PARTY.md)), **libopus** (BSD-3-Clause), **FreeType**
  (headers only; FTL or GPL-2.0), **Linux**, the **RTL8821CU driver** and **busybox** (GPL-2.0), **hostapd**
  (BSD-3-Clause), **musl** (MIT), and the RustCrypto crates (MIT/Apache-2.0).
- Full list with what is used where: [THIRD-PARTY.md](THIRD-PARTY.md).
- No VW, Visteon or Apple files are included. You need your own update file to build the packages.

## Disclaimer

- This is an independent hobby project. It is **not affiliated with, authorised, sponsored or endorsed by
  Volkswagen, Visteon or Apple**. Volkswagen, Apple, CarPlay, iPhone and other names are trademarks of their
  respective owners and are used here only to describe what the project works with.
- **Flashing modified software can make your radio unusable.** Everything here is provided as is, without any
  warranty (see [LICENSE](LICENSE)). You use it entirely **at your own risk**, including any effect on your car,
  its warranty, or its safety while driving.
- Nothing here has run in a car yet. If an update goes wrong, recovery may need opening the radio and using its
  **UART console** with a 3.3 V USB-serial adapter.
- Do not interact with the radio or your phone in ways that distract you while driving.
