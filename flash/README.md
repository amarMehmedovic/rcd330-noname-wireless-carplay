# flash/: the files you put on the USB stick

This folder is ignored by git (only this README is tracked). `scripts/build/build-all.sh` copies the finished
update packages here, with their checksums in `SHA256SUMS`. They are built from your own radio update file,
so **never commit or share them**.

> **WCPFULL is the complete VW 5614 update plus our files**, for the Noname 187B (Part number 6RD035187B; not the
> Desay). Tested on a radio already on 5614. From older software it updates the radio to 5614 like VW's own file;
> from newer software it downgrades it to 5614 (chips included), like VW's own file. Only 5614 is tested here.
> Details: [docs/car/WCPFULL-STEPS.md](../docs/car/WCPFULL-STEPS.md).

| File | Use |
|---|---|
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar` | **The install package.** Your whole stock 5614 update plus the wireless files; version mark 5614-W<build number>. Wipes paired phones like any stock reinstall; keep the power on. Steps, card test and risks: [docs/car/WCPFULL-STEPS.md](../docs/car/WCPFULL-STEPS.md) |
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONES.tar` | Add-on: the Phones button on App-Connect. After WCPFULL, and only after a card test went well; flashing WCPFULL again turns it off. Steps: [docs/car/WCPPHONES-STEPS.md](../docs/car/WCPPHONES-STEPS.md) |
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONESREMOVE.tar` | Undo of the Phones button only (the wireless part stays) |
| `SHA256SUMS` | Checksums of all three |

No remover for the wireless part (WCPREMOVE is gone since W007). **Back to stock: flash your plain VW 5614 update**
(accepted since W007: WCPFULL leaves version 7.4.0.5 on the radio). It also turns the Phones button off; our folders
stay on the radio, unused.

Putting one on a stick:

1. FAT32 stick (Disk Utility → Erase → MS-DOS (FAT)).
2. Copy **exactly one** of the `.tar` files to the top folder of the stick, name unchanged. The radio takes any
   `std_plus_pss-6.5inch*.tar` it finds, so never put two on the same stick.
3. Check the copy: `shasum -a 256 /Volumes/<STICK>/*.tar` must match the line in `SHA256SUMS`.
4. Eject properly. In the car: hold Setup 5–6 s → Software update/versions → Update software.
