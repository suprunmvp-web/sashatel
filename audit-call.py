#!/usr/bin/python3
import csv,datetime as dt,gzip,json,os,re,sqlite3,subprocess,sys,tarfile,tempfile,io
from pathlib import Path
from collections import Counter
ROOT=Path('/var/log/sashatel-asterisk')
APP=Path('/opt/sashatel-cdr-export')
DB=Path('/var/lib/sashatel-cdr-export/stats.sqlite')
def audit(tag,end):
 assert re.fullmatch('[a-f0-9]{16}',tag) and re.fullmatch('[0-9]{4}',end)
 os.umask(0o077)
 directory=Path(tempfile.mkdtemp(prefix='st-call-',dir='/root'))
 records=[]
 with (APP/'tests.jsonl').open() as f:
  for line in f:
   if tag in line:
    x=json.loads(line)
    if x[0]==tag:records.append(x)
 if len(records)!=1:sys.exit('Test record missing or ambiguous')
 row=records[0]
 uid,link,channel,sip=row[16:20]
 if not re.fullmatch(r'\d{10}\.\d+',link):sys.exit('Invalid LinkedID')
 start=int(link.split('.')[0])
 stop=start+max(15,int(row[12] or 0)//1000)+10
 ids={uid,link}
 keys={tag,channel,sip,uid,link}-{''}
 files=sorted(p for p in ROOT.rglob('*') if p.is_file() and not p.is_symlink() and ROOT.resolve() in p.resolve().parents)
 def lines(p):
  with (gzip.open if p.suffix=='.gz' else open)(p,'rt',errors='replace') as f:
   yield from f
 def readcsv(p):
  for r in csv.reader(lines(p)):
   if r:yield r
 for p in files:
  if '.csv' not in p.name.lower():continue
  try:
   for r in readcsv(p):
    if link in r:
     ids.update(v for v in r if re.fullmatch(r'\d{10}\.\d+',v))
     keys.update(v for v in r if v.startswith(('PJSIP/','Local/')) and len(v)>12)
  except (OSError,csv.Error,EOFError) as e:print('CSV read error',type(e).__name__)
 keys.update(ids)
 pattern=re.compile('|'.join(re.escape(k)+(r'(?!\d)' if k in ids else '') for k in keys))
 def related(s):return bool(pattern.search(s))
 times=set()
 for t in range(start-10,stop+1):
  for delta in (0,10800):
   d=dt.datetime.fromtimestamp(t+delta,dt.timezone.utc)
   times.update([d.strftime('%Y-%m-%d %H:%M:%S'),d.strftime('%Y-%m-%dT%H:%M:%S'),d.strftime('%b %e %H:%M:%S')])
 stamp=re.compile('|'.join(map(re.escape,times)))
 number=re.compile(r'(?<![\d.])(?:\+?[78][ ()-]*)?[3489](?:[ ()-]*\d){9}(?![\d.])')
 suffix=re.compile(r'[ ()-]*'.join(end)+r'(?!\d)')
 stats=Counter()
 def save(name,lineset,window=False):
  out=[]
  for s in lineset:
   direct=related(s)
   if not direct and not window and not stamp.search(s[:100]):continue
   if re.search(r'(?i)authorization|password|secret|token|private.key',s):continue
   kind='ID' if direct else 'TIME'
   stats[kind+' rows']+=1
   if direct and ('-cdr-' in name or '-cel-' in name):
    fields={'cdr-Master':{3:'src'},'cdr-SashaIdentity':{3:'clid',4:'src'},'cel-SashaIdentity':{3:'num',4:'ani'}}.get(name.split('-',2)[-1],{})
    try:
     values=next(csv.reader([s]))
     for index,label in fields.items():
      v=values[index]
      match=number.search(v)
      status='***'+re.sub(r'\D','',match[0])[-4:] if match else ('non-phone' if v else 'empty')
      stats['field '+name+' '+label+' '+status]+=1
    except (IndexError,csv.Error,StopIteration):print(name,'format mismatch')
   s=s.rstrip()
   out.append(s)
   if end in s or suffix.search(s) or any(re.sub(r'\D','',m[0]).endswith(end) for m in number.finditer(s)):
    stats[kind+' suffix rows']+=1
    print(name,kind,'phone-shaped' if any(re.sub(r'\D','',m[0]).endswith(end) for m in number.finditer(s)) else 'digits only')
  if out:
   a=('\n'.join(out)+'\n').encode()
   info=tarfile.TarInfo(name);info.size=len(a);info.mode=0o600
   archive.addfile(info,io.BytesIO(a))
   print(name,len(out))
 with tarfile.open(directory/'call.tar.gz','w:gz') as archive:
  save('test.jsonl',[json.dumps(row,ensure_ascii=False)])
  for i,p in enumerate(files):
   name='log-'+str(i)
   if p.name.split('.')[0] in ('Master','SashaIdentity','messages','security','queue_log','full','debug'):
    name+='-'+('cdr-' if 'cdr-custom' in p.parts else 'cel-' if 'cel-custom' in p.parts else '')+p.name.split('.')[0]
   try:save(name,lines(p))
   except (OSError,EOFError) as e:print(name,type(e).__name__)
  try:
   with sqlite3.connect(DB.as_uri()+'?mode=ro',uri=True) as db:
    for table in ('calls','events'):
     col='id' if table=='calls' else 'uid'
     sql='SELECT * FROM '+table+' WHERE '+col+' IN ('+','.join('?' for _ in ids)+')'
     save(table+'.jsonl',(json.dumps(list(r),default=str) for r in db.execute(sql,tuple(ids))))
  except sqlite3.Error as e:print('SQLite',type(e).__name__)
  for unit in ('sashatel-asterisk','sashatel-phone-test','sashatel-cdr-export','sashatel-trunks'):
   proc=subprocess.run(['journalctl','--no-pager','-o','short-iso-precise','-u',unit,'--since','@'+str(start-10),'--until','@'+str(stop)],capture_output=True,text=True,errors='replace')
   if proc.returncode:print(unit,'journal unavailable')
   else:save(unit+'.journal',[s for s in proc.stdout.splitlines() if not s.startswith('--')],True)
 for k,v in stats.items():
  if k.startswith('field '):print(k,v)
 print('Files scanned',len(files),'channel IDs',len(ids))
 for kind in ('ID','TIME'):print(kind,'rows',stats[kind+' rows'],'suffix hits',stats[kind+' suffix rows'])
 print('Private archive',directory/'call.tar.gz')
if __name__=='__main__':audit(*sys.argv[1:])
