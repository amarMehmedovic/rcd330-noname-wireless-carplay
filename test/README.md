# Tests

Which test kit does what. Package rehearsal (install scripts on a fake radio folder) is not here: it is
`package/rehearse.sh`, usually run through `scripts/build/quick-build.sh --check …` or `--full`.

| Folder | What it tests | Runs on |
|---|---|---|
| [sim/](sim/) | Pretend iPhones (Python, and `fake-iphone-rs` in Rust), a pretend radio, a pretend Bluetooth controller, audio clips, and the end-to-end translator tests (`run_translator_*_e2e.py`) | Build container or the emulator |
| [airplay-pair-test/](airplay-pair-test/) | A real iPhone pairing over Wi-Fi with a laptop (no radio) | Laptop |
| [emulator/](emulator/) | The bare radio kernel: loading our modules, Bluetooth pairing | Bare-kernel emulator |
| [full-emulator/](full-emulator/README.md) | The whole radio's software in the emulator; shared helpers | Native Mac emulator |
| [full-emulator/phase3/](full-emulator/phase3/) | CarPlay inside the radio's software: stand-in client and plug-ins, the `p3` commands, wireless sessions | Native Mac emulator |
| [full-emulator/update-test/](full-emulator/update-test/README.md) | Our packages through the radio's own updater (install, reflash, back to stock), and the card test | Native Mac emulator |
| [full-emulator/hmi-screen/](full-emulator/hmi-screen/) | Screen layers for the emulator and the screen boot test | Native Mac emulator |
| [full-emulator/phones-poc/](full-emulator/phones-poc/) | Proofs of concept for the Phones button | Native Mac emulator |

The desk test (a real dongle on the Mac) is [scripts/desk-test.sh](../scripts/desk-test.sh). How to run each kit:
[docs/dev/DEVELOPING.md](../docs/dev/DEVELOPING.md) and [docs/dev/NATIVE-EMULATOR.md](../docs/dev/NATIVE-EMULATOR.md).
