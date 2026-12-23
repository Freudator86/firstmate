Scoped live validation of 9f2f00778488d1f4495999a491456b1c390fd4ae

No source defect exposed; no source changes. The previous finding was an evidence gap. Only explicit synthetic roots were tested using real fm-lint and pinned ShellCheck 0.11.0. A logging shim execs the existing host wrapper unchanged; /proc observations confirm the real binary environment. All runs had an independent 512 MiB process-tree RSS / 45-second safety guard. It never fired. Maximum aggregate observed RSS: 192760 KiB. No full lint or repository suite was run.

Observed passes:
- Enforced bounds: real ShellCheck environment FM_SHELLCHECK_NOCAP=1, exit 0.
- Disabled bounds: real ShellCheck environment unset, exit 0; outer safety guard remained active.
- Unenforceable envelope: byte-identical fm-lint copy without its sibling watchdog warned and fell back; real ShellCheck environment unset, exit 0. Outer safety guard remained active. This simulates missing watchdog, not a real non-Linux host.
- Required unenforceable envelope: missing-watchdog setup refused exit 2 before analysis. Version query remained unset.
- Concurrency: 131072 KiB limit admitted two overlapping small analyses; 15308445 KiB limit reduced request 2 to 1 with non-overlapping analyses. Recorded MemAvailable/reserve/limit reproduce both caps (159 and 1). The larger configured cap never displaced the outer 512 MiB safety ceiling.
- Resident failure: slow.sh failed exit 98, reason=memory, product peak RSS 46652 KiB exceeding 20000 KiB limit. One invocation retained --external-sources and default full analysis; no retry or clean verdict.
- Timeout: slow.sh failed exit 124, reason=timeout at 1075 ms for a one-second deadline. No surviving non-zombie descendants; unrelated sentinel survived. Separate interrupt not driven.

Not live-validated: exclusion sweep killed/error injection. The supplied previous focused-execution.trace records test_local_exclusion_sweep_rejects_incomplete_analysis using stubs; this is weaker than observation and is not a live pass here. Prior focused suite and real exclusion-sweep results are supplied in task context and were not regenerated.

results.json records real process environments, exit codes, RSS and cleanup; invocations.log records flags; individual logs and roots telemetry preserve product output. harness.py and verify.py preserve the driver and assertions. All new assertions passed. Temporary fixtures are removed after evidence capture.
