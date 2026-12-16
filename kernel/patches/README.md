# Kernel patches

Patches and one header for the radio's Linux 3.0.35 tree and the RTL8821CU driver. How they are applied:
[docs/dev/BUILDING.md](../../docs/dev/BUILDING.md) ("Kernel modules").

| File | Applies to | What it does |
|---|---|---|
| `01-kconfig-stubs-for-radio-config.patch` | Linux 3.0.35 (boundarydevices/linux-imx6, `imx_3.0.35_4.1.0`, commit in `../linux-commit.txt`) | Kconfig stand-ins so the radio's own kernel configuration is accepted |
| `02-btusb-match-realtek-combo.patch` | same | `btusb` also binds to Realtek combo dongles whose Bluetooth class is set on the interface |
| `03-bluetooth-enable-mgmt.patch` | same | Turns on the Bluetooth management interface by default |
| `10-rtl8821cu-for-linux-3.0.patch` | RTL8821CU driver ([axiomware/RTL8821CU_driver_v5.8.1](https://github.com/axiomware/RTL8821CU_driver_v5.8.1), commit in `../rtl8821cu-commit.txt`) | Back-port of the driver to Linux 3.0 |
| `compiler-gcc9.h` | Linux 3.0.35 (`include/linux/`) | Lets the old kernel build with GCC 9 |

## Licence

These patches modify the Linux kernel and the RTL8821CU driver, so they are licensed under the **GNU General Public
License, version 2** (GPL-2.0), the licence of the code they change.

`compiler-gcc9.h` is an adapted copy of the Linux kernel's own `include/linux/compiler-gcc4.h` (Linux kernel
authors, GPL-2.0).
