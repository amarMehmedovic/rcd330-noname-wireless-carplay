"""Unpacks the radio kernel (kernelImage from the update) and its built-in config.
usage: k.py <kernelImage> <output folder>"""
import sys,zlib,re,lzma,ctypes
d=open(sys.argv[1],'rb').read()[64:]
out=None
i=d.find(b'\x1f\x8b\x08')
while i>=0:
    try:
        o=zlib.decompressobj(31).decompress(d[i:])
        if len(o)>1000000: out=o;print('gzip',len(o));break
    except Exception: pass
    i=d.find(b'\x1f\x8b\x08',i+1)
if out is None:
    print('lzop',d.find(b'\x89LZO'),'xz',d.find(b'\xfd7zXZ'),'lzma',d.find(b'\x5d\0\0'));sys.exit()
open(sys.argv[2]+'/vmlinux.bin','wb').write(out)
j=out.find(b'IKCFG_ST')
if j>=0:
    open(sys.argv[2]+'/config','wb').write(zlib.decompress(out[j+8:],31));print('ikconfig found')
print(re.search(rb'Linux version [^\n]+',out).group().decode())
for s in [b'cfg80211_',b'mac80211',b'usb_register_driver',b'hci_register_dev',b'rfcomm_',b'wiphy_new',b'tun_chr_open',b'module_layout']:
    print(s.decode(), out.count(s))
