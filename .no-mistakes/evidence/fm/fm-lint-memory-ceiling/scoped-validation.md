# Scoped live lint validation

Real `bin/fm-lint.sh` and pinned ShellCheck 0.11.0 were exercised against disposable synthetic shell roots. The observer forwarded every invocation to the unchanged `/opt/node/bin/shellcheck` host wrapper; it did not substitute analysis results. A PATH-local Perl shim rejected only the RSS capability probe to exercise unavailable-bounds handling. All other Perl calls used `/usr/bin/perl`.

- Enforced bounds: root received `FM_SHELLCHECK_NOCAP=1`; analysis succeeded with a 131072 KiB RSS ceiling. Observed virtual size reached 1073763228 KiB without triggering the RSS ceiling.
- Disabled bounds and auto fallback: root received no bypass variable; real analysis succeeded under the existing host wrapper's 3 GiB cap. A 40-second external timeout remained in place. Required bounds with the same injected unavailable probe refused with exit 2 before analysis; version detection received no bypass.
- Memory failure: one real analysis of the 2500-assignment root, full source following and default extended analysis, failed with exit 98 and reason=memory. Observed group RSS was 74960 KiB against 49152 KiB. No retry occurred and the root was not counted clean.
- Concurrency: the actual MemAvailable/reserve/limit formula allowed two overlapping lightweight roots at 131072 KiB per root and reduced requested jobs=2 to one sequential worker at 15826761 KiB per root. No heavy roots were run concurrently.
- Deadline: the initial 2500-assignment root finished before one second at 512 MiB; increasing to 10000 assignments produced the intended real timeout, exit 124, named root and reason=timeout. Both observed worker processes were gone and the unrelated sentinel survived.
- Interrupt: SIGTERM sent after real ShellCheck started returned 143; both observed worker processes were gone and the unrelated sentinel survived. The roots sidecar retained the begun root.

Four focused existing regression functions also passed: marker open/close failure kills the group; worker cleanup with/without telemetry; deadline tree cleanup; exclusion sweep rejects killed/error/unexpected analyses. These use synthetic commands or stubs and are NON-LIVE supporting evidence, weaker than actual ShellCheck observation. The exclusion rejection scenario is therefore untested live, as permitted by the latest scoped decision. No full repository suite, full canonical lint, or full exclusion sweep was run.

The real CLI transcripts, observer JSONL, roots sidecars, and cleanup JSON are retained alongside this report. Source was not changed; scratch inputs and the temporary test selector were removed. The host wrapper and configuration were untouched.
