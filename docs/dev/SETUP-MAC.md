# Setting up on a Mac (Apple silicon)

All building happens inside a Linux container, so the Mac itself only needs Docker and git.

## 1. Install

- **Docker**: [OrbStack](https://orbstack.dev) (lighter) or Docker Desktop. Turn on Rosetta for x86-64
  containers (OrbStack: on by default; Docker Desktop: Settings → General → "Use Rosetta").
- **git** (comes with the Xcode command line tools: `xcode-select --install`).
- Your 5614 update file, e.g. in `~/rcd330/std_plus_pss-6_5inch_5614_VW_PQ_ROW_CarPlayCallSoundFixed.tar`.
  It is not in the repository (VW/Visteon files are not published).

## 2. Get the repository and build the container

```sh
git clone https://github.com/amarMehmedovic/rcd330-noname-wireless-carplay.git
cd rcd330-noname-wireless-carplay
docker build -t rcd330-build .
```

## 3. Build everything

The macOS file system is case-insensitive, which breaks the Linux kernel tree, so the build folder is a
Docker volume (case-sensitive) rather than a folder on the Mac:

```sh
docker volume create rcd330-build
docker run --rm -it \
  -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro \
  rcd330-build bash -c 'FW=/fw/std_plus_pss-6_5inch_5614_VW_PQ_ROW_CarPlayCallSoundFixed.tar scripts/build/build-all.sh'
```

The first run takes a while (kernel clone and builds under Rosetta). Results: the ready-to-flash packages
(WCPFULL, the install package; WCPPHONES, WCPPHONESREMOVE) with their `SHA256SUMS` in the
repository's git-ignored `flash/` folder (see [flash/README.md](../../flash/README.md)), and in the volume
`build/packages/` (packages) and `build/out/` (modules, programs).

Older test packages stay in the volume. Put exactly one package on the USB stick: the updater takes any
`std_plus_pss-6.5inch*.tar`.

Single stages: append their names, e.g. `scripts/build/build-all.sh wcpd package`.

## 4. Emulator (optional, for testing)

See `test/full-emulator/README.md` and `scripts/emulator/build-emulator.sh`. It needs the dmaniaa/rcd330-fw
project and its QEMU fork built inside the same container (about 30 minutes the first time).

### Seeing the radio's screen

```sh
docker run --rm -it -p 127.0.0.1:5900:5900 -p 127.0.0.1:4444:4444 \
  -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro rcd330-build scripts/emulator/run-emulator.sh
```

After about two minutes the radio screen is on VNC at `localhost:5900` (no password). Open it with a VNC
viewer (TigerVNC or RealVNC Viewer; macOS Screen Sharing may insist on a password). The emulator
project's own Qt window, with the faceplate buttons and knobs, can be built natively on the Mac
(`brew install qt cmake`, then `tools/build_gui.sh` in `build/emulator/rcd330-fw`) and connects to the same
two ports. A screenshot from inside the container: `scripts/emulator/emulator-screenshot.py /work/screen.png`.

The stock 5614 screen program works in the emulator (knob, touches, pages). If the screen stays black
for more than ~5 minutes, the radio did not finish starting up: stop it (`docker rm -f rcd330-emu`) and
start it again.

## 5. Continuing the work

[DEVELOPING.md](DEVELOPING.md) holds the state of the project, how to test, the package safety rules and where to
continue. Run builds through `docker run … rcd330-build`, not on the Mac directly. The native emulator
([NATIVE-EMULATOR.md](NATIVE-EMULATOR.md)) runs on the Mac itself.
