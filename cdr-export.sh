#!/bin/bash
set -Eeuo pipefail
umask 077
[[ $EUID == 0 && ${1:-} =~ ^[A-Za-z0-9_-]{20,100}$ ]]
systemctl is-active --quiet sashatel-asterisk
user=sashatel-pbx
id "$user"
root=/opt/sashatel-cdr-export
state=/var/lib/sashatel-cdr-export
install -d -m 755 "$root"
install -d -o "$user" -m 700 "$state"
if [[ -f $root/sheet && $(cat "$root/sheet") != "$1" ]]; then echo 'Sheet mismatch'; exit 1; fi
echo "$1" > "$root/sheet"
chmod 644 "$root/sheet"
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
 res=client.get(url+'A1:L1000',timeout=15)
 if not res.ok: raise RuntimeError('Sheets read '+str(res.status_code))
 data=res.json()['values']
 if data[0][:2]!=['ID попытки','Начало · МСК']: raise RuntimeError('Header mismatch')
 rows=[json.loads(r[0]) for r in db.execute('select payload from calls order by rowid limit 999')]
 n=len(data)-1
 if n>len(rows) or any(not v or str(v[0])!=rows[i][0] for i,v in enumerate(data[1:])): raise RuntimeError('Existing data conflict')
 if n<len(rows):
  res=client.put(url+f'A{n+2}:L{len(rows)+1}',params={'valueInputOption':'RAW'},json={'values':rows[n:]},timeout=25)
  if not res.ok: raise RuntimeError('Sheets write '+str(res.status_code))
 print('Sheets exported',len(rows)-n)
 if len(rows)==999: print('Sheet pilot limit reached')
if __name__=='__main__':
 db=sqlite3.connect(base/'stats.sqlite')
 collect(db)
 push(db)
PY
python3 -B -c 'import sqlite3,sys;compile(open(sys.argv[1]).read(),"export","exec")' "$root/export.py.new"
chmod 644 "$root/export.py.new"
mv "$root/export.py.new" "$root/export.py"
cat >/etc/systemd/system/sashatel-cdr-export.service <<'UNIT'
[Service]
Type=oneshot
User=sashatel-pbx
ExecStart=/usr/bin/python3 -B /opt/sashatel-cdr-export/export.py
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/sashatel-cdr-export
InaccessiblePaths=-/etc/sashatel-asterisk -/run/sashatel-asterisk -/opt/lola
UMask=0077
UNIT
cat >/etc/systemd/system/sashatel-cdr-export.timer <<'UNIT'
[Timer]
OnActiveSec=60s
OnUnitInactiveSec=60s
[Install]
WantedBy=timers.target
UNIT
chmod 644 /etc/systemd/system/sashatel-cdr-export.{service,timer}
if ! python3 -c 'from google.auth.transport.requests import AuthorizedSession' 2>/dev/null; then
 (umask 022; export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l; apt-get update -qq && apt-get install -y --no-install-recommends python3-google-auth python3-requests python3-cryptography) || echo 'Google dependencies pending'
fi
systemctl daemon-reload
systemctl start sashatel-cdr-export.service || { journalctl -u sashatel-cdr-export.service -n 12 --no-pager; exit 1; }
systemctl enable --now sashatel-cdr-export.timer
journalctl -u sashatel-cdr-export.service -n 7 --no-pager
systemctl is-active sashatel-cdr-export.timer
echo "CDR collector installed. Asterisk unchanged."
