# flash/: the files you put on the USB stick

This folder is ignored by git (only this README is tracked). `scripts/build-all.sh` copies the finished
update packages here, with their checksums in `SHA256SUMS`. They are built from your own radio update file,
so **never commit or share them**.

| File | Use |
|---|---|
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar` | The test package (wireless CarPlay test). Steps: `docs/WCPTEST8-STEPS.md` |
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar` | The whole stock 5614 update (bootloader, kernel, VIP, Bluetooth, all folders) **plus** WCPTEST8's wireless files; version mark 5614-WCPF. Wipes paired phones like any stock reinstall; turns WCPPHONES off. Steps and risks: `docs/WCPFULL-STEPS.md` |
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPREMOVE.tar` | Undo: removes everything WCPTEST7/WCPTEST8/WCPFULL's wireless part and WCPPHONES added, version back to 5614 |
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONES.tar` | Add-on: the Phones button on App-Connect. Only after a WCPTEST8 card test went well. Steps: `docs/WCPPHONES-STEPS.md` |
| `std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONESREMOVE.tar` | Undo of the Phones button only (the wireless package stays) |
| `SHA256SUMS` | Checksums of all five |

Putting one on a stick:

1. FAT32 stick (Disk Utility → Erase → MS-DOS (FAT)).
2. Copy **exactly one** of the `.tar` files to the top folder of the stick, name unchanged. The radio takes any
   `std_plus_pss-6.5inch*.tar` it finds, so never put two on the same stick.
3. Check the copy: `shasum -a 256 /Volumes/<STICK>/*.tar` must match the line in `SHA256SUMS`.
4. Eject properly. In the car: hold Setup 5–6 s → Software update/versions → Update software.
