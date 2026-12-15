#!/usr/bin/env python3
"""Finds the Wi-Fi + Bluetooth dongle among the Mac's USB devices for scripts/desk-test.sh, and refuses everything else.

usage: usb.py <WCPFULL .tar> [--fixture <ioreg plist>]

Allowed: only the exact vendor:product pairs our 8821cu driver lists (its "alias=usb:vXXXXpXXXX" lines, read from the
8821cu.ko inside the package, so the list is always the driver that is tested). Wildcard aliases never count (btusb's
"any Realtek with a Bluetooth interface" is not a reason to pass a device). Never allowed, whatever the list says:
1005:b113 (the owner's USB stick, it holds their data). 0bda:1a2b (the same dongle in its driver-CD mode) is refused with
instructions. Every other device of the Mac is listed and left alone.

Output, last line: "PASS <vid:pid>" (exactly one allowed device found, exit 0), "NONE" (exit 2) or "REFUSE <why>" (exit 3).
--fixture reads a saved `ioreg -a -p IOUSB -l -w0` instead of the live one (tests of desk-test.sh --dry-run only)."""
import io, lzma, plistlib, re, subprocess, sys, tarfile

NEVER = {'1005:b113': "the owner's USB stick (holds their data)"}
CDMODE = {'0bda:1a2b'}


def allowed_ids(pkg):
    with tarfile.open(pkg) as t:   # the driver is inside wcp/programs.tar.xz (the archive run.sh unpacks into RAM)
        arch = lzma.decompress(t.extractfile('wcp/programs.tar.xz').read())
    with tarfile.open(fileobj=io.BytesIO(arch)) as t:
        ko = t.extractfile('8821cu.ko').read()
    ids = set()
    for m in re.finditer(rb'alias=usb:v([0-9A-F]{4})p([0-9A-F]{4})d', ko):   # exact pairs only (no "p*")
        ids.add(f'{m.group(1).decode().lower()}:{m.group(2).decode().lower()}')
    return ids - set(NEVER) - CDMODE


def devices(plist):
    out = []

    def walk(n):
        if 'idVendor' in n and 'idProduct' in n:
            out.append({'id': f"{n['idVendor']:04x}:{n['idProduct']:04x}",
                        'name': n.get('USB Product Name') or n.get('kUSBProductString') or '?',
                        'vendor': n.get('USB Vendor Name') or n.get('kUSBVendorString') or '',
                        'loc': n.get('locationID', 0)})
        for c in n.get('IORegistryEntryChildren', []):
            walk(c)
    walk(plistlib.loads(plist))
    return out


def main(a):
    if not a or a[0].startswith('-'):
        sys.exit(__doc__)
    pkg = a[0]
    if a[1:2] == ['--fixture']:
        plist = open(a[2], 'rb').read()
        print(f'(test: USB devices from {a[2]}, not from this Mac)')
    else:
        plist = subprocess.run(['ioreg', '-a', '-p', 'IOUSB', '-l', '-w0'], check=True, capture_output=True).stdout
    ok = allowed_ids(pkg)
    print(f"driver's exact IDs ({len(ok)}): {' '.join(sorted(ok))}")
    found, cd = [], []
    for d in devices(plist):
        i = d['id']
        if i in NEVER:
            print(f'  {i} {d["name"]}: NEVER passed ({NEVER[i]})')
        elif i in CDMODE:
            print(f'  {i} {d["name"]}: the dongle in driver-CD mode')
            cd.append(d)
        elif i in ok:
            print(f'  {i} {d["vendor"]} {d["name"]} at 0x{d["loc"]:08x}: the dongle (on the driver\'s list)')
            found.append(d)
        else:
            print(f'  {i} {d["vendor"]} {d["name"]}: not on the list, left alone')
    if len(found) > 1 or (found and cd):
        print('REFUSE more than one dongle-like device is plugged in; leave only the one to test')
        return 3
    if found:
        print(f'PASS {found[0]["id"]}')
        return 0
    if cd:
        print('REFUSE the dongle is in its driver-CD mode (0bda:1a2b): eject the small "CD" it shows in Finder '
              '(or: diskutil list, then diskutil eject <disk>), wait 5 s, check that it is now 0bda:c8xx, run again')
        return 3
    print('NONE')
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
