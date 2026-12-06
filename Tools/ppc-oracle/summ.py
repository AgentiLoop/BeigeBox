import sys,re,collections
kinds=collections.Counter(); ex=collections.defaultdict(list)
for l in sys.stdin:
    if not l.startswith('MISMATCH'): continue
    p=l.split(' | '); op=int(l.split()[2]); xo=int(l.split()[4])
    k=xo
    if op==59 or (op==63 and (xo&31) in (18,20,21,23,25,26,28,29,30,31)): k=xo&31
    if op not in (19,31,59,63): k=0
    fs=set()
    for d in p[1].split(', '):
        n=d.split()[0]
        fs.add('fpr' if re.fullmatch(r'f\d+',n) else 'gpr' if re.fullmatch(r'r\d+',n) else n)
    if fs=={'fpscr'}: key=(op,k,'fpscr-only')
    else: key=(op,k,'+'.join(sorted(fs-{'fpscr'})))
    kinds[key]+=1
    if len(ex[key])<int(sys.argv[1]) : ex[key].append(l.strip())
for k,v in sorted(kinds.items(),key=lambda x:(x[0][2]=='fpscr-only',-x[1])):
    print(v,k)
    if k[2]!='fpscr-only':
        for e in ex[k]: print('     ',e[:int(sys.argv[2])])
