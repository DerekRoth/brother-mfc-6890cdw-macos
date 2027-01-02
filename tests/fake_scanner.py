"""Bridge test against a simulated scanner: feeder with 3 pages, error status, dropped connection."""
import os,re,socket,subprocess,threading,time,urllib.request,urllib.error,sys
B=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))+'/build/mfc6890d'
J=b'\xff\xd8'+b'page'*3000+b'\xff\xd9'; mode='adf'
def rec(d): return b''.join(b'\x64'+len(d[i:i+4093]).to_bytes(2,'little')+d[i:i+4093] for i in range(0,len(d),4093))
def client(c):
    c.sendall(b'+OK 200\r\n'); b=b''; page=0
    while True:
        d=c.recv(4096)
        if not d: return
        b+=d
        while b'\x80' in b:
            m,b=b.split(b'\x80',1)
            if m[:2]==b'\x1bI': t=b'300,300,%d,290,3424,428,5064'%(1 if mode=='adf' else 2); c.sendall(len(t).to_bytes(2,'little')+t)
            elif m[:2]==b'\x1bX':
                page+=1
                if mode=='error': c.sendall(b'\xc3')
                elif mode=='drop': c.sendall(rec(J)[:5000]); c.shutdown(2); c.close(); return
                else:
                    x=rec(J.replace(b'page',b'pg%02d'%page))+(b'\x81' if page<3 else b'\x80')
                    for i in range(0,len(x),1500): c.sendall(x[i:i+1500]); time.sleep(.002)
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',0)); s.listen(5)
def loop():
    while True: c,_=s.accept(); threading.Thread(target=client,args=(c,),daemon=True).start()
threading.Thread(target=loop,daemon=True).start()
p=subprocess.Popen([B,'--host','127.0.0.1','--port','8391','--scanner-port',str(s.getsockname()[1]),'--no-advertise'],stderr=subprocess.DEVNULL); time.sleep(1)
U='http://127.0.0.1:8391/eSCL/'
def get(u):
    try:
        with urllib.request.urlopen(u,timeout=20) as r: return r.status,r.read()
    except urllib.error.HTTPError as e: return e.code,b''
    except Exception as e: return type(e).__name__,b''
def job(): return urllib.request.urlopen(urllib.request.Request(U+'ScanJobs',b'<s><InputSource>Feeder</InputSource><XResolution>300</XResolution></s>'),timeout=10).headers['Location']
ok=True
def check(n,v):
    global ok; ok&=bool(v); print('ok ' if v else 'BAD',n)
try:
    check('feeder reported loaded',b'ScannerAdfLoaded' in get(U+'ScannerStatus')[1])
    l=job(); r=[get(l+'/NextDocument') for _ in range(4)]
    check('3 feeder pages, each intact and distinct',[x[1] for x in r[:3]]==[J.replace(b'page',b'pg%02d'%k) for k in(1,2,3)]); check('404 after last page',r[3][0]==404)
    mode='error'; l=job(); check('scanner error gives 404',get(l+'/NextDocument')[0]==404); check('status Aborted',b'>Aborted<' in get(U+'ScannerStatus')[1])
    mode='drop'; l=job(); check('dropped connection is not reported as a good page',get(l+'/NextDocument')[0]!=200)
    mode='adf'; l=job(); check('works again after failures',get(l+'/NextDocument')[1]==J.replace(b'page',b'pg01'))
    r=urllib.request.Request(l,method='DELETE'); check('cancel',urllib.request.urlopen(r,timeout=10).status==200); check('new job after cancel',get(job()+'/NextDocument')[0]==200)
finally: p.kill()
sys.exit(not ok)
