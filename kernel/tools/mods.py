import sys
from elftools.elf.elffile import ELFFile
import struct,glob
radio={l.split()[1]:int(l.split()[0],16) for l in open(sys.argv[1])}
for k in sorted(glob.glob(sys.argv[2]+'/opt/*.ko')+glob.glob(sys.argv[2]+'/mirrorlink/*.ko')):
    s=ELFFile(open(k,'rb')).get_section_by_name('__versions'); d=s.data()
    ok=bad=miss=0; ml=None
    for o in range(0,len(d),64):
        c=struct.unpack_from('<I',d,o)[0]; n=d[o+4:o+64].split(b'\0')[0].decode()
        if n=='module_layout': ml=hex(c)
        if n not in radio: miss+=1
        elif radio[n]==c: ok+=1
        else: bad+=1
    print(k.split('fw/')[1],'ok',ok,'mismatch',bad,'missing',miss,'module_layout',ml)
print('radio module_layout',hex(radio.get('module_layout',0)))
