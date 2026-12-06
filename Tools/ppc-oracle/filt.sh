#!/bin/zsh
# real (defined-behaviour) mismatches only: drops mffs/fctiw upper bits, divide by zero/overflow, FPSCR-only, QEMU re-entry artefacts
grep MISMATCH /tmp/diff/all.res | grep -v "xo 583 \|| fpscr [0-9A-F]*!=[0-9A-F]* |" | python3 -c "
import sys,re
n=0
for l in sys.stdin:
    p=l.split(' | '); op=int(l.split()[2]); xo=int(l.split()[4]); ins=p[2]
    if op==31 and (xo&511) in (459,491):
        b=re.search(r'rB\d+=([0-9A-F]{8})',ins).group(1); a=re.search(r'rA\d+=([0-9A-F]{8})',ins).group(1)
        if b=='00000000' or (a=='80000000' and b=='FFFFFFFF'): continue
    if op==63 and xo in (14,15):
        d=[x for x in p[1].split(', ') if not x.startswith('fpscr')]
        if all(re.match(r'f\d+ ',x) and x.split()[1].split('!=')[0][8:]==x.split()[1].split('!=')[1][8:] for x in d): continue
    if re.search(r'\| pc ([0-9A-F]{8})!=([0-9A-F]{8}) \|',l) and re.search(r'@([0-9A-F]{8})',l).group(1)==re.search(r'pc [0-9A-F]{8}!=([0-9A-F]{8})',l).group(1): continue
    n+=1; print(l.strip()[:int(sys.argv[1]) if len(sys.argv)>1 else 300])
print('REAL MISMATCHES',n)
" $1
