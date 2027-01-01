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
def ready():
 if not any(k+'/sip:ip.beeline.ru:5060' in l and ' Registered ' in l for l in cli('pjsip show registrations').splitlines()):raise RuntimeError('Билайн не зарегистрирован')
 if not re.search(r'(?m)^0 active channels',cli('core show channels count')):raise RuntimeError('АТС занята')
def number(value):
 n=str(value).removeprefix('+')
 if not re.fullmatch('79[0-9]{9}',n):raise RuntimeError('Нужен свой номер 79XXXXXXXXX')
 return n
def read():
 r=client.get(url+'/Тестирование!A2:I2',params={'valueRenderOption':'FORMULA'},timeout=12)
 r.raise_for_status()
 return (r.json()['values'][0]+['']*9)[:9]
def write(**fields):
 data=[dict(range='Тестирование!'+col+'2',values=[[val]]) for col,val in fields.items()]
 r=client.post(url+':batchUpdate',json={'valueInputOption':'RAW','data':data},timeout=12)
 r.raise_for_status()
def stamp():return datetime.now(ZoneInfo('Europe/Moscow')).strftime('%d.%m.%Y %H:%M:%S')
def put(p,b):
 st=p.stat()
 with tempfile.NamedTemporaryFile(dir=D,delete=False) as t:
  t.write(b);os.fchown(t.fileno(),st.st_uid,st.st_gid);os.fchmod(t.fileno(),st.st_mode&0o777)
 os.replace(t.name,p)
def run():
 global client,url
 if os.geteuid()!=0:sys.exit('sudo required')
 os.umask(0o077)
 lock=open('/run/st-phone-test.lock','w')
 fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
 info=json.loads(Path('/var/lib/sashatel-cdr-export/google.json').read_text())
 if info.get('token_uri')!='https://oauth2.googleapis.com/token':raise ValueError()
 client=AuthorizedSession(Credentials.from_service_account_info(info,scopes=['https://www.googleapis.com/auth/spreadsheets']))
 url='https://sheets.googleapis.com/v4/spreadsheets/'+(root/'sheet').read_text().strip()+'/values'
 row=read()
 if row[2]:raise RuntimeError('Сначала очистите C2')
 if row[0]!='Билайн':raise RuntimeError('A2 должна быть Билайн')
 ready()
 for mod in ['res_clioriginate.so','func_db.so']:
  if not any(mod in line and 'Running' in line for line in cli('module show like '+mod).splitlines()):raise RuntimeError('Не загружен '+mod)
 if 'PlayTones' not in cli('core show application PlayTones').replace('No such application','') or 'not registered' in cli('core show application PlayTones'):raise RuntimeError('PlayTones unavailable')
 reg=json.loads(Path('/var/lib/sashatel-trunks/registry.json').read_text())[k]
 user=re.search(r'(?m)^client_uri=sip:([a-zA-Z0-9._+-]+)@ip\.beeline\.ru$',reg)[1]
 tag=secrets.token_hex(6)
 write(D='Готов · 15 минут',I=tag)
 print('READY: B2 → C2',flush=True)
 until=time.monotonic()+900
 while time.monotonic()<until:
  time.sleep(5)
  row=read()
  if row[8]!=tag or row[0]!='Билайн':raise RuntimeError('Строка изменена')
  if row[2]!='Позвонить':continue
  n=number(row[1])
  if read()!=row:continue
  write(C='',D='Подготовка',E='',F='',G='',H=stamp())
  break
 else:
  write(D='Время истекло');return
 ready()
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
 plan=f"""
[{ctx}-deny]
exten => s,1,Hangup()
[{ctx}]
exten => {n},1,Dial(PJSIP/{ctx}/sip:{n}@ip.beeline.ru:5060,20,gi)
 same => n,Hangup()
exten => h,1,Set(DB(sttest/{tag})=${{DIALSTATUS}}|${{ANSWEREDTIME}}|${{HANGUPCAUSE}})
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
  cli(f'channel originate Local/{n}@{ctx}/n extension s@{ctx}-tone')
  for _ in range(35):
   time.sleep(1)
   m=re.search(r'Value: *([A-Z]*)\|([0-9]*)\|([0-9]*)',cli('database get sttest '+tag))
   if m:
    status,sec,cause=m.groups()
    write(D=status or 'Без статуса',F=int(sec) if sec else '',G=cause,H=stamp())
    print('RESULT',status,sec,cause)
    cli('database del sttest '+tag)
    return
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
  if 'client' in globals() and 'url' in globals():
   try:write(D=str(err))
   except Exception:pass
  print(err)
  sys.exit(1)
 except Exception as err:sys.exit('Test stopped: '+type(err).__name__)
