#!/bin/bash
set -Eeuo pipefail
umask 077
root=/opt/sashatel-cdr-export
cd "$root"
[[ $EUID == 0 && -f export.py && -f sheet && -f /var/lib/sashatel-cdr-export/google.json ]]
exec 9>/run/sashatel-cdr-update.lock
flock -n 9
cat > "$root/export.py.new" <<'PY'
import os,sqlite3,csv,datetime as dt,json,hmac,secrets,sys,io
from pathlib import Path
base=Path('/var/lib/sashatel-cdr-export')
logs=Path('/var/log/sashatel-asterisk')
def readlog(db,kind,path,salt):
 if not path.is_file(): return 0
 count=0
 with path.open('rb') as f:
  st=os.fstat(f.fileno())
  ident=f'{kind}:{st.st_dev}:{st.st_ino}'
  pos=db.execute('SELECT offset FROM cursors WHERE id=?',(ident,)).fetchone()
  if pos and pos[0]<=st.st_size: f.seek(pos[0])
  while True:
   p=f.tell()
   line=f.readline()
   if not line.endswith(b'\n'): break
   try:
    r=next(csv.reader([line.decode()],strict=True))
    if kind=='cel':
     if len(r)!=6 or not r[3]: raise ValueError()
     db.execute('INSERT OR IGNORE INTO events VALUES(?,?,?,?)',(hmac.digest(salt,line,'sha256').hex(),r[0],r[1],r[3]))
    else:
     start,answer,end,src,dst,status,bill,uid,linked=r
     if not uid or not dst or not bill.isdigit(): raise ValueError()
     ts=dt.datetime.fromisoformat(start)
     duration=int(dt.datetime.fromisoformat(end).timestamp()-ts.timestamp())
     if duration<0: raise ValueError()
     code=hmac.digest(salt,dst.encode(),'sha256').hex()[:24]
     result={'NO ANSWER':'Недозвон','BUSY':'Недозвон','FAILED':'Ошибка'}.get(status,'Не распознано')
     row=[uid,ts.timestamp()/86400+25569+3/24,'','','anon-'+code,result,duration,int(bill),'','',status,'']
     db.execute('INSERT OR IGNORE INTO calls VALUES(?,?,?,?)',(uid,linked,src,json.dumps(row)))
   except (ValueError,csv.Error,StopIteration):
    print('Unexpected format',kind,p)
    break
   count+=1
   db.execute('INSERT OR REPLACE INTO cursors VALUES(?,?)',(ident,f.tell()))
 return count
def collect(db):
 db.executescript('CREATE TABLE IF NOT EXISTS calls(id TEXT PRIMARY KEY,linked TEXT,src TEXT,payload TEXT); CREATE TABLE IF NOT EXISTS cursors(id TEXT PRIMARY KEY,offset INTEGER); CREATE TABLE IF NOT EXISTS events(id TEXT PRIMARY KEY,stamp TEXT,event TEXT,uid TEXT); CREATE TABLE IF NOT EXISTS secret(k BLOB);')
 with db:
  if not db.execute('select k from secret').fetchone(): db.execute('insert into secret values(?)',(secrets.token_bytes(32),))
  salt=db.execute('select k from secret').fetchone()[0]
  for kind in ['cdr','cel']:
   path=logs/(kind+'-custom')/'Master.csv'
   print(kind,readlog(db,kind,path,salt) if path.exists() else 'waiting for Master.csv')
 print('CDR total',db.execute('select count(*) from calls').fetchone()[0])
def push(db):
 key=base/'google.json'
 if not key.exists(): print('Google Sheets: WAITING FOR AUTH'); return
 from google.oauth2.service_account import Credentials
 from google.auth.transport.requests import AuthorizedSession
 info=json.loads(key.read_text())
 if info.get('token_uri')!='https://oauth2.googleapis.com/token': raise ValueError('token_uri')
 client=AuthorizedSession(Credentials.from_service_account_info(info,scopes=['https://www.googleapis.com/auth/spreadsheets']))
 url='https://sheets.googleapis.com/v4/spreadsheets/'+Path(__file__).with_name('sheet').read_text().strip()+'/values/Звонки!'
 deliver(db,client,url)
def deliver(db,client,url):
 db.execute('CREATE TABLE IF NOT EXISTS sheets_cursor (sheet TEXT PRIMARY KEY, last_id INTEGER, pending INTEGER)')
 def save(last,pending):
  with db: db.execute('INSERT OR REPLACE INTO sheets_cursor VALUES(?,?,?)',(url,last,pending))
 def read(span):
  r=client.get(url+span,params={'valueRenderOption':'UNFORMATTED_VALUE'},timeout=15)
  if not r.ok: raise RuntimeError('Sheets read '+str(r.status_code))
  return r.json().get('values',[])
 state=db.execute('SELECT last_id,pending FROM sheets_cursor WHERE sheet=?',(url,)).fetchone()
 last,pending=state or (0,0)
 if read('A1:L1')!=[['ID попытки','Начало · МСК','Транк','Caller ID','ID абонента','Результат','Вызов, с','Соединение, с','SIP','Q.850','Причина завершения','Причина выбора']]: raise RuntimeError('Unexpected columns')
 if not state or pending:
  ids=[str(r[0]) for r in read('A2:A') if r and r[0]!='']
  seen=set(ids)
  if len(seen)!=len(ids):raise RuntimeError('Duplicate sheet IDs')
  if pending: seen={x for x, in db.execute('SELECT id FROM calls WHERE rowid>? AND rowid<=?',(last,pending)) if x in seen}
  local=db.execute('SELECT rowid,id FROM calls WHERE rowid>? ORDER BY rowid',(last,))
  for n,uid in local:
   if uid not in seen:break
   last=n
   seen.remove(uid)
  if any(db.execute('SELECT 1 FROM calls WHERE id=? AND rowid>?',(x,last)).fetchone() for x in seen):raise RuntimeError('Incomplete batch')
  save(last,0)
 total=0
 for _ in range(4):
  batch=list(db.execute('SELECT rowid,payload FROM calls WHERE rowid>? ORDER BY rowid LIMIT 500',(last,)))
  if not batch:break
  save(last,batch[-1][0])
  r=client.post(url+'A1:L:append',params={'valueInputOption':'RAW','insertDataOption':'INSERT_ROWS'},json={'values':[json.loads(v) for _,v in batch]},timeout=25)
  if not r.ok or r.json().get('updates',{}).get('updatedRows')!=len(batch):raise RuntimeError('Sheets append failed '+str(r.status_code))
  last=batch[-1][0]
  save(last,0)
  total+=len(batch)
 print('Sheets exported',total)
if __name__=='__main__':
 db=sqlite3.connect(base/'stats.sqlite')
 collect(db)
 push(db)
PY
python3 -B -c 'import sqlite3,sys;compile(open(sys.argv[1]).read(),"export","exec")' "$root/export.py.new"
chmod 644 "$root/export.py.new"
systemctl stop sashatel-cdr-export.timer
trap 'systemctl start sashatel-cdr-export.timer' EXIT
while systemctl is-active --quiet sashatel-cdr-export.service || [[ $(systemctl show -p ActiveState --value sashatel-cdr-export.service) == activating ]]; do sleep 1; done
cp -p export.py "export.py.before-$(date +%s)"
mv export.py.new export.py
if ! systemctl start sashatel-cdr-export.service; then
 journalctl -u sashatel-cdr-export.service -n 12 --no-pager
 echo 'Export failed. Timer will retry with saved cursor.'
 exit 1
fi
journalctl -u sashatel-cdr-export.service -n 6 --no-pager
