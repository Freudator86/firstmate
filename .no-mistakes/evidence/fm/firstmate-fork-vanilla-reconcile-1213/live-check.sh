#!/usr/bin/env bash
set -euo pipefail
umask 077
ROOT=$PWD
E=/home/quartermaster/.no-mistakes/evidence/01M9RCNYPF5SM3TF113TAJ3P4K
D=$(mktemp -d "$ROOT/.test-phase-tmp/live.XXXXXX")
trap 'rm -rf "$D"' EXIT
export TMPDIR="$D"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_HOME="$D/home" FM_PROCEVENT_CLAIM_ROOT="$D/claims"
mkdir -p "$FM_HOME"/{state,config,data} "$D/remote/state" "$D/store-a" "$D/store-b"
. "$ROOT/bin/fm-task-inbox-lib.sh"
S="$FM_HOME/state"
msg=$'retain exact body\n\n'
p=$(fm_task_inbox_write_idempotent "$S" steer "$msg")
cat "$p"
mv "$p" "$S/steer.inbox/handled/"
q=$(fm_task_inbox_write_idempotent "$S" steer "$msg")
[ "$q" = "$S/steer.inbox/handled/${p##*/}" ]
printf 'Handled retry resolves to existing record: %s\n' "${q##*/}"
python3 - "$S/steer.inbox/handled" <<'PY'
import sys,pathlib
p=pathlib.Path(sys.argv[1])
for i in range(1000,6000):
 (p/f'{i}.msg').write_text('schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nhistorical '+str(i))
PY
strace -f -yy -e trace=openat,getdents64 -o "$E/inbox-syscalls.log" bash -c '. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_write_idempotent "$2" steer "fresh steer after archive growth"' _ "$ROOT" "$S" > "$D/new-record"
cat "$(cat "$D/new-record")"
if grep -E 'getdents64\([^<]*<[^>]*steer.inbox/handled' "$E/inbox-syscalls.log"; then exit 1; fi
if grep -E 'openat\(.*handled/[1-5][0-9]{3}\.msg' "$E/inbox-syscalls.log"; then exit 1; fi
printf 'Fresh enqueue succeeded with 5000 unrelated archived records; syscall trace shows no archive enumeration or historical-body opens.\n'
# Consume actual reader output locally, with no SSH or reply implementation substitute.
printf '%s\n' "- ios - isolated reply (host: unused.invalid; root: $ROOT; home: $D/remote; scope: test; projects: alpha; added 2026-08-02)" > "$FM_HOME/data/secondmates.md"
printf 'done: historical reply\n' > "$D/remote/state/parent-replies.status"
empty=$(sha256sum /dev/null | cut -d' ' -f1)
FM_HOME="$D/remote" bin/fm-remote-delta-read.sh state/parent-replies.status 0 "$empty" 1 > "$D/old"
bin/fm-procevent-remote-reply.sh ingest ios "$D/old"
mkdir -p "$S/procevent-inbox"
printf 'remote-reply\n' > "$S/procevent-inbox/remote-reply-ios.1.adapter"
printf 'result_sha256=%s\n' "$(sha256sum "$D/old" | cut -d' ' -f1)" > "$S/remote-replies/ios.1.ingested"
printf 'done: pending reply after re-registration\n' >> "$D/remote/state/parent-replies.status"
offset=$(sed -n 's/^offset=//p' "$S/remote-replies/ios.cursor")
hash=$(sed -n 's/^prefix_sha256=//p' "$S/remote-replies/ios.cursor")
FM_HOME="$D/remote" bin/fm-remote-delta-read.sh state/parent-replies.status "$offset" "$hash" 1 > "$D/new"
cp "$D/new" "$S/procevent-inbox/remote-reply-ios.1.result"
bin/fm-procevent-remote-reply.sh handle ios 1 "$D/new"
bin/fm-procevent-remote-reply.sh handle ios 1 "$D/new"
[ "$(grep -cF 'pending reply after re-registration' "$S/ios.status")" = 1 ]
cp "$S/remote-replies/ios.cursor" "$D/cursor"
if bin/fm-procevent-remote-reply.sh handle ios 1 "$D/old"; then exit 1; fi
cmp "$D/cursor" "$S/remote-replies/ios.cursor"
cat "$S/ios.status"
rm "$S/remote-replies/ios.cursor"
printf 'done: reply after cursor loss\n' >> "$D/remote/state/parent-replies.status"
FM_HOME="$D/remote" bin/fm-remote-delta-read.sh state/parent-replies.status 0 "$empty" 1 > "$D/recapture"
cp "$D/recapture" "$S/procevent-inbox/remote-reply-ios.1.result"
rm -f "$S/procevent-inbox/remote-reply-ios.1.handled"
bin/fm-procevent-remote-reply.sh handle ios 1 "$D/recapture"
[ "$(grep -cF 'pending reply after re-registration' "$S/ios.status")" = 1 ]
[ "$(grep -cF 'reply after cursor loss' "$S/ios.status")" = 1 ]
cat "$S/ios.status"
# Real named-pool wrapper and real CLI probe, using disposable unauthenticated stores.
jq -n --arg a "$D/store-a" --arg b "$D/store-b" '{profiles:[{id:"pool-a",config_dir:$a},{id:"pool-b",config_dir:$b}]}' > "$FM_HOME/config/claude-profiles.json"
for pool in a b; do
ANTHROPIC_API_KEY=ambient-sentinel CLAUDE_CODE_OAUTH_TOKEN=ambient-sentinel bin/fm-claude-auth.sh run --profile "pool-$pool" -- python3 -c 'import os; print("Selected store:", os.environ["CLAUDE_CONFIG_DIR"]); assert "ANTHROPIC_API_KEY" not in os.environ; assert "CLAUDE_CODE_OAUTH_TOKEN" not in os.environ; print("Ambient credentials removed")'
done
rc=0
bin/fm-claude-auth.sh check --profile pool-a > "$D/auth" 2>&1 || rc=$?
cat "$D/auth"
[ "$rc" = 1 ]
grep -q 'auth=unauthenticated:vendor-probe' "$D/auth"
printf 'Disposable unauthenticated pool refused by real Claude auth probe.\n'
printf 'pinned-account\n' > "$FM_HOME/config/claude-account"
rc=0
bin/fm-claude-auth.sh run --profile pool-a -- true > "$D/pin" 2>&1 || rc=$?
cat "$D/pin"
[ "$rc" = 2 ]
printf 'LIVE CHECKS COMPLETE\n'
