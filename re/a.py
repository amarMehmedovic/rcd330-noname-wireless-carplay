import sys
exec(open(__import__('os').path.join(__import__('os').path.dirname(__file__),'dis.py')).read())
for x in sys.argv[2:]:
    a0,a1=(int(v,16) for v in x.split('-'))
    print('---',x)
    for a,m,o,n in out:
        if a0<=a<=a1: print(f'{a:x} {m} {o} {n}'[:100])
starts=[i for i,(a,m,o,n) in enumerate(out) if m=='push' and 'lr' in o]
for i,(a,m,o,n) in enumerate(out):
    if n in ("'AP_VER'",): print('AP_VER ref', hex(a), 'in', hex(out[max(s for s in starts if s<=i)][0]))
