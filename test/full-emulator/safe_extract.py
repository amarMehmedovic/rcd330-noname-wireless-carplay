#!/usr/bin/env python3
"""Unpack a tar into DEST so that nothing can point outside DEST.
Absolute symlink targets are rewritten relative to DEST (as the radio would see them);
links that would still leave DEST are skipped. Device nodes are skipped.
usage: safe_extract.py <archive.tar | -> <dest> [member prefix ...]"""
import os, sys, tarfile, shutil
src, dest = sys.argv[1], os.path.realpath(sys.argv[2])
want = sys.argv[3:]
t = tarfile.open(fileobj=sys.stdin.buffer, mode='r|*') if src == '-' else tarfile.open(src)
def inside(p):
    p = os.path.normpath(p)
    return p == dest or p.startswith(dest + os.sep)
skipped = 0
for m in t:
    name = m.name.lstrip('./').lstrip('/') if m.name not in ('.', './') else ''
    if want and not any(name == w or name.startswith(w.rstrip('/') + '/') for w in want):
        continue
    path = os.path.normpath(os.path.join(dest, name))
    if not inside(path):
        skipped += 1; continue
    parent = os.path.dirname(path)
    if not inside(os.path.realpath(parent)):
        skipped += 1; continue
    os.makedirs(parent, exist_ok=True)
    if m.isdir():
        if os.path.islink(path): os.unlink(path)
        os.makedirs(path, exist_ok=True)
        try: os.chmod(path, m.mode | 0o700)
        except OSError: pass
        continue
    if os.path.lexists(path) and not os.path.isdir(path) or os.path.islink(path):
        os.unlink(path)
    elif os.path.isdir(path):
        shutil.rmtree(path)
    if m.issym():
        tgt = m.linkname
        absolute = os.path.join(dest, tgt.lstrip('/')) if tgt.startswith('/') else os.path.join(parent, tgt)
        if not inside(absolute):
            skipped += 1; continue
        os.symlink(os.path.relpath(absolute, parent), path)
    elif m.islnk():
        tgt = os.path.normpath(os.path.join(dest, m.linkname.lstrip('./').lstrip('/')))
        if not inside(tgt) or not os.path.exists(tgt):
            skipped += 1; continue
        shutil.copy2(tgt, path)
    elif m.isfile():
        with t.extractfile(m) as f, open(path, 'wb') as o:
            shutil.copyfileobj(f, o)
        os.chmod(path, m.mode & 0o7777)
    else:
        skipped += 1
if skipped:
    print(f'safe_extract: skipped {skipped} entries', file=sys.stderr)
