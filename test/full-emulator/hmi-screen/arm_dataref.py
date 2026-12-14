#!/usr/bin/env python3
# Lists instructions that read or write one absolute address (literal-pool base + offset), e.g. a global flag.
# Run inside the build container: python3 -I arm_dataref.py <elf> <hexaddr>
# find instructions that store to a given absolute address via literal-pool base + offset (approx):
# lists functions whose literal pool contains base B where B+off == target for off in [-4095,4095], and str with that off.
import sys, struct
from elftools.elf.elffile import ELFFile
from capstone import *
e=ELFFile(open(sys.argv[1],'rb')); t=e.get_section_by_name('.text'); tva=t['sh_addr']; d=t.data()
target=int(sys.argv[2],16)
md=Cs(CS_ARCH_ARM,CS_MODE_ARM); md.detail=False; md.skipdata=True
regs={}
for i in range(0,len(d),4):
    pass
# linear sweep, track ldr rX,=const; report str/strb using [rX,#off] hitting target
for ins in md.disasm(d,tva):
    m=ins.mnemonic; o=ins.op_str
    if m=='ldr' and '[pc, #' in o:
        r=o.split(',')[0]; imm=int(o.split('#')[-1].rstrip(']'),0); p=ins.address+8+imm
        if tva<=p<tva+len(d): regs[r]=struct.unpack('<I',d[p-tva:p-tva+4])[0]
        continue
    if m.startswith('str') or m.startswith('ldr'):
        if '[' in o:
            base=o.split('[')[1].split(',')[0].rstrip(']')
            off=0
            if '#' in o.split('[')[1]: 
                try: off=int(o.split('[')[1].split('#')[1].rstrip(']!'),0)
                except: off=None
            if off is not None and base in regs and regs[base]+off==target:
                print(hex(ins.address), m, o)
    dst=o.split(',')[0] if o else ''
    if dst in regs and not m.startswith(('str','cmp','tst','push','b')): regs.pop(dst,None)
    if m in ('bl','blx','bx','pop') or m.startswith('b'): 
        if m in ('bl','blx'): [regs.pop(r,None) for r in ('r0','r1','r2','r3','ip')]
