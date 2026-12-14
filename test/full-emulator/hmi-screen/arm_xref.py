#!/usr/bin/env python3
# Small disassembly helper for the radio's stripped ARM programs (pyelftools + capstone, in the build container).
# Run inside the container: python3 -I arm_xref.py <elf> find "<text>" | dis <hexaddr> <count> | callers <hexaddr>
# usage: xref.py <elf> find <string>   -> addresses of string + code refs (literal pool words)
#        xref.py <elf> dis <hexaddr> <n> -> disassemble n instrs (ARM)
#        xref.py <elf> callers <hexaddr> -> bl/b sites targeting addr
import sys, struct
from elftools.elf.elffile import ELFFile
from capstone import *
f=open(sys.argv[1],'rb'); e=ELFFile(f)
segs=[(s['p_vaddr'],s['p_offset'],s['p_filesz']) for s in e.iter_segments() if s['p_type']=='PT_LOAD']
data=open(sys.argv[1],'rb').read()
def rd(va,n):
    for v,o,sz in segs:
        if v<=va<v+sz: return data[o+va-v:o+va-v+n]
    return b''
text=e.get_section_by_name('.text'); tva=text['sh_addr']; tdat=text.data()
md=Cs(CS_ARCH_ARM,CS_MODE_ARM)
def code_refs(target):
    pk=struct.pack('<I',target); out=[]
    i=tdat.find(pk)
    while i!=-1:
        if i%4==0: out.append(tva+i)
        i=tdat.find(pk,i+1)
    return out
def users_of_pool(pool):
    # find ldr rX,[pc,#imm] within 4KB before pool that loads it
    res=[]
    start=max(tva,pool-4096)
    for ins in md.disasm(rd(start,pool-start),start):
        if ins.mnemonic.startswith('ldr') and '[pc' in ins.op_str:
            try:
                imm=int(ins.op_str.split('#')[-1].rstrip(']'),0)
            except: continue
            if ins.address+8+imm==pool: res.append(ins.address)
    return res
cmd=sys.argv[2]
if cmd=='find':
    s=sys.argv[3].encode()
    ro=e.get_section_by_name('.rodata'); rva=ro['sh_addr']; rdat=ro.data()
    i=rdat.find(s)
    while i!=-1:
        a=rva+i
        pools=code_refs(a)
        print(hex(a), repr(rdat[i:i+60].split(b'\0')[0]), 'pools', [hex(p) for p in pools], 'users', [hex(u) for p in pools for u in users_of_pool(p)])
        i=rdat.find(s,i+1)
elif cmd=='dis':
    a=int(sys.argv[3],16); n=int(sys.argv[4])
    for k,ins in enumerate(md.disasm(rd(a,n*4),a)):
        extra=''
        if ins.mnemonic.startswith('ldr') and '[pc, #' in ins.op_str:
            imm=int(ins.op_str.split('#')[-1].rstrip(']'),0); p=ins.address+8+imm
            w=struct.unpack('<I',rd(p,4))[0]; s=rd(w,48).split(b'\0')[0]
            extra=f'  ; ={hex(w)} {s!r}' if s and all(32<=c<127 for c in s[:8]) else f'  ; ={hex(w)}'
        print(f'{ins.address:08x}: {ins.mnemonic} {ins.op_str}{extra}')
elif cmd=='callers':
    t=int(sys.argv[3],16)
    for i in range(0,len(tdat),4):
        w=struct.unpack('<I',tdat[i:i+4])[0]
        if (w>>25)&7==5:
            off=w&0xffffff
            if off&0x800000: off-=0x1000000
            if tva+i+8+off*4==t: print(hex(tva+i), 'bl' if w&(1<<24) else 'b', 'cond',hex(w>>28))
