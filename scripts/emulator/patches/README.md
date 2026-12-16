# QEMU patches

Two fixes for the RCD 330 emulator's QEMU (dmaniaa's fork [qemu-rcd330](https://github.com/dmaniaa/qemu-rcd330)).
`scripts/emulator/build-native-emulator.sh` applies them. They are also kept as commits in a fork,
[amarMehmedovic/qemu-rcd330](https://github.com/amarMehmedovic/qemu-rcd330/tree/wireless-carplay-fixes) (branch
`wireless-carplay-fixes`). Background: [docs/dev/NATIVE-EMULATOR.md](../../../docs/dev/NATIVE-EMULATOR.md).

**Both are upstream since qemu-rcd330 `95c4ccd8a3`** (15 Dec 2026, merge of PR #1, review follow-ups included). The build
script checks each patch first: if it reverts cleanly it is already in and is skipped; if it applies it is applied; if
neither, but the fix's marker is in the source (`PSPD` in `hw/usb`, `nfree - 1` in `hw/char/imx_serial.c`), it is skipped
with a note; otherwise the build stops. The files stay here for checkouts older than `95c4ccd8a3`.

| Patch | What it fixes |
|---|---|
| `qemu-chipidea-port-speed.patch` | The ChipIdea USB port reports the attached device's speed and sets the "SOF received" status bit each frame. The radio's kernel waits for that bit after resetting a high-speed device and hung without it |
| `qemu-imx-uart-no-false-overrun.patch` | The i.MX UART no longer flags a false receive overrun at the 32nd character, so typed or pasted console lines arrive intact |

## Licence

These patches modify QEMU and are licensed like the files they change: **GNU General Public License, version 2 or
(at your option) any later version** (GPL-2.0-or-later), as QEMU's `hw/usb/chipidea.c` and `hw/char/imx_serial.c`.
