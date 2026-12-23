exec(open('.live-lint-check/drive.py').read().split("run('bounded')")[0])
import signal
sentinel=subprocess.Popen(['sleep','60'])
def alive(pid):
 try: return pathlib.Path('/proc/%s/stat'%pid).read_text().split(') ')[1][0]!='Z'
 except FileNotFoundError: return False
def inspect(name):
 records=[json.loads(l) for l in (ev/(name+'.observer.jsonl')).read_text().splitlines()]
 pids=[r for r in records if r['event']=='pid']
 state={'processes':[{**r,'observer_alive':alive(r['observer']),'shellcheck_alive':alive(r['shellcheck'])} for r in pids], 'unrelated_sentinel_alive':sentinel.poll() is None}
 (ev/(name+'.cleanup.json')).write_text(json.dumps(state,indent=2)); print(name,state,flush=True)
run('deadline-live',{'FM_LINT_ROOT_SECONDS':'1','FM_LINT_ROOT_MEMORY_KIB':'524288'},['growth.sh'])
inspect('deadline-live')
name='interrupt-live';env=base.copy();env.update(FM_LINT_ROOT_MEMORY_KIB='131072',OBS_LOG=str(ev/(name+'.observer.jsonl')))
pathlib.Path(env['OBS_LOG']).write_text('')
cmd=['bash','bin/fm-lint.sh','--telemetry',str(ev/(name+'.tsv')),str(scratch/'growth.sh')]
f=open(ev/(name+'.log'),'w');f.write('$ '+' '.join(cmd)+'\n');f.flush();p=subprocess.Popen(cmd,env=env,stdout=f,stderr=subprocess.STDOUT)
start=time.time(); observed=False
while time.time()-start<15 and p.poll() is None:
 lines=pathlib.Path(env['OBS_LOG']).read_text().splitlines()
 rec=[json.loads(l) for l in lines]
 if len([r for r in rec if r['event']=='pid'])>=2:
  observed=True;p.send_signal(signal.SIGTERM);break
 time.sleep(.005)
rc=p.wait(timeout=15);time.sleep(.2);f.write('observed_active_shellcheck='+str(observed)+'\nexit='+str(rc)+'\n');f.close();inspect(name)
sentinel.terminate();sentinel.wait()
