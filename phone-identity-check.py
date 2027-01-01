import os,sys,hashlib,fcntl,tempfile,subprocess,shutil,re
from pathlib import Path
helper=r'''
def evidence(link,dest):
 import csv
 if not link:return 'Нет LinkedID'
 def mask(value):
  nums=re.findall(r'(?<!\d)(?:[78])?([3489]\d{9})(?!\d)',value)
  return ','.join(sorted({'получатель' if '7'+x==dest else '***'+x[-4:] for x in nums})) or ('без номера' if value else 'пусто')
 results=[]
 for kind,fields in [('cdr',['clid','src']),('cel',['num','ani'])]:
  path=Path('/var/log/sashatel-asterisk')/(kind+'-custom')/'SashaIdentity.csv'
  seen=set()
  try:
   with os.fdopen(os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),'rb') as f:
    f.seek(max(0,os.fstat(f.fileno()).st_size-524288))
    if f.tell():f.readline()
    for row in csv.reader(f.read().decode(errors='replace').splitlines()):
     if len(row)>=5 and row[0]==link:
      leg=row[2].split('/')[0]
      seen.add((leg if leg in ['Local','PJSIP'] else 'канал')+' '+' '.join(k+'='+mask(v) for k,v in zip(fields,row[3:5])))
  except (OSError,csv.Error):seen.add('ошибка чтения')
  results.append(kind.upper()+' '+(' / '.join(sorted(seen)) or 'нет записи'))
 return ' | '.join(results)
'''
def patch(src):
 anchor='    try:record(vals)'
 if src.count(anchor)!=1:raise ValueError('Unexpected worker')
 out=helper+src.replace(anchor,"""    try:
     time.sleep(1)
     vals[-1]+=' '+evidence(vals[17],n)
    except Exception:vals[-1]+=' Ошибка диагностики'
    try:record(vals)""")
 compile(out,'worker','exec')
 return out
def main():
 os.umask(0o077)
 cfg=Path('/etc/sashatel-asterisk')
 worker=Path('/opt/sashatel-cdr-export/phone-test.py')
 lock=[open('/run/'+x+'.lock','a') for x in ['sashatel-test-setup','st-phone-test']]
 for f in lock:fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
 def cli(cmd):
  return subprocess.check_output(['/opt/sashatel-asterisk/22.12.0/sbin/asterisk','-C',str(cfg/'asterisk.conf'),'-rx',cmd],text=True,timeout=15)
 if not re.search('(?m)^0 active channels',cli('core show channels count')):sys.exit('Busy')
 if hashlib.sha256(worker.read_bytes()).hexdigest()!='e10a9125bebe977390bdfa5a3ef53791d6fbce1f4dcb8c1d14d7d49da768ca0e':sys.exit('Worker changed or patch already installed')
 updates={}
 for k,fields in [('cdr','linkedid,uniqueid,channel,clid,src,dst,dstchannel,start,answer,end,duration,billsec,disposition'),('cel','LinkedID,UniqueID,ChanName,Num,ani,EventType,EventTime')]:
  folder=Path('/var/log/sashatel-asterisk')/(k+'-custom')
  if folder.is_symlink():sys.exit('Unexpected symlink')
  if not folder.exists():
   folder.mkdir(mode=0o700)
   shutil.chown(folder,'sashatel-pbx','sashatel-pbx')
   print('Created',folder)
  subprocess.run(['runuser','-u','sashatel-pbx','--','test','-w',str(folder)],check=True)
  p=cfg/(k+'_custom.conf')
  old=p.read_text()
  if 'SashaIdentity' in old or 'Master.csv' not in old:sys.exit('Check '+p.name)
  updates[p]=old.rstrip()+'\n\n[SashaIdentity.csv]\nformat=dsv\nfields='+fields+'\n'
 updates[worker]=patch(worker.read_text())
 backup=Path(tempfile.mkdtemp(dir='/root',prefix='st-cid-'))
 print('Backup',backup)
 def put(p,data):
  st=p.stat()
  with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as f:
   f.write(data)
   os.fchown(f.fileno(),st.st_uid,st.st_gid)
   os.fchmod(f.fileno(),st.st_mode&0o777)
  os.replace(f.name,p)
 def reload_logs():
  for k in ('cdr','cel'):
   msg=cli('module reload '+k+'_custom.so')
   print(msg.strip())
   if 'reloaded' not in msg.lower() or 'fail' in msg.lower():raise RuntimeError('Reload failed')
 for p in updates:shutil.copy2(p,backup/p.name)
 try:
  for p,data in updates.items():put(p,data.encode())
  reload_logs()
 except BaseException:
  for p in updates:put(p,(backup/p.name).read_bytes())
  reload_logs()
  raise
 print('READY: Journal W')
if __name__=='__main__':main()
