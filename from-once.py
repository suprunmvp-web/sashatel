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

import threading,signal
def prepare(src):
 def cut(a,b,value):
  nonlocal src
  i=src.index(a);j=src.index(b,i)
  src=src[:i]+value+src[j:]
 cut(' if not pending:return',' day=stamp()',""" if pending:raise RuntimeError('Pending Sheets action')
""")
 cut(' if reason:', ' ready()\n',""" if reason:raise RuntimeError(reason)
 if now-data.get('sent',0)<30:raise RuntimeError('Cooldown')
 request=requested(['']*11+[chosen],snapshot)
 mode='From'
 tag=secrets.token_hex(8)
 print('One test: From ***'+request[-4:]+' to ***'+n[-4:],flush=True)
""")
 cut('  hits=[r for r in final','  data.update(sent=',"""  if any(r[2]=='Позвонить' for r in final.values()) or requested(['']*11+[chosen],final)!=request:raise RuntimeError('Queue or permission changed')
""")
 cut('    write(J=localcid','    print(\'RESULT', '')
 src=src.replace('from_user={user}','from_user={request}').replace('{pai_line(request,mode)}','')
 assert 'from_user={request}' in src and 'outbound_auth={k}-auth' in src and '{pai_line(' not in src
 return compile(src,'once','exec')
def main():
 resource.setrlimit(resource.RLIMIT_CORE,(0,0))
 raw=(base/'phone-test.py').read_bytes()
 if hashlib.sha256(raw).hexdigest()!='2894e28b175294e4ebfa7b87375afb3587feaebdfee9a1f9edcdb9f6d69d9b81':sys.exit('Worker changed')
 env={'__name__':'once'}
 exec(prepare(raw.decode()),env)
 target=str(json.loads((base/'test-state.json').read_text())['target'])
 if not re.fullmatch('79[0-9]{9}',target):sys.exit('Invalid target')
 chosen=sys.argv[1]
 if not re.fullmatch('79[0-9]{9}',chosen):sys.exit('Invalid source')
 env['chosen']=chosen
 seen={}
 def record(row):
  fields=seen.get(row[19])
  if fields:
   print('Call-ID matched')
   show(fields,target,chosen)
  else:print('No matched packet')
  with (base/'tests.jsonl').open('a') as f:f.write(json.dumps(row)+'\n')
 env['record']=record
 ready=threading.Event()
 def capture(p):
  buf=bytearray();fmt=[]
  while True:
   data=os.read(p.stdout.fileno(),65536)
   if not data:return
   buf.extend(data)
   for packet,out in frames(buf,fmt):
    result=inspect(packet,target) if out else None
    if result:seen[result[0]]=result[1]
   if fmt:ready.set()
 with subprocess.Popen(['tcpdump','-i','any','-nn','-U','-s','0','-w','-','ip and udp and src port 5062 and dst port 5060'],stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=dict(os.environ,LC_ALL="C")) as p:
  try:
   t=threading.Thread(target=capture,args=(p,),daemon=True);t.start()
   with selectors.DefaultSelector() as sel:
    sel.register(p.stderr,selectors.EVENT_READ)
    if sel.select(3) and b'listening on' in os.read(p.stderr.fileno(),4096):ready.set()
   if not ready.wait(2) or not t.is_alive() or p.poll() is not None:sys.exit('Capture unavailable, no call')
   env['run']()
  finally:
   if p.poll() is None:p.terminate()
if __name__=='__main__':
 try:main()
 except RuntimeError as e:sys.exit(str(e))
 except Exception as e:sys.exit(type(e).__name__+' - stopped, do not auto-retry')
