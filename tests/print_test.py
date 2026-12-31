"""Print service end to end against a pretend printer: framing, copies, padding, cancel, bad data, printer off, access."""
import http.client,os,socket,struct,subprocess,sys,threading,time
B=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))+'/build/mfc6890d'; PORT=8392
got=[]; rate=[0]; pause=[0]; talk=[0]
srv=socket.create_server(('127.0.0.1',0)); pp=srv.getsockname()[1]
def printer():
    while True:
        c,_=srv.accept(); d=bytearray()
        while x:=c.recv(65536):
            d+=x
            if pause[0] and len(d)>300000: c.sendall(b'status'); time.sleep(pause[0]); pause[0]=0
            if rate[0]: time.sleep(len(x)/rate[0])
        c.close(); got.append(bytes(d))
threading.Thread(target=printer,daemon=True).start()
p=subprocess.Popen([B,'--host','127.0.0.1','--port',str(PORT),'--printer-port',str(pp),'--no-advertise'],stderr=subprocess.DEVNULL); time.sleep(1)
def at(t,n,v):
    n=n.encode(); v=v if isinstance(v,bytes) else struct.pack('>i',v) if isinstance(v,int) else v.encode()
    return bytes([t])+struct.pack('>H',len(n))+n+struct.pack('>H',len(v))+v
U=f'ipp://localhost:{PORT}/ipp/print'
def ipp(op,opa=b'',job=b'',doc=b''):
    m=b'\2\0'+struct.pack('>Hi',op,1)+b'\1'+at(0x47,'attributes-charset','utf-8')+at(0x48,'attributes-natural-language','en')+at(0x45,'printer-uri',U)+at(0x42,'requesting-user-name','t')+opa+(b'\2'+job if job else b'')+b'\3'
    c=http.client.HTTPConnection('localhost',PORT,timeout=60); c.request('POST','/ipp/print',m+doc,{'Content-Type':'application/ipp'}); r=c.getresponse().read()
    v={}; i=8
    while i<len(r) and r[i]!=3:
        if r[i]<16: i+=1; continue
        t=r[i]; L=struct.unpack('>H',r[i+1:i+3])[0]; n=r[i+3:i+3+L].decode(); i+=3+L; L=struct.unpack('>H',r[i:i+2])[0]; x=r[i+2:i+2+L]; i+=2+L
        if n: v[n]=struct.unpack('>i',x)[0] if t in(0x21,0x23) else x
    return struct.unpack('>H',r[2:4])[0],v
def pwg(w,h,pages,gray=False,cut=0):
    o=b'RaS2'
    for k in range(pages):
        H=bytearray(1796); H[0:9]=b'PwgRaster'; n=1 if gray else 3
        for off,x in((276,600),(280,600),(340,1),(352,w*72//600),(356,h*72//600),(372,w),(376,h),(384,8),(388,8*n),(392,w*n),(400,18 if gray else 19),(420,n),(452,pages)): struct.pack_into('>I',H,off,x)
        px=b'\x30'*n if k%2==0 else b'\xc0'*n; white=b'\xff'*n
        line=lambda c:b''.join(bytes([min(128,w-x)-1])+c for x in range(0,w,128)); L=b''
        for y in range(0,h,256): L+=bytes([min(256,h-y)-1])+line(px if y//256==4 else white)
        o+=bytes(H)+L
    return o[:len(o)-cut] if cut else o
def wait(j,t=60):
    for _ in range(t*5):
        s,v=ipp(9,at(0x21,'job-id',j))
        if v['job-state']>=7: return v
        time.sleep(.2)
    return v
fails=0
def check(n,ok,info=''):
    global fails; fails+=not ok; print('ok ' if ok else 'BAD',n,info if not ok else '',flush=True)
def send(doc,job=b'',fmt='image/pwg-raster'): n=len(got); s,v=ipp(2,at(0x49,'document-format',fmt),job,doc); w=wait(v['job-id']) if 'job-id' in v else {}; time.sleep(.3); return s,w,got[n:]
def send2(doc,job): n=len(got); s,v=ipp(2,at(0x49,'document-format','image/pwg-raster'),job,doc); w=wait(v['job-id'],150); time.sleep(.5); return s,w,got[n:]
E8=bytes(4608); good=lambda d:d[:4608]==E8 and d[-4610:]==b'\x1b@'+E8; npages=lambda d:d.count(b'\x1b|\1\0\x0bR')+d.count(b'\x1b|\2\0\x0bR')
try:
    s,v,g=send(pwg(4960,7015,1)); check('one colour page',s==0 and v['job-state']==9 and len(g)==1 and good(g[0]) and npages(g[0])==1 and g[0][4610]==2,(s,v))
    s,v,g=send(pwg(4960,7015,1),at(0x21,'copies',3)); check('three copies',len(g)==1 and npages(g[0])==3)
    s,v,g=send(pwg(4960,7015,3),at(0x44,'sides','two-sided-long-edge')); check('3 pages two-sided: blank back added',len(g)==1 and good(g[0]) and npages(g[0])==4 and g[0][4610]==1,[npages(x) for x in g])
    s,v,g=send(pwg(4960,7015,1),at(0x44,'sides','two-sided-long-edge')); check('two-sided data never uses JPEG pages',len(g)==1 and (g[0][4610]==1 or b'2R' not in g[0][4615:4700]))
    s,v,g=send(pwg(4960,7015,1,gray=True),at(0x44,'print-color-mode','monochrome')); check('gray page uses black ink mode',len(g)==1 and b'I0' in g[0][4615:4630])
    s,v,g=send(pwg(4960,7015,2,cut=2000)); check('cut-off document: job fails, data to the printer stays complete',v['job-state']==8 and all(good(x) for x in g),v)
    s,v,g=send(b'hello world'*100); check('garbage is refused',v.get('job-state')==8 and not any(g),v)
    s,v=ipp(2,at(0x49,'document-format','application/pdf'),b'',b'%PDF-1.4'); check('unsupported format',s==0x040a,hex(s))
    pause[0]=75; s,v,g=send2(pwg(4960,7015,2),at(0x44,'sides','two-sided-long-edge')); check('printer pauses 75 s between sides: nothing is lost',v['job-state']==9 and len(g)==1 and good(g[0]) and npages(g[0])==2,(v['job-state'],[len(x) for x in g]))
    rate[0]=400000; n=len(got); s,v=ipp(2,at(0x49,'document-format','image/pwg-raster'),b'',pwg(4960,7015,20)); j=v['job-id']; time.sleep(1.5); s,_=ipp(8,at(0x21,'job-id',j)); rate[0]=0; v=wait(j); time.sleep(.5)
    check('cancel: stops early, printer gets a complete page',s==0 and v['job-state']==7 and len(got)==n+1 and good(got[-1]) and npages(got[-1])<20,(v,npages(got[-1])))
    c=http.client.HTTPConnection('localhost',PORT); c.request('POST','/ipp/print',b'',{'Origin':'http://evil.example'}); check('web pages are refused',c.getresponse().status==403)
    s,v,g=send(pwg(4960,7015,1)); check('still works afterwards',v['job-state']==9)
finally: p.terminate(); p.wait()
print('BAD' if fails else 'all ok'); sys.exit(fails>0)
