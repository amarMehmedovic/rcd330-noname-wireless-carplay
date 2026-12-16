import sys
exec(open(__import__('os').path.join(__import__('os').path.dirname(__file__),'dis.py')).read())
want=sys.argv[2]
starts=[i for i,(a,m,o,n) in enumerate(out) if m=='push' and 'lr' in o]+[len(out)]
for s,e in zip(starts,starts[1:]):
    if any(want in n for *_,n in out[s:e]):
        print('=== function',hex(out[s][0]))
        for a,m,o,n in out[s:e]:
            if n or m in('bl','blx','cmp','beq','bne','bgt','blt','ble','bge') or (m=='b'):
                print(f'{a:x} {m} {o} {n}'[:150])

def show(start):
    i=[k for k,(a,*_) in enumerate(out) if a==start][0]
    print('=== function',hex(start))
    n0=0
    for a,m,o,n in out[i:i+700]:
        if n0 and m=='push' and 'lr' in o: break
        n0+=1
        if n in('log_optional','printlog','memset') or n.startswith("'src/") or n in("'DEBUG'","'ERROR'","'WARN'"): continue
        if n or m in('bl','cmp','beq','bne','bgt','blt','ble','bge','b'): print(f'{a:x} {m} {o} {n}'[:130])
for s in sys.argv[3:]: show(int(s,16))

def rng(a0,a1):
    for a,m,o,n in out:
        if a0<=a<=a1 and (n or m in('bl','cmp','beq','bne','b','bgt','ble')) and n not in('printlog','log_optional',"'DEBUG'","'src/update_main.cpp'") and not str(n).startswith('_Z'):
            print(f'{a:x} {m} {o} {n}'[:120])
