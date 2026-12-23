import json, os, pathlib, subprocess, tempfile, time
root = pathlib.Path.cwd()
evidence = pathlib.Path('/home/quartermaster/.no-mistakes/evidence/01M9WR93PMAS65P8AT01D4T19D')
results = []
with tempfile.TemporaryDirectory(prefix='.rss-validation-', dir=root) as work:
    work = pathlib.Path(work)
    for name in ['virtual-reservation', 'resident-growth', 'marker-open-failure', 'marker-close-failure']:
        rss = work / (name + '.rss')
        pids = work / (name + '.pids')
        marker = pathlib.Path(str(rss) + '.memory')
        if name == 'marker-open-failure': marker.mkdir()
        if name == 'marker-close-failure': marker.symlink_to('/dev/full')
        if name == 'virtual-reservation':
            payload = 'import mmap,time; x=mmap.mmap(-1,1024*1024*1024); print("Reserved 1 GiB without touching pages",flush=True); time.sleep(.5)'
        else:
            payload = '''import os,time,sys
child=os.fork()
with open(sys.argv[1], 'a') as f: f.write(str(os.getpid())+'\\n')
x=bytearray(48*1024*1024)
print('Touched 48 MiB in pid '+str(os.getpid()),flush=True)
time.sleep(10)
'''
        cmd = ['bash', str(root/'bin/fm-lint.sh'), '--internal-root', str(rss), '65536', 'python3', '-c', payload, str(pids)]
        start=time.monotonic()
        p=subprocess.Popen(cmd,env=dict(os.environ,FM_LINT_INTERNAL='1'),start_new_session=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try: out,err=p.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid,9); out,err=p.communicate(); raise AssertionError(name+' guard did not finish in 5s')
        elapsed=time.monotonic()-start
        survivors=[]
        if pids.exists():
            for pid in pids.read_text().splitlines():
                status=pathlib.Path('/proc')/pid/'status'
                try: state=status.read_text()
                except (FileNotFoundError, ProcessLookupError): continue
                if '\nState:\tZ' not in state: survivors.append(pid)
        memory_evidence=marker.read_text() if marker.is_file() and not marker.is_symlink() else None
        result=dict(scenario=name,command=cmd[:5]+cmd[5:7]+['<allocation payload>',str(pids)],exit=p.returncode,seconds=round(elapsed,3),stdout=out,stderr=err,memory_marker=memory_evidence,survivors=survivors)
        assert p.returncode==(0 if name=='virtual-reservation' else -9),result
        assert not survivors,result
        if name=='resident-growth': assert int(memory_evidence.split('=')[1])>65536,result
        results.append(result)
(evidence/'rss-live.json').write_text(json.dumps(results,indent=2)+'\n')
print(json.dumps(results,indent=2))
with tempfile.TemporaryDirectory(prefix='.deadline-validation-',dir=root) as work:
    work=pathlib.Path(work)
    rss=work/'deadline.rss'
    pidfile=work/'pid'
    payload='import os,sys,time; open(sys.argv[1],"w").write(str(os.getpid())); time.sleep(30)'
    cmd=['bash','-c','. "$1/bin/fm-timeout-lib.sh"; FM_LINT_INTERNAL=1 fm_exec_timed 1 1 bash "$1/bin/fm-lint.sh" --internal-root "$2" 65536 python3 -c "$3" "$4"','_',str(root),str(rss),payload,str(pidfile)]
    start=time.monotonic()
    run=subprocess.run(cmd,capture_output=True,text=True,timeout=8)
    elapsed=time.monotonic()-start
    assert run.returncode==124,(run.returncode,run.stderr)
    pid=pidfile.read_text()
    try: state=(pathlib.Path('/proc')/pid/'status').read_text()
    except (FileNotFoundError,ProcessLookupError): state='gone'
    assert state=='gone' or '\nState:\tZ' in state,state
    record=dict(scenario='deadline',exit=run.returncode,seconds=round(elapsed,3),survivors=[],stdout=run.stdout,stderr=run.stderr)
    (evidence/'deadline-live.json').write_text(json.dumps(record,indent=2)+'\n')
    print(json.dumps(record,indent=2))
