# Contributing

Thank you for helping. The most useful contribution right now is a **report from a real radio**: nothing in this
project has run in a car yet.

## Reporting a test run

Open an issue with the "Test report / bug" template and include:

- the radio's **part number** and **software version** (System information, e.g. 6RD035187B / 5614);
- which **package** you flashed (WCPTEST8, WCPFULL, WCPPHONES, …) and the version mark shown afterwards;
- the **dongle**: make and model, and its USB ID (in `wcp-result.txt`, or `lsusb` on a computer);
- your **iPhone model and iOS version**, and the SD-card options you used (`wcp-airplay.txt`, `wcp-audio.txt`, …);
- the log files from the SD card: `wcp-result.txt`, and the other `wcp-*.txt` files that are there
  (`wcp-pairing.txt`, `wcp-wifi.txt`, `wcp-translate.txt`, `wcp-vmf.txt`, `wcp-listen.txt`, …), except
  `wcp-wifi-password.txt`.

**Before you attach logs, remove personal data:** your phone's name, Bluetooth and Wi-Fi addresses (MAC
addresses), serial numbers, the Wi-Fi password (`wcp-wifi-password.txt` is never needed), SSH keys, and anything
else you do not want public. Replacing them with `XX` is fine.

Never attach or link files from your radio's update (firmware, `stdplus.ini`, binaries): they belong to VW/Visteon
and must not be published.

## Code changes

1. Read [docs/DEVELOPING.md](docs/DEVELOPING.md) first, especially the package safety rules and the conventions.
2. Keep changes small and explain what you tested and where (unit tests, simulator, emulator, real radio). Say
   plainly what has **not** run on a real radio.
3. Run the relevant checks before sending a pull request:
   - `cargo test --release` in `wcpd/` (in the build container);
   - the end-to-end tests in `test/sim/` if you touched `wcpd`;
   - `package/rehearse.sh` if you touched anything in `package/`;
   - the emulator kits if you touched what runs on the radio.
4. Do not commit build output, packages, radio files, or reverse-engineering details such as code addresses or
   structure offsets of the radio's programs. Keep those in the git-ignored `build/re/` (see DEVELOPING.md).
5. By contributing you agree that your contribution is licensed under the project's licence (GPL-3.0).
