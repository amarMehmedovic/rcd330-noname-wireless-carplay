#!/usr/bin/env python3
"""EMULATOR ONLY. Builds the starting state for the next update test from the console log of the last
one (reboot-stub.sh output): the changed small files it printed as base64 (exact bytes, CR/LF kept),
plus /opt/wcp/* and /opt/wcpui/* taken from the package that was installed (WCPFULL: from its wcp/ folder). Every file is checked against the md5 the
guest printed for it after the install ("TEST-CHG +" lines); it refuses to write the state otherwise.

usage: docker logs rcd330-flash 2>&1 | make_state.py <installed package .tar> <out state.tar> [<state before.tar>]
With <state before> (the state that flash started from) the result is that state plus the changes: files the
guest removed are left out (they are files a package added; stock files cannot be removed by an overlay).
A whole update (WCPFULL or the stock file) also changes files of its own over 64 KiB (they are taken from the package
when their md5 matches) and removes stock files (/pss1/stdplus.ini, /pss2/app_data/*): those are listed in
test/gone.list, which emu.sh removes again at the start of the next boot (gonefix).
"""
import base64, gzip, hashlib, io, re, sys, tarfile
pkg, out = sys.argv[1], sys.argv[2]
base = sys.argv[3] if len(sys.argv) > 3 else None
log = sys.stdin.read().replace('\r', '')
after = dict((p, h) for h, p in re.findall(r'^TEST-CHG \+ ([0-9a-f]{32}) (\S+)$', log, re.M))
gone = [p for h, p in re.findall(r'^TEST-CHG - ([0-9a-f]{32}) (\S+)$', log, re.M) if p not in after]
m = re.search(r'^TEST-B64-BEGIN.*?\n(.*?)^TEST-B64-END$', log, re.M | re.S)
assert (after or gone) and m, 'no report in the log'
files = {}
blk = m.group(1).split('\n')
# older reports printed the file list one name per line after TEST-B64-BEGIN; a name such as
# opt/wcp/plugin/wcpbind looks like base64, so start at the first full (76-character) base64 line
first = next((i for i, l in enumerate(blk) if len(l) == 76 and re.fullmatch(r'[A-Za-z0-9+/=]+', l)), len(blk))
b64 = ''.join(l for l in blk[first:] if re.fullmatch(r'[A-Za-z0-9+/=]+', l))
if b64:
    with tarfile.open(fileobj=io.BytesIO(gzip.decompress(base64.b64decode(b64)))) as t:
        for i in t.getmembers():
            if i.isfile():
                files[i.name.lstrip('./')] = (t.extractfile(i).read(), i.mode)
with tarfile.open(pkg) as t:
    for i in t.getmembers():
        if i.isfile() and i.name.startswith('wcp/') and 'opt/' + i.name in after and 'opt/' + i.name not in files:
            files['opt/' + i.name] = (t.extractfile(i).read(), 0o755)   # WCPFULL: its after-script unpacks wcp/ into /opt
        elif i.isfile() and i.name.startswith(('opt/wcp/', 'opt/wcpui/')) and i.name in after and i.name not in files:
            files[i.name] = (t.extractfile(i).read(), 0o755)
        elif i.isfile() and i.name in after and i.name not in files:   # a whole update's own big files
            d = t.extractfile(i).read()
            if hashlib.md5(d).hexdigest() == after[i.name]:
                files[i.name] = (d, i.mode & 0o7777)
bad = [p for p, h in after.items() if p not in files or hashlib.md5(files[p][0]).hexdigest() != h]
assert not bad, 'missing or different from the guest: %s' % bad
kept = 0
gone_before = []
if base:
    with tarfile.open(base) as t:
        for i in t.getmembers():
            if i.name == 'test/gone.list':
                gone_before = t.extractfile(i).read().decode().split()
            elif i.isfile() and i.name not in files and i.name not in gone:
                files[i.name] = (t.extractfile(i).read(), i.mode); kept += 1
    gone = [p for p in gone if not p.startswith(('opt/wcp/', 'opt/wcpui/', 'pss2/wcp/', 'pss2/wcpui/'))]
if gone:
    print('note: removed in the guest, cannot be removed by an overlay: %s (listed in test/gone.list)' % gone)
gone_list = sorted(set(gone_before + gone) - set(files))
if gone_list:
    files['test/gone.list'] = (''.join(p + '\n' for p in gone_list).encode(), 0o644)
with tarfile.open(out, 'w') as t:
    dirs = sorted({'/'.join(p.split('/')[:k]) for p in files for k in range(1, p.count('/') + 1)})
    for d in dirs:
        i = tarfile.TarInfo(d); i.type = tarfile.DIRTYPE; i.mode = 0o755; t.addfile(i)
    for p in sorted(files):
        data, mode = files[p]
        i = tarfile.TarInfo(p); i.size = len(data); i.mode = mode; t.addfile(i, io.BytesIO(data))
print('state: %d files (%d kept from the state before), the changed ones all md5 equal to the guest: %s' % (len(files), kept, ' '.join(sorted(after))))
