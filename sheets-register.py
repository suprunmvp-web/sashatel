#!/usr/bin/python3
import os,re,sys,getpass,subprocess,time,tempfile,shutil,ipaddress,socket
from pathlib import Path
from datetime import datetime
import fcntl
def config(user,pw):
 if not re.fullmatch(r'[A-Za-z0-9._+-]{1,80}',user): raise SystemExit('Invalid SIP ID')
 if not re.fullmatch(r'[!-~]{1,200}',pw) or any(c in pw for c in ';\\\r\n') or '${' in pw or '$[' in pw:
  raise SystemExit('Password needs manual escaping. Nothing changed.')
 return f"""[st-beeline-auth]
type=auth
auth_type=userpass
username={user}@ip.beeline.ru
password={pw}

[st-beeline]
type=registration
transport=uis-udp
outbound_auth=st-beeline-auth
server_uri=sip:ip.beeline.ru:5060
client_uri=sip:{user}@ip.beeline.ru
contact_user={user}
expiration=300
retry_interval=60
max_retries=1
auth_rejection_permanent=yes
forbidden_retry_interval=0
"""
def register(user,pw):
 if os.geteuid()!=0 or not sys.stdin.isatty():raise SystemExit('Run with sudo in terminal')
 os.umask(0o077)
 lock=open('/run/st-beeline.lock','w')
 fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
 d=Path('/etc/sashatel-asterisk')
 main=d/'pjsip.conf'
 inc=d/'st-beeline.conf'
 def cli(cmd):
  return subprocess.check_output(['/opt/sashatel-asterisk/22.12.0/sbin/asterisk','-C',str(d/'asterisk.conf'),'-rx',cmd],text=True,timeout=10)
 if not re.search(r'uis-udp\s+udp\s+',cli('pjsip show transports')):raise SystemExit('External transport missing')
 if not re.search(r'(?m)^0 active channels',cli('core show channels count')):raise SystemExit('PBX busy')
 if main.is_symlink() or inc.is_symlink():raise SystemExit('Unexpected symlink')
 old=main.read_text()
 line='#tryinclude st-beeline.conf'
 if inc.exists() or 'st-beeline' in old or 'st-beeline' in cli('pjsip show registrations'):raise SystemExit('Existing profile, no changes')
 ips=socket.getaddrinfo('ip.beeline.ru',5060,socket.AF_INET,socket.SOCK_DGRAM)
 if not ips or not all(ipaddress.ip_address(i[4][0]).is_global for i in ips):raise SystemExit('Check provider DNS')
 text=config(user,pw)
 backup=Path('/root')/datetime.now().strftime('sashatel-before-beeline-%Y%m%d-%H%M%S')
 backup.mkdir(mode=0o700)
 shutil.copy2(main,backup/main.name)
 print('Backup:',backup)
 def put(path,data):
  with tempfile.NamedTemporaryFile(mode='w',dir=d,delete=False) as t:
   t.write(data)
   os.fchown(t.fileno(),0,main.stat().st_gid)
   os.fchmod(t.fileno(),0o640)
  os.replace(t.name,path)
 def reload():
  for mod in ['res_pjsip.so','res_pjsip_outbound_registration.so']:
   out=cli('module reload '+mod)
   if 'reloaded successfully' not in out.lower():raise RuntimeError('Reload failed: '+mod)
 try:
  put(inc,text)
  put(main,old.rstrip()+'\n\n'+line+'\n')
  reload()
  status='Missing'
  for _ in range(25):
   time.sleep(2)
   row=next((x for x in cli('pjsip show registrations').splitlines() if 'st-beeline/' in x),'')
   if row:
    status=row.strip()
    if 'Registered' in row or 'Rejected' in row:break
  print('Beeline:',status)
  if 'Registered' not in status:raise RuntimeError('Registration not confirmed')
 except BaseException:
  put(main,old)
  inc.unlink(missing_ok=True)
  print('Original configuration restored on disk. Checking reload.')
  reload()
  print('Profile still loaded:', 'st-beeline/' in cli('pjsip show registrations'))
  raise
 print('Registration only. No dialplan changes.')
def parse(r):
 if len(r)<9 or r[8]!='Подключить': return
 if not all(isinstance(x,str) for x in r[:5]+r[6:9]):raise ValueError()
 if (r[1],r[3],r[4],str(r[5]),r[6])!=('ip.beeline.ru',r[2]+'@ip.beeline.ru','ip.beeline.ru','5060','UDP'): raise ValueError()
 config(r[2],r[7])
 return r[2],r[7]
def run():
 import json
 from google.oauth2.service_account import Credentials
 from google.auth.transport.requests import AuthorizedSession
 key=Path('/var/lib/sashatel-cdr-export/google.json')
 if key.is_symlink() or not key.is_file():raise ValueError()
 data=json.loads(key.read_text())
 if data['token_uri']!='https://oauth2.googleapis.com/token':raise ValueError()
 sheet=Path('/opt/sashatel-cdr-export/sheet').read_text().strip()
 if not re.fullmatch('[a-zA-Z0-9_-]+',sheet):raise ValueError()
 url='https://sheets.googleapis.com/v4/spreadsheets/'+sheet+'/values/Транки!'
 session=AuthorizedSession(Credentials.from_service_account_info(data,scopes=['https://www.googleapis.com/auth/spreadsheets']))
 def write(span,values):
  session.put(url+span,params={'valueInputOption':'RAW'},json={'values':[values]},timeout=15).raise_for_status()
 def read():
  res=session.get(url+'A2:J2',params={'valueRenderOption':'FORMULA'},timeout=15)
  res.raise_for_status()
  return res.json().get('values',[[]])[0]
 if os.geteuid()!=0 or not sys.stdin.isatty():raise SystemExit('Run with sudo in terminal')
 lock=open('/run/st-sheets-import.lock','w')
 fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
 if Path('/etc/sashatel-asterisk/st-beeline.conf').exists():raise SystemExit('Profile exists')
 print('Ожидаю команду из I2 до 15 минут')
 write('J2',['Готов к импорту · 15 мин'])
 for _ in range(90):
  r=read()
  if len(r)>8 and r[8]=='Подключить':
   if read()!=r:continue
   write('H2:J2',['','','Проверка'])
   try:
    user,pw=parse(r)
   except (ValueError,SystemExit):
    write('J2',['Проверьте поля и формат пароля'])
    raise SystemExit('Invalid row')
   try:register(user,pw)
   except (Exception,SystemExit):
    write('J2',['Регистрация не подтверждена'])
    raise
   write('J2',['Registered · '+datetime.utcnow().strftime('%Y-%m-%d %H:%M UTC')])
   return
  time.sleep(10)
 write('J2',['Время ожидания истекло'])
if __name__=='__main__':
 try:run()
 except Exception as e:raise SystemExit(type(e).__name__+' — импорт не завершён')
