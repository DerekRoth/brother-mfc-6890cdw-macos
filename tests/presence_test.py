"""The service is announced to this Mac only while the printer answers, and never on the network."""
import os,re,socket,subprocess,sys,time
B=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))+'/build/mfc6890d'; NAME=f'mfc6890d test {os.getpid()}'
def listen(port=0): s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',port)); s.listen(64); return s
def browse(kind): return subprocess.Popen(['dns-sd','-B',kind,'local'],stdout=open(f'{tmp}/{kind}','w'))
def seen(kind):       # interfaces the service is currently announced on
    up=set()
    for l in open(f'{tmp}/{kind}'):
        if m:=re.search(r'\s(Add|Rmv)\s+\d+\s+(-?\d+)\s.*'+re.escape(NAME),l): (up.add if m[1]=='Add' else up.discard)(m[2])
    return up
def until(want,t=15):
    end=time.time()+t
    while time.time()<end:
        if all(seen(k)==want for k in KINDS): return True
        time.sleep(.2)
    return False
import tempfile; tmp=tempfile.mkdtemp(); KINDS=['_ipp._tcp','_ipp._tcp,_universal','_uscan._tcp']; fails=0
def check(n,ok):
    global fails; fails+=not ok; print('ok ' if ok else 'BAD',n,'' if ok else {k:seen(k) for k in KINDS},flush=True)
s=listen(); port=s.getsockname()[1]; s.close(); procs=[browse(k) for k in KINDS]
p=subprocess.Popen([B,'--host','127.0.0.1','--port','8393','--printer-port',str(port),'--name',NAME,'--poll','0.5'],stderr=subprocess.DEVNULL)
try:
    time.sleep(3); check('printer off: not announced',all(not seen(k) for k in KINDS))
    s=listen(port); check('printer on: announced, on this Mac only',until({'-1'}))
    s.close(); check('printer off again: withdrawn',until(set()))
    s=listen(port); check('printer on again: announced',until({'-1'}))
    p.terminate(); p.wait(); check('service stopped: withdrawn',until(set()))
    u=subprocess.run([B,'--uri'],capture_output=True,text=True).stdout.strip(); check('queue address',bool(re.fullmatch(r'dnssd://Brother%20MFC-6890CDW\._ipp\._tcp\.local\./\?uuid=[0-9a-f-]{36}',u)))
finally:
    for q in [p,*procs]: q.terminate()
print('BAD' if fails else 'all ok'); sys.exit(fails>0)
