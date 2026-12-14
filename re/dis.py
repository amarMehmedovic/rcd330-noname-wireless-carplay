import sys,struct,re
from elftools.elf.elffile import ELFFile
from capstone import Cs,CS_ARCH_ARM,CS_MODE_ARM
f=ELFFile(open(sys.argv[1],'rb'))
segs=[(s['p_vaddr'],s.data()) for s in f.iter_segments() if s['p_type']=='PT_LOAD']
def rd(a,n):
    for v,d in segs:
        if v<=a<v+len(d): return d[a-v:a-v+n]
    return b''
def cstr(a):
    b=rd(a,200).split(b'\0')[0]
    if len(b)>=2 and all(32<=c<127 or c in (9,10,13) for c in b): return b.decode()
# plt names
ds=f.get_section_by_name('.dynsym'); rel=f.get_section_by_name('.rel.plt'); plt=f.get_section_by_name('.plt')
got={r['r_offset']:ds.get_symbol(r['r_info_sym']).name for r in rel.iter_relocations()}
md=Cs(CS_ARCH_ARM,CS_MODE_ARM); md.skipdata=True
names={}
code=plt.data(); ins=list(md.disasm(code,plt['sh_addr']))
for i in range(len(ins)-2):
    a,b,c=ins[i:i+3]
    if a.mnemonic=='add' and a.op_str.startswith('ip, pc') and c.mnemonic=='ldr' and c.op_str.startswith('pc, [ip'):
        def imm(o):
            p=[x.strip() for x in o.split(',')]
            v=int(p[2].lstrip('#'),0)
            if len(p)==4: r=int(p[3].lstrip('#'),0); v=((v>>r)|(v<<(32-r)))&0xffffffff
            return v
        g=a.address+8+imm(a.op_str)+imm(b.op_str)+int(re.search(r'#(0x[0-9a-f]+|\d+)',c.op_str).group(1),0)
        if g in got: names[a.address]=got[g]
t=f.get_section_by_name('.text'); T=list(md.disasm(t.data(),t['sh_addr']))
out=[]
for i,x in enumerate(T):
    note=''
    m=re.match(r'(\w+), \[pc, #(-?0x[0-9a-f]+|-?\d+)\]',x.op_str)
    if x.mnemonic.startswith('ldr') and m:
        v=struct.unpack('<I',rd(x.address+8+int(m.group(2),0),4).ljust(4,b'\0'))[0]
        s=cstr(v); note=repr(s) if s else hex(v)
    if x.mnemonic in('bl','b') and x.op_str.startswith('#'):
        a=int(x.op_str[1:],0)
        if a in names: note=names[a]
    out.append((x.address,x.mnemonic,x.op_str,note))
