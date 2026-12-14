# QEMU patches

Two fixes for the RCD 330 emulator's QEMU (dmaniaa's fork [qemu-rcd330](https://github.com/dmaniaa/qemu-rcd330)).
`scripts/build-native-emulator.sh` applies them. They are also kept as commits in a fork,
[amarMehmedovic/qemu-rcd330](https://github.com/amarMehmedovic/qemu-rcd330/tree/wireless-carplay-fixes) (branch
`wireless-carplay-fixes`). Background: [docs/NATIVE-EMULATOR.md](../../docs/NATIVE-EMULATOR.md).

| Patch | What it fixes |
|---|---|
| `qemu-chipidea-port-speed.patch` | The ChipIdea USB port reports the attached device's speed and sets the "SOF received" status bit each frame. The radio's kernel waits for that bit after resetting a high-speed device and hung without it |
| `qemu-imx-uart-no-false-overrun.patch` | The i.MX UART no longer flags a false receive overrun at the 32nd character, so typed or pasted console lines arrive intact |

## Licence

These patches modify QEMU and are licensed like the files they change: **GNU General Public License, version 2 or
(at your option) any later version** (GPL-2.0-or-later), as QEMU's `hw/usb/chipidea.c` and `hw/char/imx_serial.c`.
