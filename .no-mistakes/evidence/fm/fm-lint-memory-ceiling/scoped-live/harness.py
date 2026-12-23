import os,pathlib,subprocess,time,json,signal
root=pathlib.Path.cwd(); temp=root/'.live-validation'; ev=pathlib.Path('/home/quartermaster/.no-mistakes/evidence/01M9WR93PMAS65P8AT01D4T19D/scoped-live')
(temp/'tools').mkdir(exist_ok=True); (temp/'tmp').mkdir(exist_ok=True); (temp/'lone').mkdir(exist_ok=True)
(temp/'lone/fm-lint.sh').write_bytes((root/'bin/fm-lint.sh').read_bytes())
(temp/'tools/shellcheck').write_text('''#!/bin/bash
printf '%s\\tpid=%s\\tnocap=%s\\t' "$CASE" "$$" "${FM_SHELLCHECK_NOCAP-unset}" >> "$OBSERVE"
printf '%q ' "$@" >> "$OBSERVE"
printf '\\n' >> "$OBSERVE"
exec /opt/node/bin/shellcheck "$@"
'''); (temp/'tools/shellcheck').chmod(0o755)
for name,count in [('small',1500),('second',1500),('slow',25000)]:
 (temp/(name+'.sh')).write_text('#!/bin/bash\n'+''.join('printf "%s\\n" "hello%d"\n'%('%s',i) for i in range(count)))
base=os.environ.copy(); base.pop('FM_SHELLCHECK_NOCAP',None)
base.update(PATH=str(temp/'tools')+':'+base['PATH'],TMPDIR=str(temp/'tmp'),OBSERVE=str(ev/'invocations.log'),FM_LINT_JOBS='1',FM_LINT_REQUIRE_BOUNDS='1',FM_LINT_ROOT_MEMORY_KIB='131072',FM_LINT_ROOT_SECONDS='10',FM_LINT_ROOT_GRACE='1')
results=[]
def run(name,extra={},lone=False,files=['small'],expected=0):
 env=base|extra|{'CASE':name}; log=open(ev/(name+'.log'),'w')
 cmd=['bash',str(temp/'lone/fm-lint.sh' if lone else root/'bin/fm-lint.sh'),'--telemetry',str(ev/(name+'.tsv'))]+[str(temp/(f+'.sh')) for f in files]
 p=subprocess.Popen(cmd,env=env,stdout=log,stderr=subprocess.STDOUT,start_new_session=True); known={p.pid}; start=time.monotonic(); peak=0; observed={}; safety=False
 while p.poll() is None:
  rows={}
  for d in pathlib.Path('/proc').iterdir():
   if not d.name.isdigit(): continue
   try:
    stat=(d/'stat').read_text().rsplit(')',1)[1].split(); status=(d/'status').read_text(); rss=next((int(x.split()[1]) for x in status.splitlines() if x.startswith('VmRSS:')),0)
    rows[int(d.name)]=(int(stat[1]),rss,stat[0])
   except (OSError,ValueError,ProcessLookupError): pass
  for _ in range(8): known.update(pid for pid,(pp,_,_) in rows.items() if pp in known)
  total=sum(rows.get(pid,(0,0,''))[1] for pid in known); peak=max(peak,total)
  for pid in known:
   try:
    exe=os.readlink('/proc/%d/exe'%pid)
    if exe=='/usr/local/bin/shellcheck':
     e=pathlib.Path('/proc/%d/environ'%pid).read_bytes().split(b'\0'); observed[pid]=next((x.decode() for x in e if x.startswith(b'FM_SHELLCHECK_NOCAP=')),'unset')
   except OSError: pass
  if total>524288 or time.monotonic()-start>45:
   safety=True
   for pid in known:
    try: os.kill(pid,signal.SIGKILL)
    except ProcessLookupError: pass
   break
  time.sleep(.025)
 rc=p.wait(); log.close(); time.sleep(.2)
 alive=[]
 for pid in known-{p.pid}:
  try:
   if pathlib.Path('/proc/%d/stat'%pid).read_text().rsplit(')',1)[1].split()[0]!='Z': alive.append(pid)
  except OSError: pass
 result=dict(case=name,rc=rc,peak_tree_rss_kib=peak,real_shellcheck_env=observed,safety_tripped=safety,remaining_processes=alive)
 results.append(result); (ev/'results.json').write_text(json.dumps(results,indent=2)); print(json.dumps(result),flush=True)
 assert not safety and not alive
 if expected is not None: assert rc==expected,(name,rc)
run('enforced')
run('disabled',{'FM_LINT_REQUIRE_BOUNDS':'0'})
run('fallback',{'FM_LINT_REQUIRE_BOUNDS':'auto'},lone=True)
run('refused',{'FM_LINT_REQUIRE_BOUNDS':'1'},lone=True,expected=2)
run('jobs-small',{'FM_LINT_JOBS':'2'},files=['small','second'])
available=int(next(x.split()[1] for x in pathlib.Path('/proc/meminfo').read_text().splitlines() if x.startswith('MemAvailable:')))
run('jobs-large',{'FM_LINT_JOBS':'2','FM_LINT_ROOT_MEMORY_KIB':str(available*2//3)},files=['small','second'])
run('memory',{'FM_LINT_ROOT_MEMORY_KIB':'20000'},files=['slow'],expected=None)
sentinel=subprocess.Popen(['sleep','120'])
try:
 run('timeout',{'FM_LINT_ROOT_SECONDS':'1','FM_LINT_ROOT_MEMORY_KIB':'262144'},files=['slow'],expected=None)
 assert sentinel.poll() is None
 (ev/'sentinel.txt').write_text('Unrelated sentinel survived timeout and worker-tree cleanup.\n')
finally: sentinel.terminate();sentinel.wait()
