"""Checks the print engine against Brother's original filter (needs Rosetta, numpy, ImageMagick).
The same rasterised page goes through both. Command bytes must be identical; JPEG pages must decode
to the same picture, halftoned pages must put the same amount of ink in the same places.
usage: compare.py ORIGINAL_FILTER ORIGINAL_PPD HBPTOOL [SHARD SHARDS]     (hbptool: see Makefile)"""
import os,re,struct,subprocess,sys,tempfile
import numpy as np
O,OP,TOOL=sys.argv[1:4]; shard,shards=map(int,sys.argv[4:6]) if len(sys.argv)>5 else (0,1)
dims={a:(int(b),int(c)) for a,b,c in re.findall(r'^\*PageSize ([^/:]+)[^:]*:\s*"<</PageSize\[(\d+) (\d+)\]',open(OP,encoding='latin1').read(),re.M)}
def pdf(path,w,h,pages):
    s=[]
    for k in range(48): s.append('%.3f %.3f %.3f rg %d %d 3 40 re f'%(k/47,(k*7%48)/47,1-k/47,36+k*3,h-90))
    for k in range(10): s.append('0 0 0 RG %.2f w 36 %d m %d %d l S'%(.1+.15*k,60+k*6,w-36,60+k*9))
    s.append('0 0 0 rg BT /F1 14 Tf 36 %d Td (Test 123 AaBbGg) Tj ET'%(h-120)); s='\n'.join(s).encode()
    ob=[b'<</Type/Catalog/Pages 2 0 R>>',b'<</Type/Pages/Kids[%s]/Count %d>>'%(b' '.join(b'%d 0 R'%(5+k) for k in range(pages)),pages),b'<</Length %d>>stream\n%s\nendstream'%(len(s),s),b'<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>']
    ob+=[b'<</Type/Page/Parent 2 0 R/MediaBox[0 0 %d %d]/Contents 3 0 R/Resources<</Font<</F1 4 0 R>>>>>>'%(w,h)]*pages
    out=b'%PDF-1.4\n'; off=[]
    for k,x in enumerate(ob,1): off.append(len(out)); out+=b'%d 0 obj\n%s\nendobj\n'%(k,x)
    x=len(out); out+=b'xref\n0 %d\n0000000000 65535 f \n'%(len(ob)+1)+b''.join(b'%010d 00000 n \n'%a for a in off)+b'trailer<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF'%(len(ob)+1,x); open(path,'wb').write(out)
def raster(d):
    i=4; o=b''
    while i<len(d):
        w,h=struct.unpack('<2I',d[i+372:i+380]); bpp,bpl=struct.unpack('<2I',d[i+388:i+396]); i+=1796; assert bpp==24
        o+=np.frombuffer(d,np.uint8,bpl*h,i).reshape(h,bpl)[:,:w*3].tobytes(); i+=bpl*h
    return w,h,o
def split(d):
    assert d[:4608]==bytes(4608) and d[-4610:]==b'\x1b@'+bytes(4608) and d[4608:4610]==b'\x1b|' and d[4611:4615]==b'\0\x0b\x1b@','job framing'; j=4615; pg=[]
    while d[j:j+2]==b'\x1b|':
        k=d.index(b'Y\0\0X\0\0',j)+6; hd=d[j:k]; j=k
        if hd[2]==2:
            jp=b''
            while True:
                assert d[j]==0x47,'block'; L=d[j+1]|d[j+2]<<8
                if not L: assert d[j:j+4]==b'G\0\0\xff'; j+=4; break
                jp+=d[j+4:j+4+L]; j+=4+L
            pg.append((hd,jp)); continue
        assert d[j:j+768]==bytes(768); j+=768; mode=d[j:j+2]; j+=2; pos=0; bands=[]
        while d[j]!=0x0c:
            c=d[j]
            if c==0x46: pos+=(d[j+1]|d[j+2]<<8)/40; j+=3
            elif c==0x69: assert d[j+1:j+5]==b'\x76\x54\x32\1'; rows=[]; bands.append((int(pos),rows)); j+=5
            elif c==0x5a: rows.append(None); j+=1
            else:
                assert c==0x47,'op %x'%c; e=j+3+(d[j+1]|d[j+2]<<8); j+=3; o=bytearray()
                while j<e: n=d[j]>>5; o+=bytes(d[j]&31)+d[j+1:j+1+n]; j+=1+n
                assert j==e; rows.append(bytes(o))
        j+=1; assert all(len(r)==(470 if b'P\x80\x00\x5e' in hd else 465 if mode==b'I1' else 188) for _,r in bands); pg.append((hd+mode,bands))
    assert j==len(d)-4610,'trailing data'; return pg
def ink(bands,w,h,mono):
    out=np.zeros((1 if mono else 4,h,w),np.uint8); top=375 if bands and len(bands[0][1])==470 else 371
    for p,rows in bands:
        for i,r in enumerate(rows):
            if not r: continue
            v=np.frombuffer(r,np.uint8); px=np.stack([v>>6,(v>>4)&3,(v>>2)&3,v&3],1).reshape(-1)[:w]
            if mono: pl,y=0,2*i+p-375
            elif i%5<3: pl,y=i%5,4*(i//5)+p-top
            else: pl,y=3,2*(2*(i//5)+i%5-3)+p-top
            if px.any(): assert 0<=y<h,'ink outside the page'; out[pl,y]+=px
    assert out.max()<=3,'row printed twice'; return out
def px(b): return np.frombuffer(subprocess.run(['magick','jpg:-','-depth','8','-scale','5%','rgb:-'],input=b,capture_output=True).stdout,np.uint8).astype(float)
def blur(a,s=48): _,H,W=a.shape; return a[:,:H//s*s,:W//s*s].reshape(len(a),H//s,s,W//s,s).mean((2,4))/3
def key(s): return s.replace('.ShortGrain','').replace('.LongGrain','').replace('.Fullbleed','')
# ours: duplex tumble gray quality media borderless tray vivid slowdry
D=dict(duplex=0,tumble=0,gray=0,quality=0,media=0,borderless=0,tray=0,vivid=0,slowdry=0)
J=[({'PageSize':s},{},1) for s in dims if 'LongGrain' not in s and s not in('B4.ShortGrain','B4.Fullbleed.ShortGrain','Tabloid.ShortGrain','Tabloid.Fullbleed.ShortGrain')]
J+=[({'PageSize':'A4',**a},b,1) for a,b in(({'BRInputSlot':'Tray1'},{'tray':1}),({'BRInputSlot':'Tray2'},{'tray':2}),({'BRColorMatching':'Vivid'},{'vivid':1}),({'BRSlowDrying':'ON'},{'slowdry':1}),({'BRResolution':'1200x1200dpi'},{'quality':1}))]
J+=[({'PageSize':'A4','BRColorMediaType':m,'BRResolution':q},{'media':n,'quality':k},1) for m,n in(('Inkjet',1),('Glossy',2),('BrotherGlossy',5),('BrotherGlossyR',7)) for q,k in(('1200x1200dpi',1),('1200x2400dpi',2))]
J+=[({'PageSize':'A4'},{},2)]+[({'PageSize':s,'BRMonoColor':'Mono'},{'gray':1},1) for s in('A4','Letter','A3.ShortGrain')]
J+=[({'PageSize':s,'Duplex':'DuplexNoTumble'},{'duplex':1},2) for s in('A4','Letter','A5','B5','Executive')]+[({'PageSize':'A4','Duplex':'DuplexTumble'},{'duplex':1,'tumble':1},2),({'PageSize':'A4','Duplex':'DuplexNoTumble','BRMonoColor':'Mono'},{'duplex':1,'gray':1},2)]
bad=0
for o,mine,pages in J[shard::shards]:
    s=o['PageSize']; mine={**D,**mine,'borderless':int('Fullbleed' in s)}; why=''
    with tempfile.TemporaryDirectory() as t:
        pdf(t+'/x.pdf',*dims[s],pages); full={'Duplex':'None','BRJpeg':'SpeedPrior',**o}
        r=subprocess.run(['/usr/sbin/cupsfilter','-p',OP,'-m','application/vnd.cups-raster',*[x for k,v in full.items() for x in('-o',f'{k}={v}')],t+'/x.pdf'],capture_output=True).stdout
        try:
            a=subprocess.run([O,'1','u','t','1',' '.join(f'{k}={v}' for k,v in full.items())],input=r,capture_output=True,env={'PPD':OP}).stdout
            w,h,rgb=raster(r); b=subprocess.run([TOOL,key(s),str(w),str(h),' '.join(map(str,mine.values()))],input=rgb,capture_output=True,check=True).stdout
            A,B=split(a),split(b); worst=0
            if len(A)!=pages or len(B)!=pages: why='page count %d %d'%(len(A),len(B))
            for (ha,pa),(hb,pb) in zip(A,B):
                if ha!=hb: why='commands differ\n   original %s\n   ours     %s'%(ha.hex(' '),hb.hex(' ')); break
                if ha[2]==2:
                    x,y=px(pa),px(pb); off=round(y.mean()-x.mean()); m=abs(x+off-y).mean()/255; assert abs(off)<=1 and (x<128).sum()>50; lim=.0012
                else:
                    x,y=ink(pa,w,h,ha[-1]==48),ink(pb,w,h,ha[-1]==48); m=abs(blur(x)-blur(y)).max(); assert x.any(); lim=.12
                worst=max(worst,m)
                if m>lim: why='picture differs %.4f'%m
        except Exception as e: why=repr(e)
    known='BRMonoColor' in o and o.get('Duplex','None')!='None' and why.startswith('picture')   # Brother mixes colour ink into two-sided gray; we use black only
    if known: why=''
    bad+=bool(why); print('BAD' if why else 'ok ',{k:v for k,v in o.items()},'%s'%(why or '%s, difference %.4f'%('JPEG' if A[0][0][2]==2 else 'halftone',worst)),flush=True)
sys.exit(bad>0)
