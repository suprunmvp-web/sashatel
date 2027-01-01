#!/bin/bash
set -euo pipefail
umask 077
cd /opt/sashatel-cdr-export
[[ $EUID == 0 ]]
exec 8>/run/sashatel-test-setup.lock
flock -n 8
cat > phone-test.new <<'PY'
#!/usr/bin/python3
import sys,os,time,json,re,fcntl,tempfile,hashlib,secrets,subprocess
from pathlib import Path
from datetime import datetime
from zoneinfo import ZoneInfo
from google.oauth2.service_account import Credentials
from google.auth.transport.requests import AuthorizedSession
D=Path('/etc/sashatel-asterisk')
root=Path('/opt/sashatel-cdr-export')
k='stg'+hashlib.sha256('Билайн'.encode()).hexdigest()[:20]
def cli(cmd):
 return subprocess.check_output(['/opt/sashatel-asterisk/22.12.0/sbin/asterisk','-C',str(D/'asterisk.conf'),'-rx',cmd],text=True,timeout=45)
def readcid(tag,dest,user):
 result=[]
 for field in ('cid','xid','cli','frm'):
  v=cli('database get sttest '+tag+field)
  if 'Value:' not in v:continue
  cli('database del sttest '+tag+field)
  raw=v.split('Value:',1)[1].strip()
  m=re.search(r'(?i)(?:^|sips?:|tel:)\+?([78]\d{10})(?=$|[@;>])',raw)
  if not m:continue
  val='7'+m[1][1:]
  if val==dest or val==user.lstrip('+') or m[1]==user.lstrip('+'):continue
  result.append((field,val))
 return next((v for f,v in result if f=='cid'),'Не определён'),', '.join(f+': '+v for f,v in result if f!='cid') or 'Нет данных'
def details(tag):
 out=[]
 for key in ['ring','prog','dur','ans','tech','ast','uid','linked','chan','call','write','read']:
  v=cli('database get sttest '+tag+key)
  val=''
  if 'Value:' in v:
   val=v.split('Value:',1)[1].splitlines()[0].strip()[:160]
   cli('database del sttest '+tag+key)
  if key in ['ring','prog','dur','ans','ast']:val=int(val) if val.isdigit() else ''
  out.append(val)
 return out
def record(values):
 with (root/'tests.jsonl').open('a') as f:
  f.write(json.dumps(values)+'\n');f.flush();os.fsync(f.fileno())
 r=client.post(url+'/Журнал тестов!A1:W:append',params={'valueInputOption':'RAW','insertDataOption':'INSERT_ROWS'},json={'values':[values]},timeout=12)
 r.raise_for_status()
def ready():
 if not any(k+'/sip:ip.beeline.ru:5060' in l and ' Registered ' in l for l in cli('pjsip show registrations').splitlines()):raise RuntimeError('Билайн не зарегистрирован')
 if not re.search(r'(?m)^0 active channels',cli('core show channels count')):raise RuntimeError('АТС занята')
def number(value):
 n=str(value).removeprefix('+')
 if not re.fullmatch('79[0-9]{9}',n):raise RuntimeError('Нужен свой номер 79XXXXXXXXX')
 return n
active=None
def rows():
 r=client.get(url+'/Тестирование!A:K',params={'valueRenderOption':'FORMULA'},timeout=12)
 r.raise_for_status()
 v=r.json()['values']
 if v[0][:3]!=['Транк','Свой номер · 79XXXXXXXXX','Действие'] or v[0][8]!='ID теста':raise RuntimeError('Проверь заголовки')
 return {i:(a+['']*11)[:11] for i,a in enumerate(v,1) if i>1 and any(a)}
def locate():
 matches=[(i,r) for i,r in rows().items() if active and r[8]==active]
 if len(matches)!=1:raise RuntimeError('Строка удалена или ID продублирован')
 return matches[0]
def read():return locate()[1]
def patch(changes):
 cells=[dict(range='Тестирование!'+col+str(i),values=[[val]]) for i,fields in changes for col,val in fields.items()]
 if not cells:return
 r=client.post(url+':batchUpdate',json={'valueInputOption':'RAW','data':cells},timeout=12)
 r.raise_for_status()
def write(**fields):
 i,r=locate()
 patch([(i,fields)])
def stamp():return datetime.now(ZoneInfo('Europe/Moscow')).strftime('%d.%m.%Y %H:%M:%S')
def put(p,b):
 st=p.stat()
 with tempfile.NamedTemporaryFile(dir=D,delete=False) as t:
  t.write(b);os.fchown(t.fileno(),st.st_uid,st.st_gid);os.fchmod(t.fileno(),st.st_mode&0o777)
 os.replace(t.name,p)
def run():
 global client,url,active
 active=None
 if os.geteuid()!=0:sys.exit('sudo required')
 os.umask(0o077)
 lock=open('/run/st-phone-test.lock','w')
 fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
 info=json.loads(Path('/var/lib/sashatel-cdr-export/google.json').read_text())
 if info.get('token_uri')!='https://oauth2.googleapis.com/token':raise ValueError()
 client=AuthorizedSession(Credentials.from_service_account_info(info,scopes=['https://www.googleapis.com/auth/spreadsheets']))
 url='https://sheets.googleapis.com/v4/spreadsheets/'+(root/'sheet').read_text().strip()+'/values'
 state=root/'test-state.json'
 install='--setup' in sys.argv
 data=json.loads(state.read_text())
 n=number(data['target'])
 now=time.time()
 gap=now-data.get('last',0)
 snapshot=rows()
 pending=[i for i,r in snapshot.items() if r[2]=='Позвонить']
 def save():
  tmp=state.with_suffix('.tmp')
  tmp.write_text(json.dumps(data))
  os.replace(tmp,state)
 data['last']=now
 if install:
  if pending:raise RuntimeError('Очисти команды в колонке C перед установкой')
  save()
  print('READY: all rows, destination locked')
  return
 save()
 if not pending:return
 day=stamp()[:10]
 if data.get('day')!=day:data.update(day=day,count=0)
 reason='Пауза связи · нажми ещё раз' if gap>90 or gap<0 else ('Лимит 8 тестов в сутки' if data['count']>=8 else '')
 if reason:
  if rows()==snapshot:patch([(i,dict(C='',D=reason)) for i in pending])
  return
 if now-data.get('sent',0)<30:return
 idx=pending[0]
 row=snapshot[idx]
 tag=secrets.token_hex(8)
 if rows()!=snapshot:return
 patch([(idx,dict(C='',D='Проверяю',I=tag,F='',G='',H=stamp(),J='',K=''))])
 active=tag
 current=read()
 if current[:2]!=row[:2] or current[2]:raise RuntimeError('Строка изменилась')
 if row[0] and row[0]!='Билайн':raise RuntimeError('Тест доступен только для Билайн')
 if row[1] and number(row[1])!=n:raise RuntimeError('Только свой подтверждённый номер')
 write(A='Билайн',B=n,D='Подготовка')
 ready()
 for mod in ['res_clioriginate.so','func_db.so']:
  if not any(mod in line and 'Running' in line for line in cli('module show like '+mod).splitlines()):raise RuntimeError('Не загружен '+mod)
 if 'PlayTones' not in cli('core show application PlayTones').replace('No such application','') or 'not registered' in cli('core show application PlayTones'):raise RuntimeError('PlayTones unavailable')
 reg=json.loads(Path('/var/lib/sashatel-trunks/registry.json').read_text())[k]
 user=re.search(r'(?m)^client_uri=sip:([a-zA-Z0-9._+-]+)@ip\.beeline\.ru$',reg)[1]
 ctx='sttest'+tag
 endpoint=f"""
[{ctx}]
type=endpoint
transport=uis-udp
context={ctx}-deny
outbound_auth={k}-auth
from_user={user}
from_domain=ip.beeline.ru
disallow=all
allow=alaw,ulaw
direct_media=no
"""
 canread='Syntax' in cli('core show function PJSIP_RESPONSE_HEADER') or 'PJSIP_RESPONSE_HEADER(' in cli('core show function PJSIP_RESPONSE_HEADER')
 opt=f'U({ctx}-response)' if canread else ''
 plan=f"""
[{ctx}-deny]
exten => s,1,Hangup()
[{ctx}]
exten => {n},1,Dial(PJSIP/{ctx}/sip:{n}@ip.beeline.ru:5060,20,gib({ctx}-before^s^1){opt})
 same => n,Hangup()
exten => h,1,Set(DB(sttest/{tag}ring)=${{RINGTIME_MS}})
 same => n,Set(DB(sttest/{tag}prog)=${{PROGRESSTIME_MS}})
 same => n,Set(DB(sttest/{tag}dur)=${{DIALEDTIME_MS}})
 same => n,Set(DB(sttest/{tag}ans)=${{ANSWEREDTIME_MS}})
 same => n,Set(STLEG=${{HANGUPCAUSE_KEYS()}})
 same => n,GotoIf($["${{STLEG}}"=""]?done)
 same => n,Set(DB(sttest/{tag}tech)=${{HANGUPCAUSE(${{STLEG}},tech)}})
 same => n,Set(DB(sttest/{tag}ast)=${{HANGUPCAUSE(${{STLEG}},ast)}})
 same => n(done),Set(DB(sttest/{tag})=${{DIALSTATUS}}|${{ANSWEREDTIME}}|${{HANGUPCAUSE}})
[{ctx}-before]
exten => s,1,Set(DB(sttest/{tag}uid)=${{UNIQUEID}})
 same => n,Set(DB(sttest/{tag}linked)=${{CHANNEL(linkedid)}})
 same => n,Set(DB(sttest/{tag}chan)=${{CHANNEL}})
 same => n,Set(DB(sttest/{tag}call)=${{CHANNEL(pjsip,call-id)}})
 same => n,Set(DB(sttest/{tag}cid)=${{CALLERID(num)}})
 same => n,Return()
[{ctx}-response]
exten => s,1,Set(DB(sttest/{tag}write)=${{CHANNEL(audiowriteformat)}})
 same => n,Set(DB(sttest/{tag}read)=${{CHANNEL(audioreadformat)}})
 same => n,Set(DB(sttest/{tag}xid)=${{PJSIP_RESPONSE_HEADER(read,X-Caller-ID)}})
 same => n,Set(DB(sttest/{tag}cli)=${{PJSIP_RESPONSE_HEADER(read,X-CLI)}})
 same => n,Set(DB(sttest/{tag}frm)=${{PJSIP_RESPONSE_HEADER(read,From)}})
 same => n,Return()
[{ctx}-tone]
exten => s,1,Wait(0.5)
 same => n,PlayTones(800/250,0/300,800/250,0/2000)
 same => n,Wait(2)
 same => n,Hangup()
"""
 changes=[]
 try:
  for name,extra,cmd in [('pjsip.conf',endpoint,'module reload res_pjsip.so'),('extensions.conf',plan,'dialplan reload')]:
   p=D/name
   if p.is_symlink():raise RuntimeError('Symlink')
   old=p.read_bytes()
   if b'[sttest' in old:raise RuntimeError('Найден предыдущий тест')
   new=old+extra.encode()
   put(p,new);changes.append((p,old,new,cmd));cli(cmd)
  if not any('Endpoint:' in line and ctx in line for line in cli('pjsip show endpoint '+ctx).splitlines()) or 'Dial(' not in cli('dialplan show '+ctx):raise RuntimeError('Маршрут не загружен')
  ready()
  now=read()
  if now[0]!='Билайн' or number(now[1])!=n or now[2] or now[8]!=tag:raise RuntimeError('Строка изменена')
  write(D='Вызов',H=stamp())
  data.update(sent=time.time(),count=data['count']+1)
  save()
  started=stamp()
  cli(f'channel originate Local/{n}@{ctx}/n extension s@{ctx}-tone')
  for _ in range(35):
   time.sleep(1)
   m=re.search(r'Value: *([A-Z]*)\|([0-9]*)\|([0-9]*)',cli('database get sttest '+tag))
   if m:
    ended=stamp()
    status,sec,cause=m.groups()
    localcid,returned=readcid(tag,n,user)
    if not canread:returned='Модуль недоступен'
    elif status!='ANSWER':returned='Нет ответа 200'
    vals=[tag,'Билайн',started,ended,status,int(sec) if sec else '',cause,localcid,returned,'']+details(tag)+['Время по серверу. Ответ не подтверждает человека.']
    try:record(vals)
    except Exception:print('History write failed');status+=' · ошибка журнала'
    write(J=localcid,K=returned,D=status or 'Без статуса',F=int(sec) if sec else '',G=cause,H=stamp())
    print('RESULT',status,sec,cause)
    cli('database del sttest '+tag)
    return
  record([tag,'Билайн',started,'','Нет результата']+['']*17+['Нет результата dialplan за 35 с'])
  raise RuntimeError('Нет результата · не повторять автоматически')
 finally:
  for p,old,new,cmd in reversed(changes):
   try:
    if p.read_bytes()==new:
     put(p,old);cli(cmd)
    else:print('Manual cleanup required:',p.name,ctx)
   except Exception:print('Check cleanup:',p.name,ctx)
if __name__=='__main__':
 try:run()
 except RuntimeError as err:
  if active:
   try:write(D=str(err))
   except Exception:pass
  print(err)
  sys.exit(1)
 except Exception as err:sys.exit('Test stopped: '+type(err).__name__)
PY
systemctl stop sashatel-phone-test.timer
trap 'systemctl start sashatel-phone-test.timer' EXIT
while [[ $(systemctl show -p ActiveState --value sashatel-phone-test.service) =~ ^(activating|active)$ ]]; do sleep 1; done
/usr/bin/python3 -IB phone-test.new --setup
if [[ -f phone-test.py ]]; then cp -p phone-test.py "phone-test.bak.$(date +%s)"; fi
mv phone-test.new phone-test.py
cat >/etc/systemd/system/sashatel-phone-test.service <<'UNIT'
[Unit]
After=network-online.target sashatel-asterisk.service
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -IB /opt/sashatel-cdr-export/phone-test.py
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/etc/sashatel-asterisk /opt/sashatel-cdr-export /run
UMask=0077
TimeoutStartSec=240
UNIT
cat >/etc/systemd/system/sashatel-phone-test.timer <<'UNIT'
[Timer]
OnActiveSec=3s
OnUnitInactiveSec=10s
AccuracySec=1s
[Install]
WantedBy=timers.target
UNIT
chmod 644 /etc/systemd/system/sashatel-phone-test.{service,timer}
systemctl daemon-reload
systemctl enable --now sashatel-phone-test.timer
systemctl is-active sashatel-phone-test.timer
echo 'Test timer active'
