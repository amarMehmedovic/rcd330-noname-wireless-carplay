# CRC tools

Rough research scripts, kept as used.

- `rec.py`: run in a folder holding `vmlinux.bin` (the radio's decompressed kernel, loaded at 0x80008000).
  Writes `radio.symvers` with every exported symbol and its CRC. Check it against the radio's own `.ko`
  files with `mods.py radio.symvers <unpacked update>` (0 mismatches expected).
- `imports.py`: run from the kernel tree with the built modules; lists the symbols they import into `../need.txt`.
- `crc.py`: run from the kernel tree; computes those symbols' CRCs from source with genksyms and compares
  them with `../radio.symvers`.
