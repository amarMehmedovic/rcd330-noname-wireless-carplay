"""Recovers the radio kernel's exported symbols and CRCs.
usage: rec.py <vmlinux.bin> <radio.symvers>"""
import sys
import re,struct,sys
b=open(sys.argv[1],'rb').read()
words=struct.unpack('<%dI'%(len(b)//4),b[:len(b)//4*4])
m=max(re.finditer(rb'(?:[A-Za-z_][A-Za-z0-9_.$]{1,120}\x00){500,}',b),key=lambda x:x.end()-x.start())
ss,se=m.span(); starts=[];p=ss
for x in b[ss:se].split(b'\0')[:-1]: starts.append(p);p+=len(x)+1
S=set(starts)|{ss+1}
pairs=[i for i in range(ss//4-30000, ss//4) if words[i]-0x80008000 in S]
print('strings',len(starts),'first_off',ss,'pointer words',len(pairs),'range',pairs[0],pairs[-1],'strings_word',ss//4)
count=len(pairs); end=pairs[-1]+1; tab=end-2*count; crc_at=end
print('entries',count,'words between table end and strings',ss//4-end)
ents=[]
for k in range(count):
  o=words[tab+2*k+1]-0x80008000
  assert o in S,(k,o)
  ents.append((b[o:b.index(b'\0',o)].decode(),words[crc_at+k]))
open(sys.argv[2],'w').write(''.join(f'0x{c:08x}\t{n}\n' for n,c in ents))
