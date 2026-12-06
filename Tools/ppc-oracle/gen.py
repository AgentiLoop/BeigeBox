# Random PowerPC instruction streams, run on QEMU (-d cpu) as an oracle. Usage: gen.py SEED N TAG
import random, struct, sys, subprocess, re, os
seed=int(sys.argv[1]); N=int(sys.argv[2]); tag=sys.argv[3]; only=sys.argv[4].split(',') if len(sys.argv)>4 else None
R=random.Random(seed); START=0xFFF00100
code=[]
def emit(w): code.append(w&0xFFFFFFFF)
def pc(): return START+4*len(code)
def D(op,rd,ra,imm): return op<<26|rd<<21|ra<<16|(imm&0xFFFF)
def X(rd,ra,rb,xo,rc=0): return 31<<26|rd<<21|ra<<16|rb<<11|xo<<1|rc
def li32(r,v): emit(D(15,r,0,v>>16)); emit(D(24,r,r,v&0xFFFF))
def li(r,v): emit(D(14,r,0,v))
def mtspr(spr,rs): emit(31<<26|rs<<21|(spr&31)<<16|(spr>>5)<<11|467<<1)
def mfspr(spr,rd): emit(31<<26|rd<<21|(spr&31)<<16|(spr>>5)<<11|339<<1)
GC=[0,1,2,0xFFFFFFFF,0x80000000,0x7FFFFFFF,0xFFFF,0x8000,0x7FFF,0xFF,0x80,0x7F,31,32,33,63,64,0x10000,0xFFFF0000,0x55555555,0xAAAAAAAA,0x80000001,0xFFFFFFFE]
def rv():
    x=R.random()
    return R.choice(GC) if x<0.35 else (R.getrandbits(R.randint(1,32)) if x<0.6 else R.getrandbits(32))
def dbl():
    x=R.random()
    if x<0.25: return struct.unpack(">Q",struct.pack(">d",R.choice([0.0,-0.0,1.0,-1.0,0.5,1.5,2.5,-2.5,3.0,1e10,-1e10,2147483647.0,2147483648.0,-2147483648.0,-2147483649.0,4294967296.0,1e300,-1e300,1e-300,5e-324,2.2250738585072014e-308,1.7976931348623157e308,float('inf'),float('-inf'),3.4028234663852886e38,3.4028235677973366e38,1.401298464324817e-45,1e-40,0.1,1/3,16777216.0,16777217.0,0.49999999999999994])))[0]
    if x<0.30: return R.choice([0x7FF8000000000000,0xFFF8000000000001,0x7FF0000000000001,0x7FF4000000000000,0x000FFFFFFFFFFFFF,0x8000000000000001])
    if x<0.85: return R.getrandbits(1)<<63|(1023+R.randint(-40,40))<<52|R.getrandbits(52)
    if x<0.93: return R.getrandbits(1)<<63|(1023+R.randint(-160,160))<<52|(R.getrandbits(23)<<29)
    return R.getrandbits(64)
rom=bytearray(4<<20)
for k in range(256): rom[0x10000+8*k:0x10008+8*k]=struct.pack(">Q",dbl() if R.random()<0.6 else R.getrandbits(64))
for k in range(32): rom[0x11000+8*k:0x11008+8*k]=struct.pack(">Q",dbl())
RB,WB=30,31
def base(): return R.choice([RB,WB])
def disp(al=1): return R.randrange(-0x400,0x3C0)&~(al-1)
def rd(): return R.randrange(30)
def rs(): return R.randrange(32)
def rt(*avoid):
    while True:
        r=R.randrange(1,30)
        if r not in avoid: return r
def filler(): r=R.randrange(1,30); emit(D(14,r,r,1))
def g_arith():
    xo=R.choice([8,10,40,104,136,138,200,202,232,234,235,266,459,491]); b=0 if xo in(104,200,202,232,234) else rs()
    emit(31<<26|rd()<<21|rs()<<16|b<<11|R.getrandbits(1)<<10|xo<<1|R.getrandbits(1))
def g_mulh(): emit(X(rd(),rs(),rs(),R.choice([11,75]),R.getrandbits(1)))
def g_logic():
    xo=R.choice([28,60,124,284,316,412,444,476,24,536,792,26,922,954,824,24,536,792,824])
    b=0 if xo in(26,922,954) else rs()
    emit(X(rs(),rd(),b,xo,R.getrandbits(1)))
def g_imm():
    k=R.randrange(4)
    if k==0: emit(D(R.choice([7,8,12,13,14,15]),rd(),rs(),R.getrandbits(16)))
    elif k==1: emit(D(R.choice([24,25,26,27,28,29]),rs(),rd(),R.getrandbits(16)))
    elif k==2: emit(D(R.choice([10,11]),R.randrange(8)<<2,rs(),R.choice([0,1,0xFFFF,0x8000,0x7FFF,R.getrandbits(16)])))
    else: emit(X(R.randrange(8)<<2,rs(),rs(),R.choice([0,32])))
def g_rot():
    op=R.choice([20,21,23]); emit(op<<26|rs()<<21|rd()<<16|R.randrange(32)<<11|R.randrange(32)<<6|R.randrange(32)<<1|R.getrandbits(1))
def g_cr():
    k=R.randrange(5)
    if k==0: emit(19<<26|R.randrange(32)<<21|R.randrange(32)<<16|R.randrange(32)<<11|R.choice([33,129,193,225,257,289,417,449])<<1)
    elif k==1: emit(19<<26|R.randrange(8)<<23|R.randrange(8)<<18)
    elif k==2: emit(31<<26|rs()<<21|R.getrandbits(8)<<12|144<<1)
    elif k==3: emit(X(rd(),0,0,19))
    else: emit(31<<26|R.randrange(8)<<23|512<<1)
def g_spr():
    k=R.randrange(4)
    if k==0: mfspr(R.choice([1,8,9]),rd())
    elif k==1: mtspr(R.choice([8,9]),rs())
    elif k==2: t=rt(); li32(t,(R.getrandbits(3)<<29)|R.choice([0,0,1,5,32,127,R.getrandbits(7)])); mtspr(1,t)
    else: t=rt(); li(t,R.choice([0,1,2,3])); mtspr(9,t)
def g_load():
    k=R.randrange(4)
    if k==0: emit(D(R.choice([32,34,40,42]),rd(),base(),disp()))
    elif k==1: t=rt(); li(t,disp()); emit(X(rd(),base(),t,R.choice([23,87,279,343,534,790])))
    elif k==2:
        t=rt(); emit(D(14,t,base(),disp())); emit(D(R.choice([33,35,41,43]),rt(t),t,R.randrange(-0x100,0x100)))
    else:
        t=rt(); u=rt(t); emit(D(14,t,base(),disp())); li(u,R.randrange(-0x100,0x100)); emit(X(rt(t,u),t,u,R.choice([55,119,311,375])))
def g_store():
    k=R.randrange(4)
    if k==0: emit(D(R.choice([36,38,44]),rs(),WB,disp()))
    elif k==1: t=rt(); li(t,disp()); emit(X(rs(),WB,t,R.choice([151,215,407,662,918])))
    elif k==2: t=rt(); emit(D(14,t,WB,disp())); emit(D(R.choice([37,39,45]),rs(),t,R.randrange(-0x100,0x100)))
    else: t=rt(); u=rt(t); emit(D(14,t,WB,disp())); li(u,R.randrange(-0x100,0x100)); emit(X(rs(),t,u,R.choice([183,247,439])))
def g_multi():
    k=R.randrange(6)
    if k==0: emit(D(47,R.randrange(18,32),WB,disp(4)))
    elif k==1:
        d=R.randrange(20,30); t=R.randrange(1,d); emit(D(14,t,base(),disp(4))); emit(D(46,d,t,0)); li32(RB,0xFFC10400); li32(WB,0x10400)
    elif k==2:
        d=R.randrange(0,21); nb=R.randrange(1,min(32,4*(29-d))+1); emit(D(14,29,base(),disp())); emit(31<<26|d<<21|29<<16|(nb%32)<<11|597<<1)
    elif k==3:
        nb=R.randrange(1,33); emit(D(14,29,WB,disp())); emit(31<<26|rs()<<21|29<<16|(nb%32)<<11|725<<1)
    elif k==4:
        d=R.randrange(0,21); n=R.randrange(1,min(32,4*(29-d))+1); t=rt(*range(d,29)) if False else 29
        li32(t,(R.getrandbits(3)<<29)|n); mtspr(1,t); li(29,disp()); emit(X(d,base(),29,533))
    else:
        n=R.randrange(0,33); li32(29,(R.getrandbits(3)<<29)|n); mtspr(1,29); li(29,disp()); emit(X(rs(),WB,29,661))
def g_branch():
    k=R.randrange(5); lk=R.getrandbits(1)
    if k==4: t=rt(); li(t,R.choice([1,2])); mtspr(9,t)
    if k in(0,4): emit(16<<26|R.randrange(32)<<21|R.randrange(32)<<16|8|lk); filler()
    elif k==1: t=rt(); li32(t,pc()+20); mtspr(8,t); emit(19<<26|R.randrange(32)<<21|R.randrange(32)<<16|16<<1|lk); filler()
    elif k==2: t=rt(); li32(t,pc()+20); mtspr(9,t); emit(19<<26|(R.randrange(32)|4)<<21|R.randrange(32)<<16|528<<1|lk); filler()
    else: emit(18<<26|8|lk); filler()
def fr(): return R.randrange(32)
def g_fp():
    k=R.randrange(10); rc=1 if R.random()<0.1 else 0
    if k<4:
        op=R.choice([63,59]); xo=R.choice([18,20,21,25,28,29,30,31,20,21,25])
        a,b,c=fr(),fr(),fr()
        if xo==25: b=0
        if xo in(18,20,21): c=0
        emit(op<<26|fr()<<21|a<<16|b<<11|c<<6|xo<<1|rc)
    elif k==4: emit(63<<26|fr()<<21|fr()<<16|fr()<<11|fr()<<6|23<<1|rc)
    elif k==5: emit(63<<26|fr()<<21|fr()<<11|R.choice([12,14,15,40,72,136,264,12,14,15])<<1|rc)
    elif k==6: emit(63<<26|R.randrange(8)<<23|fr()<<16|fr()<<11|R.choice([0,32])<<1)
    elif k==7:
        j=R.randrange(4)
        if j==0: emit(63<<26|fr()<<21|583<<1)
        elif j==1: emit(63<<26|7<<23|R.randrange(4)<<12|134<<1)
        elif j==2: emit(63<<26|R.choice([30,31])<<21|R.choice([38,70])<<1)
        else: emit(63<<26|R.randrange(8)<<23|R.randrange(8)<<18|64<<1)
    elif k==8:
        j=R.randrange(4)
        if j==0: emit(D(R.choice([48,50]),fr(),base(),disp(4)))
        elif j==1: t=rt(); li(t,disp(4)); emit(X(fr(),base(),t,R.choice([535,599])))
        elif j==2: t=rt(); emit(D(14,t,base(),disp(4))); emit(D(R.choice([49,51]),fr(),t,R.randrange(-0x40,0x40)*4))
        else: t=rt(); u=rt(t); emit(D(14,t,base(),disp(4))); li(u,R.randrange(-0x40,0x40)*4); emit(X(fr(),t,u,R.choice([567,631])))
    else:
        j=R.randrange(4)
        if j==0: emit(D(R.choice([52,54]),fr(),WB,disp(4)))
        elif j==1: t=rt(); li(t,disp(4)); emit(X(fr(),WB,t,R.choice([663,727,983])))
        elif j==2: t=rt(); emit(D(14,t,WB,disp(4))); emit(D(R.choice([53,55]),fr(),t,R.randrange(-0x40,0x40)*4))
        else: t=rt(); u=rt(t); emit(D(14,t,WB,disp(4))); li(u,R.randrange(-0x40,0x40)*4); emit(X(fr(),t,u,R.choice([695,759])))
def g_misc():
    k=R.randrange(4)
    if k==0: t=rt(); li(t,disp(4)); emit(X(rd(),WB,t,20)); 
    elif k==1: t=rt(); li(t,disp(4)); emit(X(rt(t),WB,t,20)); emit(X(rs(),WB,t,150,1))
    elif k==2: t=rt(); li(t,disp(4)); emit(X(rs(),WB,t,150,1))
    else: t=rt(); li(t,disp()); emit(X(0,WB,t,1014))
def g_seed(): li32(rd(),R.choice(GC))
gens={'arith':(g_arith,14),'mulh':(g_mulh,3),'logic':(g_logic,12),'imm':(g_imm,10),'rot':(g_rot,8),'cr':(g_cr,5),'spr':(g_spr,4),'load':(g_load,8),'store':(g_store,8),'multi':(g_multi,5),'branch':(g_branch,7),'fp':(g_fp,20),'misc':(g_misc,2),'seed':(g_seed,4)}
if only: gens={k:v for k,v in gens.items() if k in only or k=='seed'}
names=list(gens); weights=[gens[k][1] for k in names]
# preamble
li32(3,0x3040); emit(31<<26|3<<21|146<<1)
li32(3,0x4000); mtspr(1008,3)
li32(28,0xFFC11000)
for k in range(32): emit(D(50,k,28,8*k))
li32(3,R.getrandbits(32)); emit(31<<26|3<<21|0xFF<<12|144<<1)
li32(3,R.getrandbits(3)<<29); mtspr(1,3); li32(3,R.getrandbits(32)); mtspr(9,3); li32(3,R.getrandbits(32)); mtspr(8,3)
for r in range(30): li32(r,rv())
li32(RB,0xFFC10400); li32(WB,0x10400)
body=pc()
while len(code)*4+START-body<4*N: gens[R.choices(names,weights)[0]][0]()
end=pc(); emit(0x48000000)
rom[0x300100:0x300100+4*len(code)]=b''.join(struct.pack(">I",w) for w in code)
open(f'/tmp/diff/{tag}.rom','wb').write(rom)
log=f'/tmp/diff/{tag}.qlog'
if os.path.exists(log): os.remove(log)
cmd=f"ulimit -f {max(20000,12*N)}; perl -e 'alarm 40; exec @ARGV' -- /opt/homebrew/bin/qemu-system-ppc -M g3beige -m 64 -bios /tmp/diff/{tag}.rom -display none -serial none -monitor none -parallel none -net none -accel tcg,one-insn-per-tb=on -d cpu,fpu,nochain -D {log}"
p=subprocess.run(cmd,shell=True,capture_output=True,text=True)
txt=open(log,'r',errors='replace').read(60<<20)
blocks=txt.split('\nNIP ')
out=[]; done=False
for b in blocks[1:]:
    m=re.match(r'([0-9a-f]+)\s+LR ([0-9a-f]+) CTR ([0-9a-f]+) XER ([0-9a-f]+)',b)
    if not m: continue
    nip=int(m.group(1),16)
    if nip<body or nip>end: 
        if out: out.append("# left body at %08x"%nip); break
        continue
    g=[w[-8:] for grp in re.findall(r'GPR\d\d((?: [0-9a-f]{16}){4})',b) for w in grp.split()]
    f=[w for grp in re.findall(r'FPR\d\d((?: [0-9a-f]{16}){4})',b) for w in grp.split()]; cr=re.search(r'\nCR ([0-9a-f]{8})',b); fs=re.search(r'FPSCR ([0-9a-f]{8})',b)
    if len(g)!=32 or len(f)!=32 or not cr or not fs: out.append("# parse failure at %08x"%nip); break
    out.append(" ".join([m.group(1)]+g+[cr.group(1),m.group(4),m.group(2),m.group(3)]+f+[fs.group(1)]))
    if nip==end: done=True; break
open(f'/tmp/diff/{tag}.q','w').write("\n".join(out)+"\n")
print(tag,"instructions in body",(end-body)//4,"qemu states",len(out),"reached end",done,"| qemu stderr:",p.stderr.strip()[:200])
