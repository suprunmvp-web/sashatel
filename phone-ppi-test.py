"""One outbound PBX test, metadata only, no trace file."""
import hashlib, json, os, re, resource, selectors, shutil, struct, subprocess, sys, time
from pathlib import Path
from collections import defaultdict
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

base=Path('/opt/sashatel-cdr-export')
def inspect(body,target):
    lines=re.sub(r'\r\n[ \t]+',' ',body.split(b'\r\n\r\n',1)[0].decode('ascii','replace')).split('\r\n')
    if not re.match(r'^INVITE sip:\+?'+re.escape(target)+r'@ip\.beeline\.ru(?=[:; >])',lines[0],re.I):return
    h=defaultdict(list)
    for line in lines[1:]:
        key,_,val=line.partition(':')
        key=key.lower()
        if key in ('from','f','call-id','i','p-asserted-identity','remote-party-id','p-preferred-identity'):
            h[key].append(val.strip())
    cid=(h['call-id'] or h['i'] or [''])[0]
    if not cid:return
    result={}
    for name in ['from','p-asserted-identity','remote-party-id','p-preferred-identity']:
        items=h[name] or (h['f'] if name=='from' else [])
        values=[]
        for item in items:
            for uri in re.findall(r'(?i)(?:^|<|,\s*)(?:sips?|tel):([^@;>,\s]+)',item):
                values.append(uri.lstrip('+') if re.fullmatch(r'\+?[78][0-9]{10}',uri) else 'non-phone')
        result[name]=tuple(values or (['unparsed'] if items else []))
    return cid,result
def show(fields,target,expected):
    for k,values in fields.items():
        def label(v):
            if not v.isdigit():return v
            if v==target:return 'destination'
            return '***'+v[-4:]+(' MATCH' if v==expected else ' DIFFERENT' if expected else '')
        print(k,', '.join(map(label,values)) or 'absent',flush=True)
def main():
    resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    target=str(json.loads((base/'test-state.json').read_text())['target'])
    if not re.fullmatch('79[0-9]{9}',target):sys.exit('Invalid target')
    history=base/'tests.jsonl'
    offset=history.stat().st_size
    cid=None
    seen=[]
    buf=bytearray();fmt=[]
    with subprocess.Popen(['tcpdump','-i','any','-nn','-U','-s','0','-w','-','ip and udp and src port 5062 and dst port 5060'],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL) as p:
        try:
            until=time.monotonic()+180
            with selectors.DefaultSelector() as sel:
                sel.register(p.stdout,selectors.EVENT_READ)
                while time.monotonic()<until:
                    if sel.select(.4):
                        chunk=os.read(p.stdout.fileno(),65536)
                        if not chunk:sys.exit('tcpdump stopped')
                        buf.extend(chunk)
                        ready=bool(fmt)
                        for data,out in frames(buf,fmt):
                            packet=inspect(data,target) if out else None
                            if not packet:continue
                            if not cid:
                                cid=packet[0];until=time.monotonic()+45
                                print('INVITE',hashlib.sha256(cid.encode()).hexdigest()[:12],flush=True)
                            if cid==packet[0] and packet[1] not in seen:
                                seen.append(packet[1]);show(packet[1],target,None)
                        if fmt and not ready and not cid:print('READY - PPI - one Sheets test, 180s',flush=True)
                    if cid:
                        with history.open('rb') as f:
                            f.seek(offset)
                            for line in f:
                                if not line.endswith(b'\n'):continue
                                row=json.loads(line)
                                if len(row)<23 or row[19]!=cid:continue
                                m=re.search(r'Запрос PPI: (79[0-9]{9})(?!\d)',row[22])
                                if not m:sys.exit('Journal matched, no PPI requested')
                                print('Journal Call-ID matched. Requested ***'+m[1][-4:])
                                for fields in seen:show(fields,target,m[1])
                                return
        finally:
            if p.poll() is None:p.terminate()
    print('No matching journal entry' if cid else 'No matching INVITE')

import fcntl,tempfile
def upgrade(src):
 def edit(a,b,count=1):
  nonlocal src
  if src.count(a)!=count:raise ValueError(a)
  src=src.replace(a,b)
 edit('Тестирование!A:N','Тестирование!A:O')
 edit(" return {i:(a+['']*14)[:14]", """ if v[0][14:15]!=['Режим SIP']:raise RuntimeError('Проверь O')
 return {i:(a+['']*15)[:15]""")
 edit('def pai_line(value):','def pai_line(value,mode):')
 edit(" return ' same => n,Set(PJSIP_HEADER(add,P-Asserted-Identity)", """ header={'PAI':'P-Asserted-Identity','PPI':'P-Preferred-Identity'}[mode]
 return ' same => n,Set(PJSIP_HEADER(add,'+header+')""")
 edit(' request=requested(row,snapshot)',""" request=requested(row,snapshot)
 mode=row[14] or 'PAI'
 if mode not in ('PAI','PPI') or (row[14] and not request):raise RuntimeError('Проверь L и O')""")
 edit('pai_line(request)','pai_line(request,mode)')
 edit('if len(hits)!=1 or requested','if len(hits)!=1 or hits[0][14]!=row[14] or requested')
 edit('Запрос PAI: ', "Запрос '+mode+': ",2)
 compile(src,'worker','exec')
 return src.encode()
def install():
 os.umask(0o077)
 locks=[open('/run/'+x+'.lock','a') for x in ('sashatel-test-setup','st-phone-test')]
 for f in locks:fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
 p=base/'phone-test.py'
 old=p.read_bytes()
 if b"header={'PAI':'P-Asserted-Identity','PPI':'P-Preferred-Identity'}" in old:return
 if hashlib.sha256(old).hexdigest()!='9c92015a4bd8f485a8e42facd4ff5bed19874008b718fe9f851edae140373e23':sys.exit('Worker changed')
 new=upgrade(old.decode())
 with tempfile.NamedTemporaryFile(dir='/root',prefix='before-ppi-',delete=False) as b:
  b.write(old)
  print('Backup',b.name)
 with tempfile.NamedTemporaryFile(dir=base,delete=False) as t:t.write(new)
 os.replace(t.name,p)
if __name__=='__main__':
 install()
 main()
