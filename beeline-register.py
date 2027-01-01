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
def main():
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
 user=input('SIP User ID (without @domain): ').strip()
 pw=getpass.getpass('Beeline SIP password: ')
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
if __name__=='__main__':main()
