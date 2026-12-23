import os, pathlib, subprocess, time, json
root=pathlib.Path.cwd()
evidence=pathlib.Path('/home/quartermaster/.no-mistakes/evidence/01M9WR93PMAS65P8AT01D4T19D')
results=[]
for mode in ['resident', 'virtual', 'marker-open', 'marker-close', 'deadline']:
    rss=root/'.test-tmp'/f'{mode}.rss'
    pids=root/'.test-tmp'/f'{mode}.pids'
    marker=pathlib.Path(str(rss)+'.memory')
    if mode=='marker-open': marker.mkdir()
    if mode=='marker-close': marker.symlink_to('/dev/full')
    payload='''import os,sys,time,mmap
child=os.fork()
if child==0:
 time.sleep(20)
 sys.exit(0)
open(sys.argv[1],'w').write(str(os.getpid())+'\\n'+str(child)+'\\n')
'''
    if mode=='virtual': payload+='a=mmap.mmap(-1, 2*1024**3)\ntime.sleep(.4)\nos.kill(child,9)\nos.waitpid(child,0)\n'
    elif mode=='deadline': payload+='time.sleep(20)\n'
    else: payload+='a=bytearray(96*1024**2)\ntime.sleep(20)\n'
    cmd=['bash','-c','. bin/fm-timeout-lib.sh; FM_LINT_INTERNAL=1 fm_exec_timed "$@"','guard', '2' if mode=='deadline' else '5','1','bash','bin/fm-lint.sh','--internal-root',str(rss),'65536','python3','-c',payload,str(pids)]
    started=time.monotonic()
    proc=subprocess.run(cmd,capture_output=True,text=True,timeout=12)
    survivors=[]
    for pid in pids.read_text().splitlines():
        status=pathlib.Path('/proc')/pid/'status'
        if status.exists() and 'State:\tZ' not in status.read_text(): survivors.append(pid)
    marker_text=marker.read_text() if mode=='resident' and marker.exists() else None
    result=dict(scenario=mode,exit=proc.returncode,elapsed=round(time.monotonic()-started,2),survivors=survivors,memory_marker=marker_text,stdout=proc.stdout,stderr=proc.stderr)
    print(json.dumps(result),flush=True)
    results.append(result)
    assert not survivors, result
    assert proc.returncode==({'virtual':0,'deadline':124}.get(mode,137)),result
    if mode=='resident': assert int(marker_text.strip().split('=')[1])>65536
(evidence/'guard-live.json').write_text(json.dumps(results,indent=2)+'\n')
