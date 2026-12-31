"""Pretend printer: saves each connection's data to DIR/N.prn. Usage: fake_printer.py PORT DIR [BYTES_PER_SECOND]"""
import socket,sys,time
port,out=int(sys.argv[1]),sys.argv[2]; rate=int(sys.argv[3]) if len(sys.argv)>3 else 0
s=socket.create_server(("127.0.0.1",port)); n=0
while True:
    c,_=s.accept(); n+=1; t=0
    with open(f"{out}/{n}.prn","wb") as f:
        while d:=c.recv(65536):
            f.write(d); f.flush(); t+=len(d)
            if rate: time.sleep(len(d)/rate)
    c.close(); print("job",n,t,"bytes",flush=True)
