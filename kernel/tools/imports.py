from elftools.elf.elffile import ELFFile
import glob
mods=['net/wireless/cfg80211','net/bluetooth/bluetooth','net/bluetooth/rfcomm/rfcomm','drivers/bluetooth/btusb','crypto/arc4','crypto/ccm','crypto/hmac','crypto/sha256_generic','../drv/8821cu']
radio={l.split()[1] for l in open('../radio.symvers')}
own=set();imp={}
import os
for m in mods:
    if not os.path.exists(m+'.ko'): print('not built',m);continue
    st=ELFFile(open(m+'.ko','rb')).get_section_by_name('.symtab')
    for s in st.iter_symbols():
        if s.name.startswith('__ksymtab_'): own.add(s.name[10:])
        if s['st_shndx']=='SHN_UNDEF' and s.name: imp.setdefault(s.name,set()).add(m.split('/')[-1])
need=sorted(set(imp)-own)
miss=[s for s in need if s not in radio]
print('imports',len(need),'missing from radio kernel',len(miss))
for s in miss: print('  ',s,imp[s])
open('../need.txt','w').write('\n'.join(s for s in need if s in radio))
