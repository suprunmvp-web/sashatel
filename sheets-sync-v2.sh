#!/bin/bash
set -Eeuo pipefail
umask 077
cd /opt/sashatel-cdr-export
[[ $EUID == 0 ]]
exec 8>/run/sashatel-trunks-install.lock
flock -n 8
conf=/etc/sashatel-asterisk
file=$conf/pjsip.conf
managed=$conf/sashatel-managed.conf
[[ -f "$file" && ! -L "$file" && ! -L "$managed" ]]
systemctl is-active --quiet sashatel-asterisk
install -d -m 700 /var/lib/sashatel-trunks
cat >trunks.py.new <<'TRUNKS'
import os,re,sys,json,hashlib,subprocess,tempfile,time,socket,ipaddress,collections
from pathlib import Path
D=Path('/etc/sashatel-asterisk')
F=D/'sashatel-managed.conf'
db=Path('/var/lib/sashatel-trunks/registry.json')
def put(p,b,mode=0o600):
 with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as t:
  t.write(b)
  if mode==0o640:os.fchown(t.fileno(),0,(D/'pjsip.conf').stat().st_gid)
  os.fchmod(t.fileno(),mode)
  t.flush();os.fsync(t.fileno())
 os.replace(t.name,p)
def cli(c):
 return subprocess.check_output(['/opt/sashatel-asterisk/22.12.0/sbin/asterisk','-C',str(D/'asterisk.conf'),'-rx',c],timeout=12,text=True)
def reload():
 for m in ['res_pjsip.so','res_pjsip_outbound_registration.so']:
  if 'reloaded successfully' not in cli('module reload '+m).lower():raise RuntimeError('reload')
def key(name):return 'stg'+hashlib.sha256(name.encode()).hexdigest()[:20]
def profile(row):
 name,host,user,auth,proxy,port,transport,pw=row[:8]
 if not all(isinstance(v,str) for v in row[:5]+row[6:8]):raise ValueError()
 if not re.fullmatch(r'[A-Za-z0-9._+-]{1,80}',user) or not re.fullmatch(r'[A-Za-z0-9._+@-]{1,150}',auth):raise ValueError()
 if not re.fullmatch(r'[!-~]{1,200}',pw) or any(x in pw for x in (';','\\','$','"')) or pw.startswith('='):raise ValueError()
 if transport.upper()!='UDP' or not str(port).isdigit() or not 1<=int(port)<=65535:raise ValueError()
 proxy=proxy or host
 for h in {host,proxy}:
  if not re.fullmatch(r'(?:[a-zA-Z0-9-]{1,63}\.)+[A-Za-z]{2,63}',h):raise ValueError()
  if not all(ipaddress.ip_address(a[4][0]).is_global for a in socket.getaddrinfo(h,int(port),socket.AF_INET,socket.SOCK_DGRAM)):raise ValueError()
 k=key(name)
 extra=f'outbound_proxy=sip:{proxy}:{port}\\;lr\n' if proxy!=host else ''
 return f"""[{k}-auth]
type=auth
auth_type=userpass
username={auth}
password={pw}

[{k}]
type=registration
transport=uis-udp
outbound_auth={k}-auth
server_uri=sip:{host}:{port}
client_uri=sip:{user}@{host}
contact_user={user}
{extra}expiration=300
retry_interval=60
max_retries=3
auth_rejection_permanent=yes
forbidden_retry_interval=0

"""
def apply(reg):
 old=F.read_bytes()
 new=''.join(reg[k] for k in sorted(reg)).encode()
 if new==old:return
 if not re.search(r'(?m)^0 active channels',cli('core show channels count')):raise RuntimeError('busy')
 put(F,new,0o640)
 try:
  reload()
  for _ in range(6):
   time.sleep(1)
   if set(re.findall(r'\b(stg[0-9a-f]{20})/',cli('pjsip show registrations')))==set(reg):break
  else:raise RuntimeError('profile mismatch')
  put(db,json.dumps(reg).encode())
 except BaseException:
  put(F,old,0o640)
  reload()
  raise
def main():
 from google.oauth2.service_account import Credentials
 from google.auth.transport.requests import AuthorizedSession
 info=json.loads(Path('/var/lib/sashatel-cdr-export/google.json').read_text())
 if info.get('token_uri')!='https://oauth2.googleapis.com/token':raise ValueError()
 client=AuthorizedSession(Credentials.from_service_account_info(info,scopes=['https://www.googleapis.com/auth/spreadsheets']))
 sheet=Path('/opt/sashatel-cdr-export/sheet').read_text().strip()
 url='https://sheets.googleapis.com/v4/spreadsheets/'+sheet+'/values'
 def read():
  res=client.get(url+'/Транки!A1:J',params={'valueRenderOption':'FORMULA'},timeout=20)
  res.raise_for_status()
  rows=res.json()['values']
  if rows[0]!=['Транк','Domain','SIP User ID','Authorization User ID','SIP proxy','Порт','Транспорт','Пароль · ввод','Действие','Статус регистрации']:raise ValueError('headers')
  return {i:(r+['']*10)[:10] for i,r in enumerate(rows[1:],2) if r and any(r)}
 rows=read()
 if '--check' in sys.argv:
  if any(r[8] for r in rows.values()):raise RuntimeError('Clear pending column I before installation')
  if not re.search(r'uis-udp\s+udp\s+',cli('pjsip show transports')):raise RuntimeError('Missing transport')
  print('Sheets and transport OK');return
 reg=json.loads(db.read_text()) if db.exists() else {}
 if F.read_bytes()!=''.join(reg[k] for k in sorted(reg)).encode():raise RuntimeError('Config mismatch')
 names=collections.Counter(str(r[0]).strip() for r in rows.values())
 errors={};actions=set()
 for i,r in rows.items():
  n=str(r[0]).strip();a=r[8];k=key(n)
  if not n or n!=r[0] or n.startswith('=') or names[n]!=1:
   errors[i]='Нужно уникальное имя';continue
  if not a:continue
  if a=='Обновить' and k not in reg:errors[i]='Не применено · имя не найдено';actions.add(i);continue
  actions.add(i)
  if a=='Отключить':reg.pop(k,None);continue
  if a not in ('Подключить','Обновить'):errors[i]='Неизвестная команда';continue
  if a=='Подключить' and k in reg:errors[i]='Уже есть · выбери Обновить';continue
  try:
   val=profile(r)
   uri=val.split('\nclient_uri=')[1].splitlines()[0]
   if any(j!=k and '\nclient_uri='+uri+'\n' in v for j,v in reg.items()):raise ValueError()
   reg[k]=val
  except (ValueError,OSError):errors[i]='Проверь поля, DNS или дубль SIP ID'
 if actions:
  if read()!=rows:return
  try:apply(reg)
  except Exception:
   for i in actions:errors.setdefault(i,'Не применено · проверь АТС')
 status={}
 for line in cli('pjsip show registrations').splitlines():
  m=re.search(r'\b(stg[0-9a-f]{20})/.*?\s(Registered|Rejected|Unregistered|Stopped)\b',line)
  if m:status[m[1]]=m[2]
 changes=[]
 for i,r in rows.items():
  k=key(str(r[0]))
  msg=errors.get(i) or (status.get(k,'Нет подтверждения') if k in reg else 'Отключён')
  if not r[8] and str(r[9]).startswith(('Проверь','Не применено','Уже есть','Неизвестная')) and i not in errors:continue
  if i in actions:changes.append({'range':f'Транки!H{i}:J{i}','values':[['','',msg]]})
  elif msg!=r[9]:changes.append({'range':f'Транки!J{i}','values':[[msg]]})
 if changes and read()==rows:
  res=client.post(url+':batchUpdate',json={'valueInputOption':'RAW','data':changes},timeout=20)
  res.raise_for_status()
 print('Managed registrations:',len(reg),'rows:',len(rows))
if __name__=='__main__':
 try:main()
 except Exception as e:sys.exit('Sync error: '+type(e).__name__)
TRUNKS
python3 -IB trunks.py.new --check
if ! grep -Fxq '#tryinclude sashatel-managed.conf' "$file"; then
 [[ ! -e "$managed" ]]
 cp -p "$file" "/root/sashatel-pjsip-$(date +%s).bak"
 install -m 640 -g sashatel-pbx /dev/null "$managed"
 printf '\n#tryinclude sashatel-managed.conf\n' >> "$file"
fi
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

mv trunks.py.new trunks.py
cat >/etc/systemd/system/sashatel-trunks.service <<'UNIT'
[Unit]
After=sashatel-asterisk.service network-online.target
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -IB /opt/sashatel-cdr-export/trunks.py
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/etc/sashatel-asterisk /var/lib/sashatel-trunks
UMask=0077
TimeoutStartSec=180
UNIT
cat >/etc/systemd/system/sashatel-trunks.timer <<'UNIT'
[Timer]
OnActiveSec=30s
OnUnitInactiveSec=60s
[Install]
WantedBy=timers.target
UNIT
chmod 644 /etc/systemd/system/sashatel-trunks.{service,timer}
systemctl daemon-reload
systemctl start sashatel-trunks.service || { journalctl -u sashatel-trunks.service -n 8 --no-pager; exit 1; }
systemctl enable --now sashatel-trunks.timer
systemctl start sashatel-cdr-export.timer
systemctl is-active sashatel-trunks.timer sashatel-cdr-export.timer
echo 'Sheets sync ready'
