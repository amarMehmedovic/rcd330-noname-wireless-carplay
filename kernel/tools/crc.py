import re,subprocess,glob,os,collections
need=open('../need.txt').read().split()
radio={l.split()[1]:int(l.split()[0],16) for l in open('../radio.symvers')}
g=subprocess.run('grep -rEo "EXPORT_(PER_CPU_)?SYMBOL(_GPL)?\\([A-Za-z0-9_]+\\)" --include=*.c kernel mm fs net lib drivers/base drivers/usb crypto arch/arm init security block ipc drivers/clk drivers/rtc drivers/input',shell=True,capture_output=True,text=True).stdout
where=collections.defaultdict(list)
for l in g.splitlines():
    f,m=l.split(':',1); where[m.split('(')[1][:-1]].append(f)
files=collections.defaultdict(list); nof=[]
for s in need:
    c=[f for f in where.get(s,[]) if not (f.startswith('arch/') and not f.startswith('arch/arm/')) and os.path.exists(f)]
    # prefer files the configuration actually builds
    c.sort(key=lambda f:('nommu' in f, f.endswith('percpu-km.c') , 'slob' in f or 'slab.c' in f))
    if s=='__kmalloc' or s.startswith('kmem_') or s in('kfree','ksize','krealloc'): c.sort(key=lambda f: f!='mm/slub.c')
    if c: files[c[0]].append(s)
    else: nof.append(s)
M="ARCH=arm CROSS_COMPILE=arm-linux-gnueabi- CC=arm-linux-gnueabi-gcc-9 HOSTCFLAGS=-fcommon".split()
got={};fail=[]
for f,syms in files.items():
    i=f[:-2]+'.i'
    r=subprocess.run(['make',*M,'KCFLAGS=-D__GENKSYMS__',i],capture_output=True,text=True)
    if r.returncode or not os.path.exists(i): fail.append(f);continue
    o=subprocess.run(['scripts/genksyms/genksyms','-a','arm'],stdin=open(i),capture_output=True,text=True).stdout
    for n,v in re.findall(r'__crc_(\w+) = (0x[0-9a-f]+)',o): 
        if n in syms: got[n]=int(v,16)
    os.remove(i)
ok=[s for s in got if got[s]==radio[s]]; bad=[s for s in got if got[s]!=radio[s]]
rest=[s for s in need if s not in got]
print('checked',len(got),'match',len(ok),'mismatch',len(bad),'not computed',len(rest),'of',len(need))
print('MISMATCH',bad[:80]); print('NOTCOMPUTED',rest[:60]); print('failed files',fail[:10])
