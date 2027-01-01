"""One outbound PBX test, metadata only, no trace file."""
import hashlib, json, os, re, resource, selectors, shutil, struct, subprocess, sys, time
from pathlib import Path
from collections import defaultdict
def digits(s):
    v=re.sub(r'[^0-9]','',s)
    return '7'+v[-10:]
def inspect(body,out,target,session):
    head=body.split(b'\r\n\r\n',1)[0].decode('ascii','replace')
    lines=re.sub(r'\r\n[ \t]+',' ',head).split('\r\n')
    first=lines[0]
    h=defaultdict(list)
    for line in lines[1:]:
        k,sep,v=line.partition(':')
        if not sep or not re.fullmatch('[a-zA-Z0-9-]{1,48}',k): continue
        k=k.lower()
        if 'auth' in k or 'token' in k or 'secret' in k or 'cookie' in k:continue
        h[k].append(v.strip())
    cid=(h.get('call-id') or h.get('i') or [''])[0]
    if not cid:return
    if not session:
        if not out or not re.match('^INVITE sip:[+]?'+re.escape(target)+'@ip[.]beeline[.]ru(?=[:; >])',first,re.I):return
        session.update(cid=cid,seen=set(),peer=set())
    if cid!=session['cid']:return
    match=re.match(r'(?:SIP/2\.0 (\d{3})|([A-Z]{3,12}) )',first)
    if not match:return
    status=match[1] or match[2]
    method=h.get('cseq',[''])[-1].split()
    if not method or not re.fullmatch('[A-Z]{3,12}',method[-1]):return
    method=method[-1]
    label=('OUT ' if out else 'IN  ')+status+(' '+method if match[1] else '')
    if not out:session['peer'].update(h.keys())
    if status in ('BYE','CANCEL') or (method=='INVITE' and match[1] and int(status)>=400 and status not in ('401','407')):
        session.setdefault('end',time.monotonic()+3)
    hits=set()
    for k,values in h.items():
        if k in ('call-id','i','via','v','cseq','date','content-length','session-id','user-agent','server'):continue
        for v in values:
            for num in re.findall(r'(?<![A-Za-z0-9])(?:[+]?[78][ .()-]*)?[3489](?:[ .()-]*[0-9]){9}(?![A-Za-z0-9])',v):
                val=digits(num)
                if val!=target:hits.add(k+'=***'+val[-4:])
    key=(label,tuple(sorted(hits)))
    if key in session['seen']:return
    session['seen'].add(key)
    return label+' '+', '.join(sorted(hits))
def frames(buf,fmt):
    if not fmt:
        if len(buf)<24:return
        order={b'\xd4\xc3\xb2\xa1':'<',b'\xa1\xb2\xc3\xd4':'>',b'\x4d\x3c\xb2\xa1':'<',b'\xa1\xb2\x3c\x4d':'>'}.get(bytes(buf[:4]))
        if not order:raise ValueError('pcap')
        kind=struct.unpack_from(order+'I',buf,20)[0]
        fmt.extend([order,{113:16,276:20,1:14}[kind]])
        del buf[:24]
    while len(buf)>=16:
        size=struct.unpack_from(fmt[0]+'I',buf,8)[0]
        if size>262144:raise ValueError('size')
        if len(buf)<16+size:return
        ip=bytes(buf[16+fmt[1]:16+size])
        del buf[:16+size]
        if len(ip)<28 or ip[0]>>4!=4 or ip[9]!=17:continue
        off=(ip[0]&15)*4
        if off<20 or len(ip)<off+8:continue
        src,dst=struct.unpack_from('!HH',ip,off)
        if 5062 in (src,dst):yield ip[off+8:],src==5062
def main():
    resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    target=json.loads(Path('/opt/sashatel-cdr-export/test-state.json').read_text())['target']
    if not re.fullmatch(r'79[0-9]{9}',target):sys.exit('Unexpected test target')
    binary=shutil.which('tcpdump')
    if not binary:sys.exit('tcpdump unavailable')
    session={};buf=bytearray();fmt=[]
    with subprocess.Popen([binary,'-i','any','-nn','-U','-s','0','-w','-','ip and udp and port 5062'],stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
        try:
            with selectors.DefaultSelector() as sel:
                sel.register(p.stdout,selectors.EVENT_READ)
                until=time.monotonic()+180
                ready=False
                while time.monotonic()<min(until,session.get('end',until)):
                    if not sel.select(1):
                        if p.poll() is not None:break
                        if not ready:
                            print('READY - one test from Sheets, 180s',flush=True);ready=True
                        continue
                    chunk=os.read(p.stdout.fileno(),65536)
                    if not chunk:break
                    buf.extend(chunk)
                    for body,out in frames(buf,fmt):
                        line=inspect(body,out,target,session)
                        if line:
                            until=min(until,time.monotonic()+45)
                            print(line,flush=True)
                    if fmt and not ready:
                        print('READY - one test from Sheets, 180s',flush=True);ready=True
        finally:
            if p.poll() is None:p.terminate()
            p.wait()
    if not session:sys.exit('No matching Beeline INVITE on UDP 5062')
    print('Call-ID fingerprint:',hashlib.sha256(session['cid'].encode()).hexdigest()[:12])
    print('Incoming header names:',', '.join(sorted(session['peer'])) or 'none')
    print('END')
if __name__=='__main__':main()
