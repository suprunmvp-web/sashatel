import os,hashlib,fcntl,tempfile,subprocess
from pathlib import Path
functions=r'''
def requested(row,allrows):
 v=str(row[11]).strip().removeprefix('+')
 if not v:return ''
 if not re.fullmatch('79[0-9]{9}',v):raise RuntimeError('Проверь формат АОН')
 approved=[r[13] for r in allrows.values() if str(r[12]).strip().removeprefix('+')==v]
 if len(approved)!=1 or approved[0] is not True:raise RuntimeError('Проверь разрешение Билайна и дубли в M:N')
 return v
def pai_line(value):
 if not value:return ''
 if not re.fullmatch('79[0-9]{9}',value):raise ValueError()
 return ' same => n,Set(PJSIP_HEADER(add,P-Asserted-Identity)=<sip:+'+value+'@ip.beeline.ru>)\n'
'''
def build(src):
 def edit(a,b):
  nonlocal src
  if src.count(a)!=1:raise ValueError(a)
  src=src.replace(a,b)
 edit('Тестирование!A:K','Тестирование!A:N')
 edit(" return {i:(a+['']*11)[:11]", """ if v[0][11:14]!=['Запрос АОН · тест','Номера Билайна','Выбор разрешён']:raise RuntimeError('Проверь L:N')
 return {i:(a+['']*14)[:14]""")
 edit(' current=read()',""" request=requested(row,snapshot)
 if request and 'Syntax' not in cli('core show function PJSIP_HEADER'):raise RuntimeError('PJSIP_HEADER недоступен')
 current=read()""")
 edit(' if current[:2]', ' if current[11]!=row[11] or current[:2]')
 edit(' same => n,Set(DB(sttest/{tag}cid)', '{pai_line(request)} same => n,Set(DB(sttest/{tag}cid)')
 edit('  now=read()',"""  final=rows()
  hits=[r for r in final.values() if r[8]==tag]
  if len(hits)!=1 or requested(hits[0],final)!=request:raise RuntimeError('Изменился запрос АОН')
  now=hits[0]""")
 edit('    try:record(vals)',"""    vals[-1]+=' | Запрос PAI: '+(request or 'нет')+' | Фактический АОН не подтверждён'
    try:record(vals)""")
 edit("['Нет результата dialplan за 35 с']","['Нет результата dialplan за 35 с | Запрос PAI: '+(request or 'нет')]")
 out=functions+src
 compile(out,'worker','exec')
 return out
def main():
 os.umask(0o077)
 locks=[open('/run/'+x+'.lock','a') for x in ('sashatel-test-setup','st-phone-test')]
 for f in locks:fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
 p=Path('/opt/sashatel-cdr-export/phone-test.py')
 old=p.read_bytes()
 if hashlib.sha256(old).hexdigest()!='481f4450830cbb83ce7ef43526b2e8b39bbb36d72b3a6466d3428939a04d3d5b':raise SystemExit('Worker changed or already installed')
 new=build(old.decode())
 with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as t:
  t.write(new.encode())
 try:
  locks[1].close()
  subprocess.run(['/usr/bin/python3','-IB',t.name,'--setup'],check=True)
  locks[1]=open('/run/st-phone-test.lock','a')
  fcntl.flock(locks[1],fcntl.LOCK_EX|fcntl.LOCK_NB)
  if p.read_bytes()!=old:raise SystemExit('Worker changed')
  with tempfile.NamedTemporaryFile(dir='/root',prefix='before-pai-',delete=False) as b:
   b.write(old)
   print('Backup',b.name)
  os.replace(t.name,p)
 finally:Path(t.name).unlink(missing_ok=True)
 print('READY: PAI test L / pool M:N')
if __name__=='__main__':main()
