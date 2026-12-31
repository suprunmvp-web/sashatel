#!/bin/bash
set -eu
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
cat >preflight.sh <<'END_FILE'
[[  $EUID == 0 && $1 =~ ^[a-zA-Z0-9_-]{20,100}$ && $(. /etc/os-release; echo "$VERSION_ID") == 24.04 ]]
df -h /; free -h
if [[ ! -f /etc/sashatel-pilot/managed ]]; then
 if command -v asterisk || [[ -e /etc/asterisk || -e /usr/local/etc/asterisk ]] || pgrep -x asterisk || ss -Hlun | grep -Eq ':(5060|5061) '; then
 echo 'Есть другая АТС или занят SIP-порт. Установка остановлена.'; exit 1
 fi
fi
END_FILE
cat >setup.sh <<'END_FILE'
#!/bin/bash
set -Eeuo pipefail
trap 'echo "Ошибка: ${BASH_SOURCE[0]} строка $LINENO"; exit 1' ERR
umask 022
source preflight.sh
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y python3-google-auth python3-jwt python3-cryptography python3-requests
install -d -m 750 /etc/sashatel-pilot
printf '%s\n' "$1" >/etc/sashatel-pilot/sheet
source pbx.sh
install -d -m 755 /opt/sashatel-pilot
install -m 755 sync.py trunk.py /opt/sashatel-pilot/
install -d -m 700 -o asterisk /var/lib/sashatel-pilot
if [[ -f google.json ]]; then
 install -m 640 -g asterisk google.json /etc/sashatel-pilot/google.json
 rm -f google.json
fi
chgrp asterisk /etc/sashatel-pilot
cat >/etc/systemd/system/sashatel-sync.service <<'UNIT'
[Service]
Type=oneshot
User=asterisk
UMask=0077
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/var/lib/sashatel-pilot
ExecStart=/usr/bin/python3 /opt/sashatel-pilot/sync.py
UNIT
cat >/etc/systemd/system/sashatel-sync.timer <<'UNIT'
[Timer]
OnBootSec=1min
OnUnitInactiveSec=60s
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now sashatel-sync.timer
systemctl start sashatel-sync.service || { journalctl -u sashatel-sync -n 8 --no-pager; exit 1; }
journalctl -u sashatel-sync -n 5 --no-pager
echo 'АТС изолирована. Внешние вызовы отключены.'
END_FILE
cat >pbx.sh <<'END_FILE'
if [[ ! -f /etc/sashatel-pilot/managed ]]; then
 systemctl mask asterisk.service
 touch /etc/sashatel-pilot/managed
fi
install -d /etc/systemd/system/asterisk.service.d
printf '[Service]\nPrivateNetwork=yes\n' > /etc/systemd/system/asterisk.service.d/pilot.conf
apt-get install -y asterisk
if [[ ! -f /etc/sashatel-pilot/configured ]]; then
 cp -an /etc/asterisk /etc/sashatel-pilot/defaults
 cat >/etc/asterisk/pjsip.conf <<'CONF'
[pilot-udp]
type=transport
protocol=udp
bind=127.0.0.1:5060
#tryinclude pilot-trunk.conf
CONF
printf '[general]\nstatic=yes\n[default]\nexten => _X!,1,Hangup()\n' >/etc/asterisk/extensions.conf
printf '[general]\nenable=yes\nunanswered=yes\ncongestion=yes\n' >/etc/asterisk/cdr.conf
cat >/etc/asterisk/cdr_custom.conf <<'CONF'
[mappings]
pilot.csv => ${CSV_QUOTE(${CDR(uniqueid)})},${CSV_QUOTE(${CDR(start,u)})},${CSV_QUOTE(${CDR(accountcode)})},${CSV_QUOTE(${CDR(src)})},${CSV_QUOTE(${CDR(dst)})},${CSV_QUOTE(${CDR(disposition)})},${CDR(duration)},${CDR(billsec)}
CONF
chown root:asterisk /etc/asterisk/{pjsip,extensions,cdr,cdr_custom}.conf
chmod 640 /etc/asterisk/{pjsip,extensions,cdr,cdr_custom}.conf
install -d -o asterisk -g asterisk /var/log/asterisk/cdr-custom
touch /etc/sashatel-pilot/configured
fi
systemctl unmask asterisk.service
systemctl daemon-reload
systemctl enable --now asterisk
for i in {1..20}; do asterisk -rx 'core show version' && break; sleep 1; done
asterisk -rx 'pjsip show transports' | grep pilot-udp
asterisk -rx 'module show like cdr_custom.so' | grep Running
END_FILE
cat >sync.py <<'END_FILE'
import sqlite3,csv,json,datetime,hmac,secrets,os
from pathlib import Path
base=Path('/var/lib/sashatel-pilot')
key=Path('/etc/sashatel-pilot/google.json')
log=Path('/var/log/asterisk/cdr-custom/pilot.csv')
url='https://sheets.googleapis.com/v4/spreadsheets/'+Path('/etc/sashatel-pilot/sheet').read_text().strip()+'/values/'
def ingest(db,source):
 db.execute('create table if not exists calls(id text primary key, data text)')
 db.execute('create table if not exists salt(k blob)')
 if not db.execute('select k from salt').fetchone():
  db.execute('insert into salt values(?)',(secrets.token_bytes(32),))
 salt=db.execute('select k from salt').fetchone()[0]
 for r in csv.reader(source):
  if len(r)!=8 or not r[0] or not r[7].isdigit(): continue
  uid,start,trunk,src,dst,status,seconds,bill=r
  if not dst or not start or not seconds.isdigit(): continue
  try: stamp=float(start)/86400+25569+3/24
  except ValueError: continue
  dest=hmac.digest(salt,dst.encode(),'sha256').hex()[:24]
  outcome={'ANSWERED':'Не распознано','NO ANSWER':'Недозвон','BUSY':'Недозвон','FAILED':'Ошибка'}.get(status,'Не распознано')
  record=[uid,stamp,trunk,src,dest,outcome,int(seconds),int(bill),'','',status,'']
  db.execute('insert or ignore into calls values(?,?)',(uid,json.dumps(record)))
 db.commit()
def sync(db):
 rows=[json.loads(r[0]) for r in db.execute('select data from calls order by rowid')]
 print('Локальных CDR:',len(rows),flush=True)
 if not key.exists(): print('Google Sheets: ожидается ключ сервисного аккаунта'); return
 from google.oauth2.service_account import Credentials
 from google.auth.transport.requests import AuthorizedSession
 client=AuthorizedSession(Credentials.from_service_account_file(str(key),scopes=['https://www.googleapis.com/auth/spreadsheets']))
 resp=client.get(url+'Звонки!A1:L1000',timeout=15)
 resp.raise_for_status()
 values=resp.json()['values']
 if values[0][0]!='ID попытки' or len(rows)>999: raise RuntimeError('Проверьте заголовок и лимит 999 записей')
 used=values[1:]
 if len(used)>len(rows) or any(not r or str(r[0])!=rows[i][0] for i,r in enumerate(used)): raise RuntimeError('Конфликт строк. Запись отменена')
 if len(rows)>len(used):
  resp=client.put(url+f'Звонки!A{len(used)+2}:L{len(rows)+1}',params={'valueInputOption':'RAW'},json={'values':rows[len(used):]},timeout=20)
  resp.raise_for_status()
 print('Google Sheets: чтение успешно, новых строк:',len(rows)-len(used))
if __name__=='__main__':
 db=sqlite3.connect(base/'calls.db')
 with open(log if log.exists() else os.devnull) as stream: ingest(db,stream)
 sync(db)
END_FILE
cat >trunk.py <<'END_FILE'
import re,getpass,os,grp,tempfile,subprocess
from pathlib import Path
assert os.geteuid()==0
path=Path('/etc/asterisk/pilot-trunk.conf')
if path.exists(): raise SystemExit('Транк уже задан, перезапись отменена')
host=input('SIP host: ').strip()
port=int(input('UDP port [5060]: ') or 5060)
user=input('SIP login: ').strip()
pwd=getpass.getpass('SIP password: ')
if not (re.fullmatch(r'[a-zA-Z0-9.-]+',host) and 0<port<65536 and re.fullmatch(r'[a-zA-Z0-9._+-]+',user) and re.fullmatch(r'[a-zA-Z0-9.!@#$%^&*()+_=/~-]+',pwd)):
 raise SystemExit('Требуется ручная настройка формата')
with tempfile.NamedTemporaryFile(mode='w',dir=path.parent,delete=False) as f:
 os.fchown(f.fileno(),0,grp.getgrnam('asterisk').gr_gid)
 os.fchmod(f.fileno(),0o640)
 f.write(f"""[pilot-auth]
type=auth
auth_type=userpass
username={user}
password={pwd}
[pilot-aor]
type=aor
contact=sip:{host}:{port}
[pilot]
type=endpoint
transport=pilot-udp
context=default
disallow=all
allow=alaw,ulaw
aors=pilot-aor
outbound_auth=pilot-auth
from_user={user}
direct_media=no
""")
os.link(f.name,path)
os.unlink(f.name)
subprocess.run(['asterisk','-rx','pjsip reload'],check=True)
print('Профиль сохранён без REGISTER. Внешняя сеть отключена.')
END_FILE
bash setup.sh "$@"
