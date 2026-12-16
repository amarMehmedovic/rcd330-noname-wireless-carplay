# Repository layout

## Top level

| Path | What it is |
|---|---|
| `README.md` | The project overview |
| `Dockerfile` | The build environment (Ubuntu 24.04 with the cross compilers) |
| `LICENSE`, `THIRD-PARTY.md` | GPL-3.0; third-party code and licences |
| `CONTRIBUTING.md`, `SECURITY.md`, `.github/` | How to report and contribute; issue template |
| `.gitignore` | Keeps build output, packages, kernel modules and `flash/` contents out of git |

## `wcpd/`: the main program (Rust, runs on the radio)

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

## Other programs that run on the radio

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

## `package/`: the update packages

| File | What it is |
|---|---|
| `build.py` | Builds WCPPHONES and WCPPHONESREMOVE, and WCPTEST8 (only a build step for WCPFULL), from your own update file (only the version file is taken from it) |
| `build_full.py`, `full_after.sh` | Builds WCPFULL, the install package (the whole stock update plus the wireless files; input check first), and its after-script wrapper |
| `after_install.sh` | Run by the radio's updater (inside WCPFULL's after-script): adds our start-up lines |
| `phones_install.sh`, `phones_remove.sh` | The same for the Phones button add-on |
| `boot.sh` | Second start of a test: puts the plug-in wrapper in place (10 s limit) |
| `run.sh` | Looks for the SD card trigger; loads drivers, starts Wi-Fi, Bluetooth, SSH and the translator; writes logs to the card |
| `rehearse.sh` | Runs the install and remove scripts on a fake radio folder and checks every file |

## `kernel/`: drivers for the radio's kernel

| Path | What it is |
|---|---|
| `config-radio-5614`, `config-modules` | The radio's own kernel configuration, plus what we add as modules |
| `linux-commit.txt`, `rtl8821cu-commit.txt` | Exact source versions used |
| `patches/` | Kernel and driver patches, GPL-2.0 ([README](../../kernel/patches/README.md)) |
| `tools/` | Scripts that unpack the radio's kernel, recover its symbol checksums and check our modules match ([README](../../kernel/tools/README.md)) |

## `userland/`

Build configurations for hostapd (Wi-Fi access point), busybox (for the radio and the emulator tests),
wpa_supplicant (the pretend phone in tests) and Dropbear. All static, built with musl.

## `scripts/`

| Path | What it does |
|---|---|
| `build/build-all.sh`, `build/fetch-deps.sh` | Build everything (`FW=` your update file); download the pinned sources |
| `build/quick-build.sh` | Fast rebuild of only what changed, plus chosen rehearsal sections (`--check`, `--full`, `--status`) |
| `build/bump-build.sh` | Raises the build number (`5614-Wnnn`) before a build that goes to the car |
| `emulator/build-native-emulator.sh`, `emulator/run-native-emulator.sh` | The native Mac emulator with USB passthrough |
| `emulator/build-emulator.sh`, `emulator/run-emulator.sh` | The older Docker-based emulator |
| `emulator/native-console/` | Start the native emulator in the background and type into its console |
| `emulator/emulator-screenshot.py`, `emulator-tap.py`, `emulator-key.py` | Screenshot, touch, and hard keys (e.g. hold Setup) for the emulated radio |
| `emulator/patches/qemu-*.patch` | Our QEMU fixes (USB port speed, console typing; upstream now) ([README](../../scripts/emulator/patches/README.md)) |
| `desk-test.sh`, `desk-test/` | Desk test: a real dongle on the Mac, passed into the emulated radio, with a live check list |

## `test/`

| Path | What it is |
|---|---|
| `sim/` | Pretend iPhones (Python and `fake-iphone-rs` in Rust), a pretend radio, a pretend Bluetooth controller, synthetic audio clips, and the end-to-end tests |
| `airplay-pair-test/` | Small program that lets a real iPhone pair over Wi-Fi from a laptop |
| `emulator/` | Boot scripts for the bare radio kernel (module loading, Bluetooth pairing) |
| `full-emulator/phase3/` | The CarPlay test kit inside the radio's software: stand-in client and plug-ins, the `p3` commands |
| `full-emulator/update-test/` | Runs our packages through the radio's own updater (emulator-only patches stay in the test) |
| `full-emulator/hmi-screen/`, `phones-poc/` | Screen layer helpers, the screen boot test, the Phones button proofs of concept |
| `full-emulator/` (other files) | Shared helpers: native install, safe unpacking, a glibc shim, diagnostics |

## Other folders

| Path | What it is |
|---|---|
| `docs/` | See the [documentation index](../README.md) |
| `tools/re/` | Small generic ARM disassembly helpers |
| `tools/alps-phase0*.sh` | Alps route, phase 0: message spy over SSH from a laptop |
| `flash/` | Ready-to-flash packages (git-ignored except its [README](../../flash/README.md)) |
| `build/`, `carplayd/` | Build output and reverse-engineering notes; the fetched lvalen91/carplayd sources (both git-ignored, never published) |
