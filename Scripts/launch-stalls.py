#!/usr/bin/env python3
# Lists every launch in a reel.log and whether a CPU-bound main-thread stall (>= 8 s busy, > 5 s user CPU)
# began within 70 s of its first frame. Usage: Scripts/launch-stalls.py <reel.log> [since, e.g. 2026-12-18T09:00]
import re,sys,datetime as d
lines=open(sys.argv[1],errors='replace').read().split('\n')
since=sys.argv[2] if len(sys.argv)>2 else ''
def ts(l):
    try: return d.datetime.fromisoformat(l[:23])
    except: return None
L=[]
for l in lines:
    if l[:23]<since: continue
    if 'launch: first frame' in l: L.append([ts(l),None,l[l.find('(inactive'):][:12]])
    m=re.search(r'main thread busy for ([\d.]+)s .*?user ([\d.]+)',l)
    if m and L and L[-1][1] is None:
        t=ts(l)
        if t and (t-L[-1][0]).total_seconds()<70 and float(m.group(1))>=8 and float(m.group(2))>5: L[-1][1]=m.group(1)
for t,s,a in L: print(t,'STALL '+s if s else '-',a)
print(len(L),'launches,',sum(1 for x in L if x[1]),'stalled')
