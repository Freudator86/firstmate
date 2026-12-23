import json,pathlib
E=pathlib.Path('/home/quartermaster/.no-mistakes/evidence/01M9WR93PMAS65P8AT01D4T19D')
def obs(n):return [json.loads(l) for l in (E/(n+'.observer.jsonl')).read_text().splitlines()]
def roots(n):return [l.split('\t') for l in (E/(n+'.roots.tsv')).read_text().splitlines()]
def meta(n):return {r[1]:r[2] for r in roots(n) if r[0]=='meta'}
def invokes(n):return [r for r in obs(n) if r['event']=='invoke' and r['args']!=['--version']]
assert invokes('bounded')[0]['nocap']=='1'
for n in ['disabled','fallback']:assert invokes(n)[0]['nocap'] is None and meta(n)['bounds_enforced']=='0'
assert not invokes('refused') and all(r['nocap'] is None for r in obs('refused') if r['event']=='invoke')
assert 'exit=2' in (E/'refused.log').read_text()
assert meta('bounded')['bounds_enforced']=='1'
vm=max(r['peak_vm'] for r in obs('bounded') if r['event']=='exit'); assert vm>131072
assert meta('bounded')['result_exit']=='0'
mem=[r for r in roots('memory') if r[0]=='end'];assert len(mem)==1 and mem[0][8]=='98' and mem[0][9]=='memory' and int(mem[0][10])>49152
assert len(invokes('memory'))==1 and invokes('memory')[0]['args'][:2]==['--norc','--external-sources']
assert not any('extended-analysis=false' in a for a in invokes('memory')[0]['args'])
for n,expected in [('small-budget',2),('large-budget',1)]:
 m=meta(n);assert int(m['jobs'])==expected
 assert int(m['memory_jobs_bound'])==(int(m['memory_available_kib'])-int(m['memory_reserve_kib']))//int(m['root_memory_limit_kib'])
 ends=[r for r in roots(n) if r[0]=='end']; intervals=[(int(r[5]),int(r[6])) for r in ends]
 overlap=max(a for a,b in intervals)<min(b for a,b in intervals)
 assert overlap==(expected==2),(n,intervals)
assert any(r[0]=='end' and r[9]=='timeout' for r in roots('deadline-final'))
for n in ['deadline-final','interrupt-live']:
 c=json.loads((E/(n+'.cleanup.json')).read_text());assert c['unrelated_sentinel_alive']
 assert all(not r['observer_alive'] and not r['shellcheck_alive'] for r in c['processes'])
assert 'exit=143' in (E/'interrupt-live.log').read_text()
text=f'''# Scoped live lint validation

Real `bin/fm-lint.sh` and pinned ShellCheck 0.11.0 were exercised against disposable synthetic shell roots. The observer forwarded every invocation to the unchanged `/opt/node/bin/shellcheck` host wrapper; it did not substitute analysis results. A PATH-local Perl shim rejected only the RSS capability probe to exercise unavailable-bounds handling. All other Perl calls used `/usr/bin/perl`.

- Enforced bounds: root received `FM_SHELLCHECK_NOCAP=1`; analysis succeeded with a 131072 KiB RSS ceiling. Observed virtual size reached {vm} KiB without triggering the RSS ceiling.
- Disabled bounds and auto fallback: root received no bypass variable; real analysis succeeded under the existing host wrapper's 3 GiB cap. A 40-second external timeout remained in place. Required bounds with the same injected unavailable probe refused with exit 2 before analysis; version detection received no bypass.
- Memory failure: one real analysis of the 2500-assignment root, full source following and default extended analysis, failed with exit 98 and reason=memory. Observed group RSS was {mem[0][10]} KiB against 49152 KiB. No retry occurred and the root was not counted clean.
- Concurrency: the actual MemAvailable/reserve/limit formula allowed two overlapping lightweight roots at 131072 KiB per root and reduced requested jobs=2 to one sequential worker at 15826761 KiB per root. No heavy roots were run concurrently.
- Deadline: the initial 2500-assignment root finished before one second at 512 MiB; increasing to 10000 assignments produced the intended real timeout, exit 124, named root and reason=timeout. Both observed worker processes were gone and the unrelated sentinel survived.
- Interrupt: SIGTERM sent after real ShellCheck started returned 143; both observed worker processes were gone and the unrelated sentinel survived. The roots sidecar retained the begun root.

Four focused existing regression functions also passed: marker open/close failure kills the group; worker cleanup with/without telemetry; deadline tree cleanup; exclusion sweep rejects killed/error/unexpected analyses. These use synthetic commands or stubs and are NON-LIVE supporting evidence, weaker than actual ShellCheck observation. The exclusion rejection scenario is therefore untested live, as permitted by the latest scoped decision. No full repository suite, full canonical lint, or full exclusion sweep was run.

The real CLI transcripts, observer JSONL, roots sidecars, and cleanup JSON are retained alongside this report. Source was not changed; scratch inputs and the temporary test selector were removed. The host wrapper and configuration were untouched.
'''
(E/'scoped-validation.md').write_text(text)
print(text)
