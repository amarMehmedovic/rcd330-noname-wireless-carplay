# Findings (software 5614)

## Radio

- NXP i.MX6 Solo, Linux `3.0.35-5.1.10-g3847f9f`, glibc userland, NAND root file system.
- Kernel: `CONFIG_MODULES=y`, `MODVERSIONS=y`; **no** `CONFIG_WIRELESS`, `CONFIG_BT`, `CONFIG_IP_MULTICAST`.
  `CONFIG_IPV6=y` and `CONFIG_PACKET=y`. Its config is in `kernel/config-radio-5614` (from IKCONFIG).
- Built-in Bluetooth is an ALPS C210 on a UART with its own closed stack, so the dongle's Bluetooth is used.
- Apple authentication chip on `/dev/i2c-2`, address 0x10 (used by `opt/mfid` / `libmfi.so`).
- CarPlay: `opt/carplayd`, `carplay_App`, `iap2d`, `lib/libAirPlay.so` etc., reported as **210.81**.
  `pwr_agent` starts `start_carplay.sh` at boot, which changes to `/carplay/bin` (not in the update).
  The test package logs whether that folder exists and which files the running programs map.

## Kernel modules

The radio's symbol CRCs were recovered from its kernel image (`kernel/tools/rec.py`), and the modules are
built from boundarydevices' `imx_3.0.35_4.1.0` tree with the radio's config plus wireless/Bluetooth as
modules. `module_layout` and every imported symbol CRC match the radio's kernel. Changes:

- `btusb`: also match Realtek combo dongles by interface class (RTL8821CU reports its class on the interface).
- `bluetooth`: management interface on by default (`enable_mgmt = 1`); `wcpd` needs it.
- RTL8821CU driver: two small fixes to build on 3.0.

In the emulator IPv6 never registers (`AF_INET6` → `EAFNOSUPPORT`), although the kernel has it built in and
wired CarPlay uses IPv6 on `usb0`. The listen test therefore also answers mDNS over IPv4: it spots queries
with a packet socket (there is no IPv4 multicast receive) and replies unicast, plus multicast via a
`224.0.0.0/4` route on `wlan0`.

## The updater (`opt/sysupdate`)

Read from the binary; not run on hardware.

- Looks for `std_plus_pss-6.5inch*.tar` (max depth 2) on USB; takes `opt/stdplus.ini`, `config.txt` and
  `script/` out of it.
- Accepts the package if `PACK_TYPE` matches the radio and `AP_VER` differs from the installed one.
- With `kernel_update`, `bootloader_update`, `vip_update` and `bt_update` all 0, none of those parts is touched.
- Runs `script/before_app_update.sh`, backs up `/opt`, then for every `[file]:[x]` line runs
  `tar -xvf <package> x -C /`, then `script/after_app_update.sh`, then `chmod +x /opt/*`.
  On failure it restores the backup.
- If an item is exactly `opt`, it also deletes `/pss1/stdplus.ini` (the coding copy). Listing only
  `opt/wcp` avoids that, so the radio's own version file and coding are left alone.
- The stock 5614 scripts delete `/opt/gresfiles`, write the logo partition and wipe `/pss2/app_data`;
  these packages ship their own scripts instead.

## The updater, run in the emulator

The radio's own `sysupdate` was run on WCPTEST5 in the whole-radio emulator (setup in
`test/full-emulator/update-test/`). It mounted the virtual stick, extracted `opt/stdplus.ini`, `config.txt`
and `script/` to `/sysupdate/system/`, matched `PACK_TYPE` VW_PQ_PSS, parsed `config.txt` as intended (all
four flash flags 0, `middleware_update:1`, item `opt/wcp`), decided `m_vipNeedUpdate = 0`, and after the
VIP handshake (bypassed in the emulator only) ran our `before_app_update.sh` and started `HostAppUpdate`.
Its backup step never finished in the emulator, so the copy of `opt/wcp` and `after_app_update.sh` were not
observed there. After an update the updater also writes the saved coding back into `/opt/stdplus.ini`
(same values) and sets `STARTUP_AFTER_UPGRADE_FLAG`.

## Wireless CarPlay

- Desay's CarPlay software (280.33) contains HomeKit pairing and Wi-Fi start hooks; mofman's add-on calls
  `AirPlayCopyHomeKitPairingIdentity` and `carplayserver_register_StartWifiCarplayIap`, which already exist there.
- Noname's 210.81 contains none of: `/pair-setup`, `/pair-verify`, `HomeKit`, Ed25519, ChaCha20.
  It has MFi-SAP (`/auth-setup`) and AES only. (An earlier version of this note also listed Curve25519; it does
  exist, unnamed, but only inside MFi-SAP, see [phase3-airplay-server.md](../design/phase3-airplay-server.md) §1.)
- Structure: `carplay_App` (UI side, watches USB, links `libiap2`, `libCarPlayClient`) talks over TCP
  port 3722 to `carplayd` (`CPIPCServer`), which runs the device state machine (`libCarPlayDevice`:
  connection → role switch → iAP2 auth → network activate) and creates the AirPlay server (`libAirPlay`) on
  `CarPlayStart`. `libCarPlayPlatform.so` loads the platform plug-ins with `dlopen`:
  `libCarPlayPlatformDevice/Screen/Audio/MFI/System.so`. Video decoding (VPU) is in the Screen plug-in, so
  it runs inside `carplayd`.
- `libCarPlayPlatformDevice.so` sets up the USB network: it takes an interface name and falls back to `usb0`.
  This is the likely place to point the radio's CarPlay at another interface later.

## Listen test profile (WCPTEST7)

The listen test answers `GET /info` (binary plist) and advertises a profile chosen by `wcp-airplay.txt` on
the SD card (`wcpd/src/airplay.rs`). Default `carplay`: features `0x44440B80,0x61`, flags 0x4, protovers
1.0, `pi`, `pk`, srcvers 280.33.11. That is the Carlinkit CCPA's live value used by lvalen91/carplayd's
working receiver (`rx_connect.rs`, `info.rs`: Car 32, CarPlayControl 37, HKPairingAndEncrypt 38) and equals
the radio's own 210.81 value (`0x1_44440B80`) plus bits 37 and 38. No source shows a car setting the AirPlay 2
bits 46/47/48 (HomeKit access control, transient pairing); they are in the `carplay-hk` preset. `appletv` is
the profile a real iPhone paired with on 13 Dec 2026 (`docs/car/airplay-pair-test.md`). The Desay radio's own TXT
record is not known. The srcvers of the profile is also what the iPhone receives in the Bluetooth start
message (0x4301) and the `Server:` header.

## Plan

0. Dongle, Wi-Fi, Bluetooth, Apple chip on real hardware (test package).
1. Listen test: record what the iPhone requests over Wi-Fi, with and without the car key (`wcp-nokey`).
2. Pairing handshake (pair-setup / pair-verify) in a translator.
3. Run the radio's CarPlay without a cable, fed by the translator.
4. Keys for video/audio between the two security styles.
5. Video and touch. 6. Audio, Siri, calls. 7. iAP2 control messages over Wi-Fi.
8. Reconnect, hot-plug, standby, off switch, fallback to wired, final package.
