import os, pathlib, subprocess, json, time
root=pathlib.Path.cwd(); scratch=root/'.live-lint-check'; ev=pathlib.Path('/home/quartermaster/.no-mistakes/evidence/01M9WR93PMAS65P8AT01D4T19D')
bin=scratch/'bin'; bin.mkdir(exist_ok=True)
(bin/'shellcheck').write_text('''#!/usr/bin/python3
import os,sys,json,subprocess,time
args=sys.argv[1:]
with open(os.environ['OBS_LOG'],'a') as f: f.write(json.dumps({'event':'invoke','nocap':os.environ.get('FM_SHELLCHECK_NOCAP'),'args':args,'time':time.time()})+'\\n')
p=subprocess.Popen(['/opt/node/bin/shellcheck']+args)
with open(os.environ['OBS_LOG'],'a') as f: f.write(json.dumps({'event':'pid','observer':os.getpid(),'shellcheck':p.pid})+'\\n')
peakrss=peakvm=0
while p.poll() is None:
 try:
  d=dict(line.split(':',1) for line in open('/proc/%s/status'%p.pid) if ':' in line)
  peakrss=max(peakrss,int(d.get('VmRSS','0').split()[0])); peakvm=max(peakvm,int(d.get('VmSize','0').split()[0]))
 except (OSError,ValueError): pass
 time.sleep(.005)
with open(os.environ['OBS_LOG'],'a') as f: f.write(json.dumps({'event':'exit','rc':p.returncode,'peak_rss':peakrss,'peak_vm':peakvm,'time':time.time()})+'\\n')
sys.exit(p.returncode if p.returncode>=0 else 128-p.returncode)
'''); (bin/'shellcheck').chmod(0o755)
(bin/'perl').write_text('''#!/bin/bash
if [ "${FAIL_RSS_PROBE:-}" = 1 ] && [ "${1:-}" = - ] && [ "${2:-}" = 1 ]; then exit 97; fi
exec /usr/bin/perl "$@"
'''); (bin/'perl').chmod(0o755)
for name in ['clean','second']:
 (scratch/(name+'.sh')).write_text('#!/bin/bash\nprintf "%s\\n" ok\n')
(scratch/'growth.sh').write_text('#!/bin/bash\nx=initial\n'+''.join('x="${x}value%d"\n'%i for i in range(2500))+'printf "%s\\n" "$x"\n')
base=os.environ.copy()
for k in list(base):
 if k.startswith('FM_LINT_') or k=='FM_SHELLCHECK_NOCAP': base.pop(k)
base.update(PATH=str(bin)+':'+base['PATH'],FM_LINT_REQUIRE_BOUNDS='1',FM_LINT_JOBS='1',FM_LINT_ROOT_MEMORY_KIB='131072',FM_LINT_ROOT_SECONDS='8',FM_LINT_ROOT_GRACE='1',TMPDIR=str(scratch))
results=[]
def run(name,extra={},roots=['clean.sh'],jobs='1'):
 env=base.copy();env.update(extra);env['OBS_LOG']=str(ev/(name+'.observer.jsonl'))
 pathlib.Path(env['OBS_LOG']).write_text('')
 cmd=['timeout','--kill-after=3','40','bash','bin/fm-lint.sh','--jobs',jobs,'--telemetry',str(ev/(name+'.tsv'))]+[str(scratch/r) for r in roots]
 t=time.time(); p=subprocess.run(cmd,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
 (ev/(name+'.log')).write_text('$ '+ ' '.join(cmd)+'\nENV '+json.dumps(extra)+'\n'+p.stdout+'\nexit='+str(p.returncode)+'\n')
 row={'name':name,'rc':p.returncode,'elapsed':round(time.time()-t,2)}; results.append(row); print(json.dumps(row),flush=True)
 return p
run('bounded')
run('disabled',{'FM_LINT_REQUIRE_BOUNDS':'0'})
run('fallback',{'FM_LINT_REQUIRE_BOUNDS':'auto','FAIL_RSS_PROBE':'1'})
run('refused',{'FM_LINT_REQUIRE_BOUNDS':'1','FAIL_RSS_PROBE':'1'})
run('memory',{'FM_LINT_ROOT_MEMORY_KIB':'49152'},['growth.sh'])
run('small-budget',{},['clean.sh','second.sh'],'2')
avail=int(next(l.split()[1] for l in open('/proc/meminfo') if l.startswith('MemAvailable:')))
run('large-budget',{'FM_LINT_ROOT_MEMORY_KIB':str(int((avail-2097152)*.75))},['clean.sh','second.sh'],'2')
run('deadline',{'FM_LINT_ROOT_SECONDS':'1','FM_LINT_ROOT_MEMORY_KIB':'131072'},['growth.sh'])
(ev/'live-results.json').write_text(json.dumps(results,indent=2)+'\n')
