#!/usr/bin/env python3
"""Writes the header with everything libwcpui needs to know about ONE exact hmi file (the owner's 5614).

usage: derive.py <hmi from the owner's update> <hand file> <out header>

The public repository holds no positions, code or code shapes of the radio's program. They are in the hand file
(gitignored, build/re/phones/wcpui-hmi-5614.txt): the file's SHA-256, the positions that analysis by hand found,
and a recipe of small steps that follows the code from those positions to the values the add-on uses, checking
at each step that the code is as expected. This script is only the generic part: it reads the ELF file, offers
the recipe a few helpers (read a word, decode a call, a literal load, an immediate...), runs it, and writes the
header: file size and SHA-256, the segment limits, every guard word, and the recipe's UPPER-CASE values.
Optional: ICON_PATH / ICON_W / ICON_H / ICON_SIZE (a picture of the radio to read at run time).
Any failed check, or a missing value the add-on needs, stops the build."""
import hashlib, re, struct, sys

def die(m): sys.exit(f"derive.py: {m}")
if len(sys.argv) != 4: die(__doc__)
data = open(sys.argv[1], 'rb').read()
sha = hashlib.sha256(data).hexdigest()

# ---- ELF32 little-endian ARM executable
if data[:6] != b'\x7fELF\x01\x01' or struct.unpack_from('<HH', data, 16) != (2, 40): die("not an ARM executable")
phoff, = struct.unpack_from('<I', data, 28); phentsize, phnum = struct.unpack_from('<HH', data, 42)
segs = []; dyn = None
for i in range(phnum):
    t, off, va, _, fsz, msz, fl, _ = struct.unpack_from('<8I', data, phoff + i * phentsize)
    if t == 1: segs.append((va, off, fsz, msz, fl))
    if t == 2: dyn = (va, fsz)
text = [s for s in segs if s[4] & 1]; rw = [s for s in segs if s[4] & 2]
if len(text) != 1 or len(rw) != 1 or not dyn: die("unexpected segments")
def off(a):
    for va, o, fsz, _, _ in segs:
        if va <= a < va + fsz: return o + a - va
    die(f"address {a:#x} is not in the file")
def word(a): return struct.unpack_from('<I', data, off(a))[0]
def byte(a): return data[off(a)]
def in_rw(a): return rw[0][0] <= a < rw[0][0] + rw[0][3]

d = {}
for i in range(0, dyn[1], 8):
    tag, val = struct.unpack_from('<II', data, off(dyn[0]) + i)
    if tag == 0: break
    d[tag] = val
jmprel, pltrelsz, symtab, strtab = d[23], d[2], d[6], d[5]
def symname(i):
    n, = struct.unpack_from('<I', data, off(symtab) + 16 * i)
    o = off(strtab) + n
    return data[o:data.index(b'\0', o)].decode()
slots = {}; plts = {}
for i in range(0, pltrelsz, 8):
    r_off, r_info = struct.unpack_from('<II', data, off(jmprel) + i)
    if r_info & 0xff == 22:                       # R_ARM_JUMP_SLOT
        slots[symname(r_info >> 8)] = r_off
        plts[symname(r_info >> 8)] = struct.unpack_from('<I', data, off(symtab) + 16 * (r_info >> 8) + 4)[0]
def slot(n):
    if n not in slots or not in_rw(slots[n]): die(f"no link-table slot for {n}")
    return slots[n]
def plt(n):
    if n not in plts: die(f"hmi does not import {n}")
    return plts[n]

# ---- generic ARM (A32) decoding helpers for the recipe
def _branch(a, top):
    i = word(a)
    if i >> 24 != top: die(f"no {'call' if top == 0xeb else 'jump'} at {a:#x}")
    o = i & 0xffffff
    if o & 0x800000: o -= 0x1000000
    return (a + 8 + (o << 2)) & 0xffffffff
def call(a): return _branch(a, 0xeb)              # bl
def jump(a): return _branch(a, 0xea)              # b
def is_op(a, mask, value): return word(a) & mask == value
def low12(a): return word(a) & 0xfff
def literal(a):                                   # ldr[cc] rX, [pc, #n]
    if not is_op(a, 0x0fff0000, 0x059f0000): die(f"no literal load at {a:#x}")
    return word(a + 8 + low12(a))
def add_imm(a):                                   # add rX, rY, #imm
    if not is_op(a, 0x0ff00000, 0x02800000): die(f"no add at {a:#x}")
    i = word(a); v, r = i & 0xff, ((i >> 8) & 0xf) * 2
    return ((v >> r) | (v << (32 - r))) & 0xffffffff
def record(text, layout, ptr_at):
    """The table record (struct layout as for struct.unpack) whose pointer field at ptr_at leads to this
    zero-terminated text. Returns every such record."""
    at = data.find(text.encode() + b'\0')
    hits = []
    while at >= 0:
        va = None
        for sva, so, fsz, _, _ in segs:
            if so <= at < so + fsz: va = sva + at - so
        if va is not None:
            want = struct.pack('<I', va); size = struct.calcsize(layout); o = data.find(want)
            while o >= 0:
                if o >= ptr_at and (o - ptr_at) % 4 == 0 and o - ptr_at + size <= len(data):
                    hits.append(struct.unpack_from(layout, data, o - ptr_at))
                o = data.find(want, o + 1)
        at = data.find(text.encode() + b'\0', at + 1)
    if not hits: die(f"no table record for {text}")
    return hits
guards = {}
def guard(a, n=1):
    for k in range(n):
        if in_rw(a + 4 * k): die("a guard word is in writable memory")
        guards[a + 4 * k] = word(a + 4 * k)

# ---- run the recipe
env = dict(word=word, byte=byte, literal=literal, call=call, jump=jump, add_imm=add_imm, low12=low12, is_op=is_op,
           plt=plt, slot=slot, in_rw=in_rw, record=record, max=max, len=len, __builtins__={})
try: lines = open(sys.argv[2]).read().splitlines()
except OSError as e: die(f"cannot read the hand file: {e}")
for n, l in enumerate(lines, 1):
    l = l.split('#')[0].strip()
    if not l: continue
    try:
        if l.startswith('check '):
            if not eval(l[6:], env): die(f"hand file line {n}: check failed: this hmi's code is not as expected")
        elif l.startswith('guard '):
            guard(*eval('(' + l[6:] + ',)', env))
        else:
            m = re.fullmatch(r'([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+)', l)
            if not m: die(f"hand file line {n}: not understood")
            env[m.group(1)] = eval(m.group(2), env)
    except SystemExit: raise
    except Exception as e: die(f"hand file line {n}: {e}")
if env.get('sha256') != sha: die("this hmi is not the file the hand file was made for (SHA-256 differs)")

NEED = ['MUTEX', 'DIRTY', 'ALPHA_SET', 'INFO_TAG', 'INFO_ALPHA', 'LAYERS', 'NLAYERS', 'FBO_A', 'FBO_B', 'FBO_NONE',
        'SCR_APPCONN', 'SCR_CARPLAY', 'GOT_TS_READ', 'GOT_SWAP']
for k in NEED:
    if not isinstance(env.get(k), int): die(f"the hand file gives no {k}")
if not guards: die("the hand file names no guard words")
out = ["/* GENERATED by wcpui/derive.py from the owner's own hmi and the gitignored hand file. Never commit. */",
       f"#define HMI_SIZE {len(data)}",
       "#define HMI_SHA256 { " + ", ".join(f"0x{x:02x}" for x in bytes.fromhex(sha)) + " }",
       "#define HMI_GUARDS { " + ", ".join(f"{{0x{a:x}u,0x{v:08x}u}}" for a, v in sorted(guards.items())) + " }",
       f"#define HMI_TEXT_LO 0x{text[0][0]:x}u", f"#define HMI_TEXT_HI 0x{text[0][0] + text[0][2]:x}u",
       f"#define HMI_RW_LO 0x{rw[0][0]:x}u", f"#define HMI_RW_HI 0x{rw[0][0] + rw[0][3]:x}u"]
out += [f"#define HMI_{k} 0x{v:x}{'' if k in ('NLAYERS', 'SCR_APPCONN', 'SCR_CARPLAY') else 'u'}"
        for k, v in sorted(env.items()) if k.isupper() and isinstance(v, int) and not k.startswith('ICON_')]
out += [f"#define HMI_{k} {v}" for k, v in sorted(env.items()) if k.startswith('ICON_') and isinstance(v, int)]
out += [f'#define HMI_{k} "{v}"' for k, v in sorted(env.items()) if k.isupper() and isinstance(v, str) and '"' not in v and '\\' not in v]
open(sys.argv[3], 'w').write("\n".join(out) + "\n")
print(f"derive.py: {len(guards)} guard words; header written")
