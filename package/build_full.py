#!/usr/bin/env python3
"""Builds WCPFULL, the only install package: the radio's whole 5614 update (your own update file, every flag and
folder as it is) plus the wireless files and launch.sh lines, with the version mark 5614-W<build number> (from
package/WCPFULL_BUILD, raised only by scripts/build/bump-build.sh). See
docs/car/WCPFULL-STEPS.md. WCPTEST8 is only the build intermediate its opt/wcp and install steps are taken from.

Input check first: the update file must be a whole 5614 6.5" VW PQ ROW update (config.txt, opt/stdplus.ini,
opt/feature_config.ini, the updater's own file pattern); anything else is refused. Its sha256 is printed, with a loud
warning if it is not one of the files this was tested with (KNOWN below).

usage: build_full.py <your radio's 5614 update .tar> <WCPTEST8 .tar> [output folder]
       build_full.py --compare <your radio's 5614 update .tar> <WCPFULL .tar>

Nothing of the radio's is kept here: everything is read from your update file at build time. The package is your
update file, member for member, header and data blocks copied byte for byte, with only these differences:
- opt/stdplus.ini: AP_VER 7.4.0.3 -> 7.4.0.4 (same length, so its header stays the same). The updater's menu refuses a
  package whose AP_VER equals the radio's; after_app_update.sh sets 7.4.0.5 on the radio (since W007), so both the
  plain VW 5614 update (7.4.0.3, the way back to stock) and WCPFULL itself (7.4.0.4) are accepted afterwards.
- script/after_app_update.sh: package/full_after.sh with WCPTEST8's install steps (header: the stock one, new size).
- script/after_app_update.stock.sh (new, right after it): the update file's after_app_update.sh, byte for byte
  (header: the stock one, new name).
- wcp/... (new, after the last stock member): WCPTEST8's opt/wcp files, byte for byte, under the top folder wcp/,
  which no step of the updater unpacks (its [file] items opt etc usr mirrorlink lib/firmware, and the files it takes
  into /sysupdate/system: opt/stdplus.ini, config.txt, script/, vipImage.bin, bt_ac_firm, kernelImage, u-boot.bin,
  compatlist.ini). The after-script unpacks them from the USB stick into /opt/wcp itself, after the radio's own
  files are in place and only if the root file system has room for them (package/full_after.sh). The package has
  no opt/wcp member: the updater's own "opt" step writes nothing of ours.
config.txt (all five flags 1; [file] opt, etc, usr, mirrorlink, lib/firmware) and script/before_app_update.sh are
the update file's. --compare prints the member-by-member comparison.
"""
import hashlib, io, os, re, sys, tarfile

BLK = 512


def members(path):
    """The tar's members as raw bytes: [(name, header blocks (with any GNU long-name blocks), data blocks)], and the
    bytes after the last member (end-of-archive blocks)."""
    raw = open(path, 'rb').read()
    out, off, pend = [], 0, b''
    while True:
        h = raw[off:off + BLK]
        if len(h) < BLK or h == b'\0' * BLK:
            return out, raw[off:], raw
        size = int(h[124:136].rstrip(b'\0 ') or b'0', 8)
        n = (size + BLK - 1) // BLK * BLK
        typ = h[156:157]
        if typ in (b'L', b'K'):                      # GNU long name/link: belongs to the next header
            pend += raw[off:off + BLK + n]
            off += BLK + n
            continue
        name = h[:100].split(b'\0')[0]
        if h[257:262] == b'ustar' and h[345:500].strip(b'\0') and h[263:265] == b'00':
            name = h[345:500].split(b'\0')[0] + b'/' + name
        if pend:
            name = pend[BLK:].split(b'\0')[0]
        out.append((name.decode(), pend + h, raw[off + BLK:off + BLK + n]))
        pend = b''
        off += BLK + n


def checksum(h):
    h = bytearray(h)
    h[148:156] = b' ' * 8
    s = sum(h)
    h[148:156] = b'%06o\0 ' % s
    return bytes(h)


def with_size(h, size):          # the same header, another size
    h = bytearray(h)
    h[124:136] = b'%011o\0' % size
    return checksum(h)


def with_name(h, name):          # the same header, another name (fits in the 100-byte field)
    h = bytearray(h)
    assert len(name) < 100 and not h[345:500].strip(b'\0')
    h[0:100] = name.encode().ljust(100, b'\0')
    return checksum(h)


def pad(data):
    return data + b'\0' * (-len(data) % BLK)


def compare(stock, full):
    s, s_end, _ = members(stock)
    f, f_end, _ = members(full)
    sd = {n: (h, d) for n, h, d in s}
    same = changed = 0
    lines = []
    order_ok = [n for n, _, _ in f if n in sd] == [n for n, _, _ in s]
    for n, h, d in f:
        if n not in sd:
            size = int(h[-BLK:][124:136].rstrip(b'\0 ') or b'0', 8)
            lines.append('added    %-50s %8d bytes  sha256 %s' % (n, size, hashlib.sha256(d[:size]).hexdigest()[:16]))
            continue
        sh, sdat = sd[n]
        if sh == h and sdat == d:
            same += 1
            continue
        changed += 1
        what = []
        if sh != h:
            diff = [i for i in range(len(h)) if i >= len(sh) or h[i] != sh[i]]
            fields = sorted({('name' if i < 100 else 'mode' if i < 108 else 'uid' if i < 116 else 'gid' if i < 124 else
                              'size' if i < 136 else 'mtime' if i < 148 else 'checksum' if i < 156 else 'other') for i in diff})
            what.append('header fields ' + ','.join(fields))
        if sdat != d:
            what.append('data %s -> %s' % (hashlib.sha256(sdat).hexdigest()[:16], hashlib.sha256(d).hexdigest()[:16]))
        lines.append('changed  %-50s %s' % (n, '; '.join(what)))
    missing = [n for n in sd if n not in {m for m, _, _ in f}]
    print('stock: %d members, full: %d members' % (len(s), len(f)))
    print('identical (header and data bytes): %d' % same)
    print('stock members in the same order: %s; stock members missing: %d %s' % ('yes' if order_ok else 'NO', len(missing), missing))
    print('end-of-archive bytes identical: %s (%d bytes)' % ('yes' if s_end == f_end else 'NO', len(f_end)))
    for l in lines:
        print(l)
    return order_ok and not missing and s_end == f_end


if sys.argv[1:2] == ['--compare']:
    sys.exit(0 if compare(sys.argv[2], sys.argv[3]) else 1)

fw, p8 = sys.argv[1], sys.argv[2]
out = sys.argv[3] if len(sys.argv) > 3 else '.'
here = os.path.dirname(os.path.abspath(__file__))
NAME = 'std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPFULL.tar'

stock, end, _ = members(fw)
names = [n for n, _, _ in stock]
get = {n: (h, d) for n, h, d in stock}
assert len(names) == len(set(names)), 'duplicate member names'


def data(n):
    h, d = get[n]
    return d[:int(h[-BLK:][124:136].rstrip(b'\0 ') or b'0', 8)]


# The input check: the update file must be the whole 5614 6.5" VW PQ ROW update this package is meant for. Our parts
# (plug-in, message bus, Phones button positions) were worked out on that software only, and the package is only
# meant for radios already on it (docs/car/WCPFULL-STEPS.md). Anything else is refused before anything is written.
def refuse(why):
    sys.exit('build_full.py: REFUSED: %s\n  %s is not the 5614 6.5" VW PQ ROW update this package is built from. '
             'Nothing was written.' % (why, fw))


def ini_value(text, key):     # "KEY = value" lines (any spaces around "="), CRLF or LF; all values found
    return [v.strip() for v in re.findall(rb'(?m)^' + re.escape(key) + rb'[ \t]*=[ \t]*([^\r\n]*?)[ \t]*\r?$', text)]


for n in ('config.txt', 'u-boot.bin', 'kernelImage', 'vipImage.bin', 'script/before_app_update.sh',
          'script/after_app_update.sh', 'opt/launch.sh', 'opt/stdplus.ini', 'opt/feature_config.ini', 'opt/sysupdate'):
    if n not in get:
        refuse('it has no %s' % n)
cfg = data('config.txt')
for flag in (b'kernel_update:1', b'bootloader_update:1', b'vip_update:1', b'bt_update:1', b'middleware_update:1'):
    if flag not in cfg:
        refuse('config.txt has no %s (not a whole update)' % flag.decode())
items = re.findall(rb'^\[file\]:\[([^\]]*)\]', cfg, re.M)
if items != [b'opt', b'etc', b'usr', b'mirrorlink', b'lib/firmware']:
    refuse('config.txt lists other folders: %s' % b' '.join(items).decode(errors='replace'))
std = data('opt/stdplus.ini')
for key, want in ((b'AP_VER', b'7.4.0.3'), (b'CUSTM_PQ', b'5614'), (b'CUSTM_MQB', b'5614'), (b'PACK_TYPE', b'VW_PQ_PSS')):
    if ini_value(std, key) != [want]:
        refuse('opt/stdplus.ini: %s is %s, expected %s' % (key.decode(), b','.join(ini_value(std, key)).decode(errors='replace')
                                                           or 'missing', want.decode()))
feat = data('opt/feature_config.ini')
for key, want in ((b'PROJECT', b'ROW'), (b'PLATFORM', b'PQ'), (b'BRAND', b'VW')):
    if ini_value(feat, key) != [want]:
        refuse('opt/feature_config.ini: %s is %s, expected %s' % (key.decode(), b','.join(ini_value(feat, key)).decode(errors='replace')
                                                                  or 'missing', want.decode()))
if b'std_plus_pss-6.5inch*.tar' not in data('opt/sysupdate'):
    refuse('its updater does not look for std_plus_pss-6.5inch*.tar (not the 6.5" radio)')
if any(n.rstrip('/') in ('opt/wcp', 'wcp') or n.startswith(('opt/wcp/', 'wcp/')) for n in names):
    refuse('it already has opt/wcp or wcp/ (a package of ours, not the stock update)')
if 'script/after_app_update.stock.sh' in get:
    refuse('it already has script/after_app_update.stock.sh (a WCPFULL, not the stock update)')
# The update files this was tested with (in the emulator only; no file has been flashed on a car yet).
KNOWN = {'f4e029d18bcd63211ccd0ee2c507e50cfecbb3b63622abe32057f59c1ac074a7':
         'std_plus_pss-6_5inch_5614_VW_PQ_ROW_CarPlayCallSoundFixed.tar (the owner\'s file)'}
fw_sha = hashlib.sha256(open(fw, 'rb').read()).hexdigest()
print('input: %s\n  sha256 %s' % (fw, fw_sha))
if fw_sha in KNOWN:
    print('  known file: %s' % KNOWN[fw_sha])
else:
    bar = '!' * 78
    sys.stderr.write('%s\nWARNING: this 5614 update file is NOT the one this project was tested with.\n'
                     'It passed the checks above (5614, 6.5", VW PQ ROW, whole update), but only these were tested:\n%s'
                     'Building anyway. Compare its contents before you flash anything built from it.\n%s\n'
                     % (bar, ''.join('  %s  %s\n' % kv for kv in KNOWN.items()), bar))

# opt/stdplus.ini: AP_VER 7.4.0.3 -> 7.4.0.4 (one character; the line VIPAP_VER=7.4.0.3 stays)
ini = data('opt/stdplus.ini')
assert len(re.findall(rb'(?m)^AP_VER=7\.4\.0\.3\r?$', ini)) == 1, 'expected a 5614 update file (AP_VER 7.4.0.3)'
ini2 = re.sub(rb'(?m)^AP_VER=7\.4\.0\.3(\r?)$', rb'AP_VER=7.4.0.4\1', ini)
assert len(ini2) == len(ini) and sum(a != b for a, b in zip(ini, ini2)) == 1

# WCPTEST8: its opt/wcp members and its own (manifest-checked) install script
with tarfile.open(p8) as t:
    wcp = [m for m in t.getmembers() if m.name.rstrip('/') == 'opt/wcp' or m.name.startswith('opt/wcp/')]
    blobs = {m.name: t.extractfile(m).read() for m in wcp if m.isfile()}
    inst = t.extractfile('script/after_app_update.sh').read().decode()
    man = blobs['opt/wcp/MANIFEST.sha256']
for line in man.decode().splitlines():   # the manifest matches the files it lists
    h, f = line.split('  ', 1)
    assert hashlib.sha256(blobs['opt/wcp/' + f]).hexdigest() == h, f
assert set(blobs) == {'opt/wcp/' + l.split('  ', 1)[1] for l in man.decode().splitlines()} | {'opt/wcp/MANIFEST.sha256'}
assert '@MANIFEST' not in inst and 'MAN_SHA=%s\n' % hashlib.sha256(man).hexdigest() in inst
a = inst.index('F=${R}/opt/launch.sh\n')
b = inst.index("# Marks the radio's software version")
steps = inst[a:b].rstrip('\n')
assert 'VERIFIED=1' in steps and 'stdplus' not in steps and inst[b:].count('\n') < 30
tmpl = open(os.path.join(here, 'full_after.sh')).read()
assert tmpl.count('@WCPTEST8_INSTALL_STEPS@') == 1 and tmpl.count('\n@WCPTEST8_INSTALL_STEPS@\n') == 1


def entry_kb(m):     # what one entry may take on the radio: data rounded up to 4 KiB, plus 4 KiB (UBIFS compresses)
    return (0 if m.isdir() else (m.size + 4095) // 4096 * 4) + 4


fill = {'@WCPTEST8_INSTALL_STEPS@': '# --- WCPTEST8 install steps (from its after_app_update.sh) ---\n' + steps +
                                    '\n# --- end of the WCPTEST8 steps ---',
        '@PAYLOAD_KB@': str(sum(entry_kb(m) for m in wcp)),
        '@BUSYBOX_SHA256@': hashlib.sha256(blobs['opt/wcp/busybox']).hexdigest(),
        '@MANIFEST_SHA256@': hashlib.sha256(man).hexdigest(),
        '@MANIFEST_LINES@': str(len(man.decode().splitlines()))}
# The flash budget (docs/dev/DEVELOPING.md): the owner's radio had 31452 KiB free on its root file system after a whole
# 5614 update; our files plus the 24 MiB kept free for the updater must fit, with room to spare.
assert int(fill['@PAYLOAD_KB@']) <= 6144, 'our files take %s KiB on flash: more than the 6 MiB budget' % fill['@PAYLOAD_KB@']
print('flash footprint: %s KiB; needed with the margin: %d KiB (measured free on a real radio: 31452 KiB)'
      % (fill['@PAYLOAD_KB@'], int(fill['@PAYLOAD_KB@']) + 24576))
# The build number (package/WCPFULL_BUILD, first line, 3 digits): the version mark 5614-W<nnn> in System information.
# Never raised here; the file's second line records the payload first built under that number, and a different
# payload gets a loud warning (raise the number with scripts/build/bump-build.sh before such a build goes to the owner).
BF = os.path.join(here, 'WCPFULL_BUILD')
bl = open(BF).read().split('\n')
BUILD = bl[0].strip()
assert re.fullmatch(r'[0-9]{3}', BUILD), 'package/WCPFULL_BUILD: first line must be 3 digits'
fill['@BUILD@'] = BUILD
_ph = hashlib.sha256()
for _k in sorted(fill):
    if _k != '@BUILD@':
        _ph.update(_k.encode() + fill[_k].encode())
_ph.update(tmpl.encode())
for _n in sorted(blobs):
    _ph.update(_n.encode() + blobs[_n])
PAYLOAD = _ph.hexdigest()
rec = [l.split()[1] for l in bl[1:] if l.startswith('payload ')]
if not rec:
    open(BF, 'w').write('%s\npayload %s\n' % (BUILD, PAYLOAD))
    print('build number W%s: payload %s recorded' % (BUILD, PAYLOAD[:16]))
elif rec[0] != PAYLOAD:
    print('!' * 100 + '\nWARNING: the payload differs from the one first built as W%s (%s..., now %s...). If this build goes '
          'to the owner, run scripts/build/bump-build.sh first.\n' % (BUILD, rec[0][:16], PAYLOAD[:16]) + '!' * 100)
else:
    print('build number W%s (same payload as first built)' % BUILD)
print('version mark: 5614-W%s' % BUILD)
after = tmpl
for k, v in fill.items():
    assert after.count(k) == 1, k
    after = after.replace(k, v)
assert not re.search(r'@[A-Z0-9_]+@', after), 'placeholder left in full_after.sh'
after = after.encode()
assert after.startswith(b'#!/bin/sh\n') and b'\r' not in after

# new headers: ustar, like the update file's own members; metadata of the WCPTEST8 members (root, 0755)
def our_header(m):
    i = tarfile.TarInfo(m.name.rstrip('/') + ('/' if m.isdir() else ''))
    i.type, i.mode, i.mtime, i.uid, i.gid = m.type, m.mode, m.mtime, m.uid, m.gid
    i.size = 0 if m.isdir() else m.size
    return i.tobuf(format=tarfile.USTAR_FORMAT)

res = []
for n, h, d in stock:
    if n == 'opt/stdplus.ini':
        res.append(h + pad(ini2))
    elif n == 'script/after_app_update.sh':
        res.append(h[:-BLK] + with_size(h[-BLK:], len(after)) + pad(after))
        res.append(h[:-BLK] + with_name(h[-BLK:], 'script/after_app_update.stock.sh') + d)
    else:
        res.append(h + d)
PAY = {}                         # our files: opt/wcp/<f> -> wcp/<f>, after the last stock member
for m in wcp:
    m2 = tarfile.TarInfo(m.name[len('opt/'):])
    m2.type, m2.mode, m2.mtime, m2.uid, m2.gid, m2.size = m.type, m.mode, m.mtime, m.uid, m.gid, m.size
    if m.isfile():
        PAY[m2.name] = blobs[m.name]
    res.append(our_header(m2) + (b'' if m.isdir() else pad(blobs[m.name])))
pkg = b''.join(res) + end
dst = os.path.join(out, NAME)
open(dst + '.tmp', 'wb').write(pkg)
os.replace(dst + '.tmp', dst)
with tarfile.open(dst) as t:   # reads back as a tar, with the intended contents
    assert t.extractfile('script/after_app_update.stock.sh').read() == data('script/after_app_update.sh')
    assert t.extractfile('script/after_app_update.sh').read() == after
    assert t.extractfile('opt/stdplus.ini').read() == ini2
    assert all(t.extractfile(n).read() == v for n, v in PAY.items())
    assert not [n for n in t.getnames() if n.rstrip('/') == 'opt/wcp' or n.startswith('opt/wcp/')], 'opt/wcp in WCPFULL'
    assert sorted(n.rstrip('/') for n in t.getnames() if n.rstrip('/') == 'wcp' or n.startswith('wcp/')) == \
        sorted(m.name.rstrip('/')[len('opt/'):] for m in wcp)
print('%s  %s' % (hashlib.sha256(pkg).hexdigest(), dst))
