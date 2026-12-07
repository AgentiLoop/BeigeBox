import struct,os
class HFS:
    def __init__(s,path,pstart512):
        s.f=open(os.path.expanduser(path),'rb'); s.ps=pstart512*512
        s.f.seek(s.ps+1024); m=s.m=s.f.read(162)
        assert m[:2]==b'BD'
        s.nm,=struct.unpack(">H",m[18:20]); s.absz,=struct.unpack(">I",m[20:24]); alst,=struct.unpack(">H",m[28:30])
        s.base=s.ps+alst*512
        ext=struct.unpack(">6H",m[150:162]); cat=b''
        for i in range(3):
            if ext[2*i+1]: s.f.seek(s.base+ext[2*i]*s.absz); cat+=s.f.read(ext[2*i+1]*s.absz)
        s.cat=cat; s.catext=ext; s.catsize,=struct.unpack(">I",m[146:150])
        s.nodeSize,=struct.unpack(">H",cat[32:34]); s.files=[]
        n,=struct.unpack(">I",cat[24:28])
        while n:
            node=cat[n*s.nodeSize:(n+1)*s.nodeSize]; fl,bl,typ,h,nrec=struct.unpack(">IIbBH",node[:12])
            for r in range(nrec):
                off,=struct.unpack(">H",node[s.nodeSize-2*(r+1):s.nodeSize-2*r]); klen=node[off]
                parent,=struct.unpack(">I",node[off+2:off+6]); nl=node[off+6]; name=node[off+7:off+7+nl]
                d=off+1+klen; d+=d&1
                if node[d]==2:
                    rec=node[d:d+102]
                    s.files.append(dict(parent=parent,name=name,catoff=n*s.nodeSize+d,type=rec[4:8],dlen=struct.unpack(">I",rec[26:30])[0],dphy=struct.unpack(">I",rec[30:34])[0],rlen=struct.unpack(">I",rec[36:40])[0],dext=struct.unpack(">6H",rec[74:86]),rext=struct.unpack(">6H",rec[86:98])))
            n=fl
    def find(s,name,parent=2): return [x for x in s.files if x['name']==name and x['parent']==parent]
    def data(s,x):
        out=b''
        for i in range(3):
            if x['dext'][2*i+1]: s.f.seek(s.base+x['dext'][2*i]*s.absz); out+=s.f.read(x['dext'][2*i+1]*s.absz)
        assert len(out)>=x['dlen'],"extents overflow"; return out[:x['dlen']]
    def catfileoffset(s,off):
        # byte offset in image of catalog-file offset `off`
        for i in range(3):
            n=s.catext[2*i+1]*s.absz
            if off<n: return s.base+s.catext[2*i]*s.absz+off
            off-=n
