#!/usr/bin/env bash
# Parity guard for firstmate's shell-lint definition.
#
# bin/fm-lint.sh is the single owner invoked by CI
# (.github/workflows/ci.yml) and by the pre-push gate (.no-mistakes.yaml
# commands.lint). CI and the local gate deliberately select different roots;
# bin/fm-lint.sh owns their analysis passes, memory-failure notes, configuration,
# and tool versions.
# Regression origin: with no commands.lint configured, the local no-mistakes
# lint step never ran the deterministic shell lint, so PRs passed local
# validation yet failed CI on info/warning findings such as SC2015, SC1007, and
# SC2034. A second axis was tool-version skew: CI's ShellCheck floated with the
# runner image and still emitted SC2015, which ShellCheck retired in 0.11.0.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$ROOT/bin/fm-timeout-lib.sh"

LINT="$ROOT/bin/fm-lint.sh"
INSTALLER="$ROOT/bin/fm-install-shellcheck.sh"
# The pinned version, read from the single source (the one owner itself).
REQUIRED=$("$LINT" --required-version)

# Official GitHub release asset sha256 values for shellcheck v0.11.0 .tar.xz
# archives (https://github.com/koalaman/shellcheck/releases/tag/v0.11.0). Tests
# compare installer behavior against these published digests, not script source.
SHELLCHECK_SHA_LINUX_X86_64=8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198
SHELLCHECK_SHA_LINUX_AARCH64=12b331c1d2db6b9eb13cfca64306b1b157a86eb69db83023e261eaa7e7c14588
SHELLCHECK_SHA_DARWIN_X86_64=3c89db4edcab7cf1c27bff178882e0f6f27f7afdf54e859fa041fca10febe4c6
SHELLCHECK_SHA_DARWIN_AARCH64=56affdd8de5527894dca6dc3d7e0a99a873b0f004d7aabc30ae407d3f48b0a79

# fm_install_stub_uname <fakebin>: uname -s / uname -m from FM_TEST_UNAME_S/M.
fm_install_stub_uname() {
  local fakebin=$1
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf '%s\n' "${FM_TEST_UNAME_S:-Linux}" ;;
  -m) printf '%s\n' "${FM_TEST_UNAME_M:-x86_64}" ;;
  *) printf '%s\n' "${FM_TEST_UNAME_S:-Linux}" ;;
esac
SH
  chmod +x "$fakebin/uname"
}

# fm_install_stub_curl <fakebin>: log the URL, fail CURL_FAIL_UNTIL times, then
# write an empty file at -o. CURL_COUNT and CURL_URL_LOG are paths the stub
# updates when invoked.
fm_install_stub_curl() {
  local fakebin=$1
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
count=0
[ ! -f "${CURL_COUNT:-}" ] || count=$(cat "$CURL_COUNT")
count=$((count + 1))
[ -z "${CURL_COUNT:-}" ] || printf '%s\n' "$count" > "$CURL_COUNT"
url=
out=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out=$2
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url=$1
      shift
      ;;
  esac
done
[ -z "${CURL_URL_LOG:-}" ] || printf '%s\n' "$url" >> "$CURL_URL_LOG"
fail_until=${CURL_FAIL_UNTIL:-0}
[ "$count" -gt "$fail_until" ] || exit 22
: > "$out"
exit 0
SH
  chmod +x "$fakebin/curl"
}

# fm_install_stub_hasher <fakebin> <name>: sha256sum or shasum stub that prints
# SHA256_STUB_HASH and records the invocation on HASHER_LOG. shasum requires -a 256.
fm_install_stub_hasher() {
  local fakebin=$1 name=$2
  cat > "$fakebin/$name" <<'SH'
#!/usr/bin/env bash
self=${0##*/}
if [ -n "${HASHER_LOG:-}" ]; then
  printf '%s\n' "$self $*" >> "$HASHER_LOG"
fi
file=$1
if [ "$self" = shasum ]; then
  algo=
  file=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -a)
        algo=$2
        shift 2
        ;;
      *)
        file=$1
        shift
        ;;
    esac
  done
  [ "$algo" = 256 ] || exit 1
fi
printf '%s  %s\n' "${SHA256_STUB_HASH:?}" "$file"
SH
  chmod +x "$fakebin/$name"
}

fm_install_stub_tar_shellcheck() {
  local fakebin=$1
  cat > "$fakebin/tar" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-C" ]; then
    mkdir -p "$2/shellcheck-v0.11.0"
    cat > "$2/shellcheck-v0.11.0/shellcheck" <<'EOF'
#!/usr/bin/env bash
printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
EOF
    chmod +x "$2/shellcheck-v0.11.0/shellcheck"
    exit 0
  fi
  shift
done
exit 2
SH
  chmod +x "$fakebin/tar"
}

fm_install_stub_sleep() {
  local fakebin=$1
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/sleep"
}

# True only when the resolved shellcheck is exactly the pinned version, so the
# lint-running tests below match what CI enforces instead of a runner default.
pinned_ready() {
  command -v shellcheck >/dev/null 2>&1 || return 1
  [ "$(shellcheck --version | awk '/^version:/ {print $2; exit}')" = "$REQUIRED" ]
}

test_now_ms_accepts_any_decimal_separator() {
  local helper name lib out
  for name in fm_lint_now_ms fm_timing_now_ms; do
    case "$name" in
      fm_lint_now_ms) lib=$LINT ;;
      *) lib="$ROOT/bin/fm-timing-lib.sh" ;;
    esac
    helper=$(sed -n "/^$name() {\$/,/^}\$/p" "$lib")
    [ -n "$helper" ] || fail "$name not found in $lib"
    # Bash ignores assignments to EPOCHREALTIME until it is unset.
    out=$(bash -c "$helper"'
unset EPOCHREALTIME
for sep in , . "$(printf "\\331\\253")"; do
  EPOCHREALTIME="1796210564${sep}099754" '"$name"'
done') || fail "$name failed on a locale-formatted EPOCHREALTIME"
    [ "$out" = "$(printf '1796210564099\n1796210564099\n1796210564099')" ] \
      || fail "$name misparsed EPOCHREALTIME: $out"
  done
  pass "both millisecond clocks parse dot, comma, and Arabic decimal separators"
}

test_help_reports_the_complete_interface() {
  local help
  help=$("$LINT" --help) || fail "fm-lint.sh --help failed"
  assert_contains "$help" "--telemetry" "fm-lint.sh --help omitted --telemetry"
  assert_contains "$help" "--required-version" "fm-lint.sh --help omitted --required-version"
  assert_contains "$help" "--list-files" "fm-lint.sh --help omitted --list-files"
  assert_contains "$help" "--help" "fm-lint.sh --help omitted --help"
  assert_contains "$help" "--fast" "fm-lint.sh --help omitted --fast"
  assert_contains "$help" "--changed" "fm-lint.sh --help omitted --changed"
  assert_contains "$help" "SC1091" "fm-lint.sh --help omitted the cross-file SC1091 code"
  assert_contains "$help" "SC2034" "fm-lint.sh --help omitted the cross-file SC2034 code"
  assert_contains "$help" "SC2153" "fm-lint.sh --help omitted the cross-file SC2153 code"
  assert_contains "$help" "SC2154" "fm-lint.sh --help omitted the cross-file SC2154 code"
  pass "fm-lint.sh --help reports the complete executable interface"
}

test_list_files_reports_the_shell_inventory() {
  local listed expected
  # CI=true forces the full canonical set regardless of the ambient branch or
  # working-tree diff a local test run happens to have, so this stays a pure
  # inventory check independent of fm-lint.sh's own changed-file mode below.
  # Hidden scripts are outside the documented shell-glob inventory.
  listed=$(CI=true "$LINT" --list-files)
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "fm-lint.sh --list-files did not return the complete shell inventory"
  pass "fm-lint.sh --list-files reports the complete shell inventory"
}

test_canonical_partitions_preserve_full_lint() {
  local tmp fakebin all part selected log flags mode rc option invocation_count root_count
  tmp=$(fm_test_tmproot fm-lint-partitions)
  fakebin="$tmp/bin"
  mkdir -p "$fakebin"
  all=$(CI=true "$LINT" --list-files | LC_ALL=C sort)
  : > "$tmp/union"
  for part in 1of2 2of2; do
    selected=$(CI=false GITHUB_ACTIONS=false "$LINT" --partition "$part" --list-files) \
      || fail "partition $part must select full canonical roots even on a local branch"
    [ -n "$selected" ] || fail "empty lint partition $part"
    printf '%s\n' "$selected" >> "$tmp/union"
    [ "$selected" = "$("$LINT" --partition "$part" --list-files)" ] \
      || fail "partition $part is nondeterministic"
    log="$tmp/$part.roots"
    flags="$tmp/$part.flags"
    mode="$tmp/$part.mode"
    fm_lint_stub_shellcheck "$fakebin" "$log"
    PATH="$fakebin:$PATH" FM_TEST_FLAG_LOG="$flags" FM_TEST_MODE_LOG="$mode" \
      "$LINT" --partition "$part" > "$tmp/$part.out" 2>&1 \
      || fail "canonical partition $part failed: $(cat "$tmp/$part.out")"
    [ "$(LC_ALL=C sort "$log")" = "$(printf '%s\n' "$selected" | LC_ALL=C sort)" ] \
      || fail "partition $part executed a different root set than it listed"
    [ "$(LC_ALL=C sort -u "$flags")" = "$(printf '%s\n' \
      'dataflow=off external-sources=yes include=SC1091,SC2034,SC2153,SC2154 exclude=none' \
      'dataflow=on external-sources=no include=none exclude=SC1091,SC2034,SC2153,SC2154')" ] \
      || fail "partition $part weakened a pass: $(LC_ALL=C sort -u "$flags")"
    root_count=$(printf '%s\n' "$selected" | grep -c .)
    invocation_count=$(wc -l < "$flags" | tr -d '[:space:]')
    [ "$invocation_count" -eq "$((root_count * 2))" ] \
      || fail "partition $part used $invocation_count ShellCheck calls for $root_count roots of two passes each"
    [ "$(grep -c '^fm-lint: begin ' "$tmp/$part.out" || true)" -eq "$root_count" ] \
      || fail "partition $part did not stream a begin record per root"
    [ "$(grep -c '^fm-lint: end ' "$tmp/$part.out" || true)" -eq "$root_count" ] \
      || fail "partition $part did not stream an end record per root"
  done
  [ "$(LC_ALL=C sort "$tmp/union")" = "$all" ] || fail "lint partitions lose or duplicate canonical roots"
  : > "$tmp/union4"
  for part in 1of4 2of4 3of4 4of4; do
    selected=$(CI=false GITHUB_ACTIONS=false "$LINT" --partition "$part" --list-files) \
      || fail "partition $part must list canonical roots"
    printf '%s\n' "$selected" >> "$tmp/union4"
  done
  [ "$(LC_ALL=C sort "$tmp/union4")" = "$all" ] || fail "four lint partitions lose or duplicate canonical roots"
  CI=false GITHUB_ACTIONS=false "$LINT" --partition 1of3 --list-files >/dev/null \
    || fail "generic <k>of<n> must accept 1of3"
  for option in 0of2 3of2 1of0; do
    rc=0
    "$LINT" --partition "$option" --list-files > "$tmp/refused" 2>&1 || rc=$?
    [ "$rc" = 2 ] || fail "invalid partition $option was not refused"
  done
  rc=0
  "$LINT" --partition 1of2 --fast > "$tmp/refused" 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "partition accepted --fast"
  rc=0
  "$LINT" --partition 1of2 bin/fm-lint.sh > "$tmp/refused" 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "partition accepted an explicit subset"
  pass "canonical lint partitions preserve complete two-pass coverage and reject weakened modes"
}

# fm_lint_stub_git <fakebin-dir>: install a git stub for the changed-file mode
# tests below. Its answers are driven by env vars the caller sets before
# invoking fm-lint.sh, so those tests can steer git state without depending on
# this worktree's actual branch, remotes, or history:
#   FM_TEST_GIT_INSIDE_WORKTREE  1 (default) or 0
#   FM_TEST_GIT_BRANCH           branch name for `rev-parse --abbrev-ref HEAD`
#   FM_TEST_GIT_HAS_ORIGIN_MAIN  1 (default) or 0
#   FM_TEST_GIT_HAS_MAIN         1 (default) or 0
#   FM_TEST_GIT_MERGE_BASE_OK    1 (default) or 0
#   FM_TEST_GIT_MERGE_BASE       merge-base value to print when OK
#   FM_TEST_GIT_DIFF_FILE        path to a file of NUL-separated changed paths
#   FM_TEST_GIT_NAME_STATUS_FILE path to a git diff --name-status listing
#                                (tab-separated status and paths). When unset,
#                                the name-status stub synthesizes M lines from
#                                FM_TEST_GIT_DIFF_FILE so existing tests keep
#                                driving both collectors from one fixture.
fm_lint_stub_git() {
  local fakebin=$1
  cat > "$fakebin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "rev-parse --is-inside-work-tree")
    [ "${FM_TEST_GIT_INSIDE_WORKTREE:-1}" = 1 ] || exit 1
    printf 'true\n'
    exit 0
    ;;
  "rev-parse --abbrev-ref HEAD")
    printf '%s\n' "${FM_TEST_GIT_BRANCH:-feature}"
    exit 0
    ;;
  "rev-parse --verify -q origin/main")
    [ "${FM_TEST_GIT_HAS_ORIGIN_MAIN:-1}" = 1 ] && exit 0 || exit 1
    ;;
  "rev-parse --verify -q main")
    [ "${FM_TEST_GIT_HAS_MAIN:-1}" = 1 ] && exit 0 || exit 1
    ;;
  "merge-base "*)
    if [ "${FM_TEST_GIT_MERGE_BASE_OK:-1}" = 1 ]; then
      printf '%s\n' "${FM_TEST_GIT_MERGE_BASE:-fakebase123}"
      exit 0
    fi
    exit 1
    ;;
  "diff --name-only --diff-filter=ACMR -z "*)
    if [ -n "${FM_TEST_GIT_DIFF_FILE:-}" ] && [ -f "$FM_TEST_GIT_DIFF_FILE" ]; then
      cat "$FM_TEST_GIT_DIFF_FILE"
    fi
    exit 0
    ;;
  "diff --name-only --diff-filter=ACMR "*)
    if [ -n "${FM_TEST_GIT_DIFF_FILE:-}" ] && [ -f "$FM_TEST_GIT_DIFF_FILE" ]; then
      after=0
      specs=
      for arg in $*; do
        if [ "$after" = 1 ]; then
          specs="$specs $arg"
        elif [ "$arg" = -- ]; then
          after=1
        fi
      done
      tr '\0' '\n' < "$FM_TEST_GIT_DIFF_FILE" | while IFS= read -r path; do
        [ -n "$path" ] || continue
        if [ -z "${specs# }" ]; then
          printf '%s\n' "$path"
          continue
        fi
        for spec in $specs; do
          if [ "$path" = "$spec" ]; then
            printf '%s\n' "$path"
            break
          fi
        done
      done
    fi
    exit 0
    ;;
  "diff --name-status --diff-filter=ACDMR "*)
    if [ -n "${FM_TEST_GIT_NAME_STATUS_FILE:-}" ] && [ -f "$FM_TEST_GIT_NAME_STATUS_FILE" ]; then
      cat "$FM_TEST_GIT_NAME_STATUS_FILE"
    elif [ -n "${FM_TEST_GIT_DIFF_FILE:-}" ] && [ -f "$FM_TEST_GIT_DIFF_FILE" ]; then
      tr '\0' '\n' < "$FM_TEST_GIT_DIFF_FILE" | while IFS= read -r path; do
        [ -n "$path" ] || continue
        printf 'M\t%s\n' "$path"
      done
    fi
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
SH
  chmod +x "$fakebin/git"
}

# fm_lint_write_diff_file <file> <path>...: writes NUL-separated changed paths
# in the shape `git diff --name-only -z` produces, for FM_TEST_GIT_DIFF_FILE.
fm_lint_write_diff_file() {
  local file=$1
  shift
  printf '%s\0' "$@" > "$file"
}

# fm_lint_write_name_status <file> <line>...: writes `git diff --name-status`
# lines for FM_TEST_GIT_NAME_STATUS_FILE (status, then tab-separated paths).
fm_lint_write_name_status() {
  local file=$1
  shift
  printf '%s\n' "$@" > "$file"
}

# fm_lint_stub_shellcheck <fakebin-dir> <log-file>: install a ShellCheck stub
# that answers --version with the pinned version and otherwise logs the file
# roots it was asked to check (one per line) instead of actually analyzing
# them, so changed-file mode tests can assert exactly which files fm-lint.sh
# selected without depending on real ShellCheck findings. When
# FM_TEST_MODE_LOG is set, it records each invocation's effective analysis
# mode, treating ShellCheck's default as full analysis. When FM_TEST_FLAG_LOG
# is set, it records one line per invocation: that mode, whether
# --external-sources was passed, and the --include and --exclude values. The
# root log gets a root once, from its source-following invocation, so it lists
# the roots linted whether a root takes one pass or two.
fm_lint_stub_shellcheck() {
  local fakebin=$1 log=$2
  : > "$log"
  cat > "$fakebin/shellcheck" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
mode=on
follow=no
include=none
exclude=none
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do
  case "\$1" in
    --extended-analysis=false) mode=off ;;
    --external-sources) follow=yes ;;
    --include=*) include=\${1#--include=} ;;
    --exclude=*) exclude=\${1#--exclude=} ;;
  esac
  shift
done
if [ -n "\${FM_TEST_MODE_LOG:-}" ]; then
  printf '%s\n' "\$mode" >> "\$FM_TEST_MODE_LOG"
fi
if [ -n "\${FM_TEST_FLAG_LOG:-}" ]; then
  printf 'dataflow=%s external-sources=%s include=%s exclude=%s\n' \\
    "\$mode" "\$follow" "\$include" "\$exclude" >> "\$FM_TEST_FLAG_LOG"
fi
[ "\$#" -eq 0 ] || shift
[ "\$follow" = no ] || printf '%s\n' "\$@" >> "$log"
exit 0
SH
  chmod +x "$fakebin/shellcheck"
}

# fm_lint_bounds_supported: the platform pair the bounded per-root envelope
# needs - a watchdog mechanism and an enforceable address-space limit. macOS
# rejects ulimit -v, so bounded-mode tests run there only when this is true.
fm_lint_bounds_supported() {
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || return 1
  ( ulimit -v 65536 ) 2>/dev/null || return 1
  command -v perl >/dev/null 2>&1 \
    || command -v timeout >/dev/null 2>&1 \
    || command -v gtimeout >/dev/null 2>&1 || return 1
  return 0
}

# fm_lint_stub_reactive_shellcheck <fakebin-dir>: a ShellCheck stub whose
# behavior is steered by the basename of the root it is asked to analyze, so
# bounded-execution tests can mix a hang, a memory-limit death, and clean
# roots in one run. A *blocker* root spawns a tracked child (pid written to
# FM_TEST_CHILD_PID), records its own pid on FM_TEST_STUB_PID, and then blocks;
# a *hoarder* root runs a perl allocator that grows to 512 MiB and fails only
# when perl itself reports that the allocation was refused, forwarding perl's
# own error and exiting with GHC's heap-exhaustion status 251, as ShellCheck
# does when its runtime is refused memory; an allocation that succeeds falls
# through like any other root.
# Anything else records its path on FM_TEST_STUB_LOG and exits cleanly.
fm_lint_stub_reactive_shellcheck() {
  local fakebin=$1
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
target=${!#}
case "$target" in
  *blocker*)
    sleep "${FM_TEST_BLOCK_SECS:-300}" &
    printf '%s\n' "$!" > "${FM_TEST_CHILD_PID:-/dev/null}"
    printf '%s\n' "$$" > "${FM_TEST_STUB_PID:-/dev/null}"
    exec sleep "${FM_TEST_BLOCK_SECS:-300}"
    ;;
  *hoarder*)
    alloc_rc=0
    alloc_err=$(perl -e 'my $s = ""; for (1..512) { $s .= "x" x 1048576 }' 2>&1 >/dev/null) \
      || alloc_rc=$?
    if [ "$alloc_rc" -ne 0 ]; then
      printf '%s\n' "$alloc_err" >&2
      case "$alloc_err" in
        *"Out of memory"*) exit 251 ;;
      esac
      exit "$alloc_rc"
    fi
    ;;
  *oom-exit1*)
    printf 'shellcheck: malloc: resource exhausted (out of memory)\n' >&2
    exit 1
    ;;
  *oom-heap*)
    printf 'shellcheck: Heap exhausted;\n' >&2
    exit 251
    ;;
  *oom-kill*)
    printf 'shellcheck: out of memory (requested 1048576 bytes)\n' >&2
    kill -KILL "$$"
    ;;
  *oom-text-findings*)
    printf '\nIn %s line 2:\nshellcheck: out of memory $x\n                          ^-- SC2086 (info): Double quote to prevent globbing and word splitting.\n' "$target"
    exit 1
    ;;
esac
printf '%s\n' "$target" >> "${FM_TEST_STUB_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/shellcheck"
}

test_fast_mode_disables_extended_analysis() {
  local tmp fakebin log mode_log telemetry fixture out
  tmp=$(fm_test_tmproot fm-lint-fast-mode)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  mode_log="$tmp/mode.log"
  telemetry="$tmp/telemetry.tsv"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_MODE_LOG="$mode_log" "$LINT" --fast --telemetry "$telemetry" "$fixture" 2>&1) \
    || fail "fast lint mode failed"$'\n'"$out"
  [ "$(cat "$mode_log")" = off ] \
    || fail "fast lint mode did not disable extended analysis"
  [ "$(cat "$log")" = "$fixture" ] \
    || fail "fast lint mode did not lint the requested root"
  assert_grep $'analysis_mode\tfast' "$telemetry" "telemetry did not record fast analysis mode"
  pass "fm-lint.sh --fast disables ShellCheck extended analysis"
}

test_ci_defaults_to_full_analysis() {
  local tmp fakebin log mode_log fixture out
  tmp=$(fm_test_tmproot fm-lint-ci-analysis)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  mode_log="$tmp/mode.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_FAST=1 FM_LINT_JOBS=1 \
    FM_TEST_MODE_LOG="$mode_log" "$LINT" "$fixture" 2>&1) \
    || fail "CI full lint mode failed"$'\n'"$out"
  [ "$(cat "$mode_log")" = "$(printf 'off\non')" ] \
    || fail "CI default did not run the own-file pass with full ShellCheck analysis"$'\n'"$(cat "$mode_log")"
  pass "fm-lint.sh keeps full ShellCheck analysis by default in CI"
}

test_ci_rejects_explicit_fast_mode() {
  local tmp fakebin log fixture out rc
  tmp=$(fm_test_tmproot fm-lint-ci-reject-fast)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  rc=0
  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    "$LINT" --fast "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] \
    || fail "CI accepted explicit fast lint mode (exit $rc)"$'\n'"$out"
  assert_contains "$out" "--fast is local-only" \
    "CI fast-mode rejection did not explain the policy"
  [ ! -s "$log" ] || fail "CI invoked ShellCheck after rejecting fast mode"
  pass "fm-lint.sh rejects explicit --fast mode in CI"
}

test_fast_mode_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): fast lint-defect regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-fast-bad)
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(GITHUB_ACTIONS='' CI='' "$LINT" --fast "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fast lint mode passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fast lint mode did not report the expected ShellCheck finding"
  pass "fm-lint.sh --fast catches an ordinary shell lint defect"
}

test_changed_mode_lints_only_the_changed_file() {
  local tmp fakebin log diff_file out target
  tmp=$(fm_test_tmproot fm-lint-changed)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  target="bin/fm-afk-launch.sh"
  fm_lint_write_diff_file "$diff_file" "$target" "README.md"

  # Clear the ambient CI/GITHUB_ACTIONS signals so changed-file mode is actually
  # exercised: a CI run sets them and would otherwise force the full lint here.
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$LINT" 2>&1) \
    || fail "changed-mode lint run failed"$'\n'"$out"
  [ "$(cat "$log")" = "$target" ] \
    || fail "changed-mode lint did not run ShellCheck on exactly the changed file"$'\n'"logged: $(cat "$log")"
  pass "fm-lint.sh changed mode lints only the changed canonical file"
}

test_ci_forces_full_lint_even_with_empty_diff() {
  local listed expected
  # No git stub: CI=true must short-circuit fm-lint.sh's mode selection before
  # it ever consults git, so this proves CI wins regardless of local diff state.
  listed=$(CI=true "$LINT" --list-files)
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "CI=true did not force the full canonical file set"
  pass "fm-lint.sh forces a full lint in CI even when the local diff would be empty"
}

test_main_branch_forces_full_lint() {
  local tmp fakebin listed expected
  tmp=$(fm_test_tmproot fm-lint-main-full)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"

  # Clear CI/GITHUB_ACTIONS so the on-main branch is what forces the full lint,
  # not the ambient CI signal a real CI run would otherwise supply.
  listed=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' \
    FM_TEST_GIT_BRANCH=main "$LINT" --list-files)
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "fm-lint.sh did not force a full lint when HEAD is on main"
  pass "fm-lint.sh forces a full lint when HEAD is on main"
}

test_explicit_path_bypasses_changed_logic() {
  local tmp fakebin log out target
  tmp=$(fm_test_tmproot fm-lint-explicit-override)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  target="bin/fm-install-shellcheck.sh"

  # The git stub reports a broken merge-base, which would force a full lint
  # under the no-args default. Clearing CI/GITHUB_ACTIONS keeps changed-file
  # selection live so this proves the explicit path bypasses it, not that CI
  # already forced full mode. An explicit path must never even consult git.
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_MERGE_BASE_OK=0 \
    "$LINT" "$target" 2>&1) || fail "explicit-path lint failed"$'\n'"$out"
  [ "$(cat "$log")" = "$target" ] \
    || fail "explicit path lint did not run on exactly the requested file"$'\n'"logged: $(cat "$log")"
  pass "fm-lint.sh explicit paths bypass changed-file mode selection"
}

# Lowers this shell's per-user process limit to 300 above what is already
# running, so a recursing lint run stops at that bound instead of taking the
# host with it. Linux counts threads against the limit.
fm_lint_cap_processes() {
  local running cap current
  if [ "$(uname)" = Darwin ]; then
    running=$(ps -U "$(id -u)" -o pid= | wc -l)
  else
    running=$(ps -L -U "$(id -u)" -o pid= | wc -l)
  fi
  cap=$((running + 300))
  current=$(ulimit -u)
  if [ "$current" != unlimited ] && [ "$current" -le "$cap" ]; then
    return 0
  fi
  ulimit -u "$cap"
}

# Prints the given pid and every live descendant of it, one per line.
fm_lint_process_tree() {
  ps -A -o pid= -o ppid= 2>/dev/null | awk -v root="$1" '
    { parent[$1] = $2; pids[NR] = $1 }
    END {
      keep[root] = 1
      do {
        grew = 0
        for (i = 1; i in pids; i++) {
          p = pids[i]
          if (!(p in keep) && (parent[p] in keep)) { keep[p] = 1; grew = 1 }
        }
      } while (grew)
      for (p in keep) print p
    }'
}

# The worker timing files carry a decimal separator in whatever locale wrote
# them: ".", ",", or the Arabic "٫". Fixed samples make the exact sums the
# oracle, so a reader that drops the fraction (C-locale awk reads "1,25" as 1)
# fails regardless of how fast any real lint run is.
test_timing_summary_reads_any_decimal_separator() {
  local helper tmp ar out expected kind host
  helper=$(sed -n '/^fm_lint_timing_summary() {/,/^}$/p' "$LINT")
  [ -n "$helper" ] || fail "fm_lint_timing_summary not found in $LINT"
  tmp=$(fm_test_tmproot fm-lint-timing-samples)
  ar=$(printf '\331\253')
  printf 'wall_seconds=1.25\nuser_seconds=0.10\nsystem_seconds=0.01\nmax_rss_kib=100\n' > "$tmp/linux.1"
  printf 'wall_seconds=2,50\nuser_seconds=0,20\nsystem_seconds=0,02\nmax_rss_kib=300\n' > "$tmp/linux.2"
  printf 'wall_seconds=3%s75\nuser_seconds=0%s30\nsystem_seconds=0%s03\nmax_rss_kib=200\n' "$ar" "$ar" "$ar" > "$tmp/linux.3"
  printf 'real 1.25\nuser 0.10\nsys 0.01\n 1048576  maximum resident set size\n' > "$tmp/darwin.1"
  printf 'real 2,50\nuser 0,20\nsys 0,02\n 2097152  maximum resident set size\n' > "$tmp/darwin.2"
  printf 'real 3%s75\nuser 0%s30\nsys 0%s03\n 1048576  maximum resident set size\n' "$ar" "$ar" "$ar" > "$tmp/darwin.3"
  # Fields: user system worker-wall max-rss rss-sum max-worker-wall.
  for kind in linux darwin; do
    case "$kind" in
      linux) expected='0.60 0.06 7.50 300 600 3.75'; host=Linux ;;
      *) expected='0.60 0.06 7.50 2048 4096 3.75'; host=Darwin ;;
    esac
    out=$(fm_lint_cap_processes || exit 96
      export FAKE_UNAME=$host
      fm_run_timed 60 bash -c "$helper
uname() { printf '%s\\n' \"\$FAKE_UNAME\"; }
fm_lint_timing_summary \"\$@\"" _ "$tmp/$kind".1 "$tmp/$kind".2 "$tmp/$kind".3) \
      || fail "fm_lint_timing_summary failed on $kind samples"
    [ "$out" = "$expected" ] \
      || fail "fm_lint_timing_summary misread $kind samples: got '$out', want '$expected'"
  done
  pass "lint timing summaries keep exact fractions for dot, comma, and Arabic decimal separators"
}

# A locale whose decimal separator is not "." (the Arabic "٫" is multibyte)
# changes how bash renders EPOCHREALTIME. The run must finish normally there:
# a clock that cannot parse it once aborted each private worker into a full
# owner run that spawned workers of its own until the host ran out of
# processes, so this run is watched and torn down at a small process bound.
test_non_dot_decimal_locale_finishes() {
  local tmp fakebin log out_file pid loc chosen='' count tree rc=0 target
  for loc in ar_EG.UTF-8 ar_SA.UTF-8 de_DE.UTF-8 fr_FR.UTF-8; do
    case "$(LC_ALL=$loc bash -c 'printf %s "${EPOCHREALTIME:-}"' 2>/dev/null)" in
      *[0-9].[0-9]*|'') ;;
      *) chosen=$loc; break ;;
    esac
  done
  if [ -z "$chosen" ]; then
    pass "fm-lint.sh non-dot decimal locale check has no such locale installed here"
    return 0
  fi
  tmp=$(fm_test_tmproot fm-lint-decimal-locale)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  out_file="$tmp/out"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  target="bin/fm-install-shellcheck.sh"
  (
    fm_lint_cap_processes || exit 96
    PATH="$fakebin:$PATH" LC_ALL=$chosen GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=2 \
      fm_run_timed 120 "$LINT" "$target"
  ) > "$out_file" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    tree=$(fm_lint_process_tree "$pid")
    count=$(printf '%s\n' "$tree" | grep -c .)
    if [ "${count:-0}" -gt 20 ]; then
      printf '%s\n' "$tree" | xargs kill -KILL 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      fail "fm-lint.sh multiplied its own processes under LC_ALL=$chosen ($count running)"
    fi
    sleep 0.2
  done
  wait "$pid" || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-lint.sh failed under LC_ALL=$chosen"$'\n'"$(cat "$out_file")"
  assert_not_contains "$(cat "$out_file")" "arithmetic" \
    "fm-lint.sh could not read its clock under LC_ALL=$chosen"
  [ "$(cat "$log")" = "$target" ] \
    || fail "fm-lint.sh under LC_ALL=$chosen did not lint exactly the requested root"$'\n'"logged: $(cat "$log")"
  # Telemetry reads decimal timings and CPU samples that the same locale formats.
  local plain telemetry_out field value
  plain=$(cat "$out_file")
  telemetry_out=$(fm_lint_cap_processes || exit 96
    PATH="$fakebin:$PATH" LC_ALL=$chosen GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=2 \
    FM_LINT_TELEMETRY="$tmp/telemetry.tsv" fm_run_timed 120 "$LINT" "$target" 2>&1) \
    || fail "telemetry-enabled lint failed under LC_ALL=$chosen"$'\n'"$telemetry_out"
  [ "$telemetry_out" = "$plain" ] \
    || fail "telemetry changed routine lint output under LC_ALL=$chosen"$'\n'"$telemetry_out"
  for field in worker_wall_sum_seconds max_worker_wall_seconds user_seconds system_seconds \
    aggregate_cpu_percent_start aggregate_cpu_percent_end; do
    value=$(awk -F '\t' -v f="$field" '$1 == f { print $2; exit }' "$tmp/telemetry.tsv")
    case "$value" in
      unavailable) ;;
      *[0-9].[0-9]*) case "$value" in *[!0-9.]*) fail "telemetry $field is not a number under LC_ALL=$chosen: $value" ;; esac ;;
      *) fail "telemetry $field is not a number under LC_ALL=$chosen: $value" ;;
    esac
  done
  pass "fm-lint.sh finishes normally under a non-dot decimal locale ($chosen)"
}

test_private_mode_never_continues_as_owner() {
  local tmp fakebin stub_log out rc
  tmp=$(fm_test_tmproot fm-lint-private-mode)
  fakebin=$(fm_fakebin "$tmp")
  stub_log="$tmp/stub.log"
  fm_lint_stub_shellcheck "$fakebin" "$stub_log"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_INTERNAL=1 "$LINT" --internal-unknown "$tmp" 2>&1) || rc=$?
  [ "$rc" -eq 70 ] || fail "an unhandled private mode should refuse with exit 70, got $rc"$'\n'"$out"
  assert_contains "$out" "did not exit" "the refusal should name the private mode that did not exit"
  [ ! -s "$stub_log" ] || fail "an unhandled private mode reached ShellCheck as a lint owner"
  pass "fm-lint.sh: a private mode that does not exit is refused instead of running as the lint owner"
}

test_zero_changed_files_exits_clean() {
  local tmp fakebin diff_file out rc
  tmp=$(fm_test_tmproot fm-lint-zero-changed)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  : > "$diff_file"

  rc=0
  # Clear CI/GITHUB_ACTIONS so changed-file mode runs and can reach the empty
  # target set; a CI run would otherwise force a full lint instead.
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$LINT" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "zero changed lint targets must exit 0, got $rc"$'\n'"$out"
  assert_contains "$out" "ShellCheck 0.11.0" "zero-changed run did not print the ShellCheck version line"
  assert_contains "$out" "no changed lint targets" "zero-changed run did not note the empty target set"
  assert_contains "$out" "workflow files valid" \
    "zero-changed run skipped workflow YAML validation"
  pass "fm-lint.sh exits 0 with a note when the local branch has no changed lint targets"
}

test_list_files_respects_changed_mode() {
  local tmp fakebin diff_file listed
  tmp=$(fm_test_tmproot fm-lint-list-changed)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  # A real canonical file, a non-canonical file, and a canonical-looking path
  # that does not exist: only the first should survive into the listed set.
  fm_lint_write_diff_file "$diff_file" \
    "tests/fm-lint.test.sh" "docs/README.md" "bin/definitely-not-real-file.sh"

  # Clear CI/GITHUB_ACTIONS so --list-files reflects the changed set rather than
  # the full canonical set a CI run's ambient signals would otherwise force.
  listed=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$LINT" --list-files)
  [ "$listed" = "tests/fm-lint.test.sh" ] \
    || fail "--list-files did not report the would-be changed set in changed mode"$'\n'"got: $listed"
  pass "fm-lint.sh --list-files reports the would-be changed set in changed mode"
}

# Every root takes the cross-file pass, then the own-file pass; the header of
# bin/fm-lint.sh owns their flags.
fm_lint_assert_two_passes() {  # <flag-log> <root-count>
  local flag_log=$1 roots=$2 expected='' i=0
  while [ "$i" -lt "$roots" ]; do
    expected="${expected}dataflow=off external-sources=yes include=SC1091,SC2034,SC2153,SC2154 exclude=none"$'\n'
    expected="${expected}dataflow=on external-sources=no include=none exclude=SC1091,SC2034,SC2153,SC2154"$'\n'
    i=$((i + 1))
  done
  [ "$(cat "$flag_log")" = "${expected%$'\n'}" ] \
    || fail "ShellCheck did not run the cross-file then own-file pass for each of $roots root(s)"$'\n'"$(cat "$flag_log")"
}

test_changed_mode_runs_both_passes() {
  local tmp fakebin log flag_log diff_file telemetry out target
  tmp=$(fm_test_tmproot fm-lint-local-two-pass)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  telemetry="$tmp/telemetry.tsv"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  target="bin/fm-afk-launch.sh"
  fm_lint_write_diff_file "$diff_file" "$target"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" \
    FM_TEST_FLAG_LOG="$flag_log" \
    "$LINT" --telemetry "$telemetry" 2>&1) \
    || fail "changed-mode local lint failed"$'\n'"$out"
  [ "$(cat "$log")" = "$target" ] \
    || fail "changed-mode lint did not run ShellCheck on exactly the changed file"$'\n'"logged: $(cat "$log")"
  fm_lint_assert_two_passes "$flag_log" 1
  assert_grep $'analysis_mode\tlocal' "$telemetry" \
    "telemetry did not record local analysis mode"
  assert_grep $'source_directives\t5' "$telemetry" \
    "telemetry did not count the changed root's source directives"
  assert_grep $'source_followed_directives\t5' "$telemetry" \
    "telemetry did not count the directives the cross-file pass followed"
  pass "fm-lint.sh changed mode runs the cross-file and own-file passes"
}

test_changed_mode_invokes_shellcheck_once_per_pass_per_root() {
  local tmp fakebin log flag_log diff_file out first second invocation_count
  tmp=$(fm_test_tmproot fm-lint-local-per-root)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  first="bin/fm-afk-launch.sh"
  # Pick two entrypoints that nothing else `# shellcheck source=`s: a sourced
  # helper would upgrade this pair to the full canonical set.
  second="bin/fm-on.sh"
  fm_lint_write_diff_file "$diff_file" "$first" "$second"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_DIFF_FILE="$diff_file" \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" 2>&1) \
    || fail "changed-mode per-root lint failed"$'\n'"$out"
  [ "$(LC_ALL=C sort "$log")" = "$first"$'\n'"$second" ] \
    || fail "changed-mode lint did not analyze both changed roots"$'\n'"logged: $(cat "$log")"
  invocation_count=$(wc -l < "$flag_log" | tr -d '[:space:]')
  [ "$invocation_count" -eq 4 ] \
    || fail "changed-mode lint used $invocation_count ShellCheck calls for two roots of two passes each"
  fm_lint_assert_two_passes "$flag_log" 2
  pass "fm-lint.sh changed mode invokes ShellCheck once per pass per root"
}

test_ci_runs_both_passes() {
  local tmp fakebin log flag_log mode_log fixture out
  tmp=$(fm_test_tmproot fm-lint-ci-follow)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  mode_log="$tmp/mode.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    FM_TEST_FLAG_LOG="$flag_log" FM_TEST_MODE_LOG="$mode_log" \
    "$LINT" "$fixture" 2>&1) \
    || fail "CI lint with explicit path failed"$'\n'"$out"
  fm_lint_assert_two_passes "$flag_log" 1
  pass "fm-lint.sh in CI runs the cross-file and own-file passes"
}

test_main_branch_runs_both_passes() {
  local tmp fakebin log flag_log out
  tmp=$(fm_test_tmproot fm-lint-main-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=main \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" 2>&1) \
    || fail "main-branch lint failed"$'\n'"$out"
  [ "$(wc -l < "$flag_log" | tr -d '[:space:]')" -eq "$(($(wc -l < "$log" | tr -d '[:space:]') * 2))" ] \
    || fail "main-branch lint did not run two passes per root"
  [ "$(LC_ALL=C sort -u "$flag_log" | wc -l | tr -d '[:space:]')" -eq 2 ] \
    || fail "main-branch lint ran a pass with unexpected flags"$'\n'"$(LC_ALL=C sort -u "$flag_log")"
  head -n 2 "$flag_log" > "$tmp/first-root.flags"
  fm_lint_assert_two_passes "$tmp/first-root.flags" 1
  pass "fm-lint.sh on main runs the cross-file and own-file passes"
}

test_merge_base_less_runs_both_passes() {
  local tmp fakebin log flag_log out
  tmp=$(fm_test_tmproot fm-lint-nomergebase-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_MERGE_BASE_OK=0 \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" 2>&1) \
    || fail "merge-base-less lint failed"$'\n'"$out"
  [ "$(wc -l < "$flag_log" | tr -d '[:space:]')" -eq "$(($(wc -l < "$log" | tr -d '[:space:]') * 2))" ] \
    || fail "merge-base-less lint did not run two passes per root"
  head -n 2 "$flag_log" > "$tmp/first-root.flags"
  fm_lint_assert_two_passes "$tmp/first-root.flags" 1
  pass "fm-lint.sh without a merge-base runs the cross-file and own-file passes"
}

test_explicit_path_runs_both_passes() {
  local tmp fakebin log flag_log out target
  tmp=$(fm_test_tmproot fm-lint-explicit-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  target="bin/fm-install-shellcheck.sh"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_FLAG_LOG="$flag_log" "$LINT" "$target" 2>&1) \
    || fail "explicit-path lint failed"$'\n'"$out"
  fm_lint_assert_two_passes "$flag_log" 1
  pass "fm-lint.sh explicit paths run the cross-file and own-file passes"
}

test_fast_mode_on_a_local_branch_keeps_source_following() {
  local tmp fakebin log flag_log mode_log diff_file out target
  tmp=$(fm_test_tmproot fm-lint-fast-follow)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  mode_log="$tmp/mode.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  target="bin/fm-afk-launch.sh"
  fm_lint_write_diff_file "$diff_file" "$target"

  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" \
    FM_TEST_FLAG_LOG="$flag_log" FM_TEST_MODE_LOG="$mode_log" \
    "$LINT" --fast 2>&1) \
    || fail "fast local-branch lint failed"$'\n'"$out"
  [ "$(cat "$mode_log")" = off ] \
    || fail "fast local-branch lint did not disable extended analysis"
  [ "$(cat "$flag_log")" = 'dataflow=off external-sources=yes include=none exclude=none' ] \
    || fail "fast local-branch lint did not run one source-following pass with every code"$'\n'"$(cat "$flag_log")"
  pass "fm-lint.sh --fast on a local branch keeps source following"
}

test_changed_mode_reports_cross_file_codes_like_explicit_paths() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): changed-mode cross-file behavior"
    return
  fi
  local tmp fakebin diff_file fixture out rc test_root lint
  tmp=$(fm_test_tmproot fm-lint-local-exclude-behavior)
  test_root="$tmp/repo"
  mkdir -p "$test_root/bin/backends" "$test_root/tests" "$test_root/.github/workflows"
  lint="$test_root/bin/fm-lint.sh"
  cp "$LINT" "$lint"
  cp "$ROOT/bin/fm-lint-workflows.sh" "$test_root/bin/"
  cp "$ROOT"/.github/workflows/* "$test_root/.github/workflows/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$test_root/bin/backends/noop.sh"
  fixture="$test_root/tests/fm-lint-local-exclude-fixture.test.sh"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
# Assigned here and never read: only the cross-file pass reports it.
cross_file_only=1
outer() {
  (
    # Defined here and never invoked: only the own-file pass reports it.
    cross_file_helper() {
      printf 'ok\n'
    }
    printf 'hi\n'
  )
}
outer
SH
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  fm_lint_write_diff_file "$diff_file" "tests/fm-lint-local-exclude-fixture.test.sh"

  rc=0
  out=$(PATH="$fakebin:$PATH" GITHUB_ACTIONS='' CI='' FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" "$lint" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "changed-mode local lint passed a fixture with a cross-file and an own-file finding"$'\n'"$out"
  assert_contains "$out" "SC2034" "changed-mode local lint lost the cross-file pass's SC2034"
  assert_contains "$out" "SC2329" "changed-mode local lint lost the own-file pass's SC2329"

  rc=0
  out=$("$lint" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "explicit-path lint passed the same fixture"$'\n'"$out"
  assert_contains "$out" "SC2034" "explicit-path lint did not keep SC2034"
  assert_contains "$out" "SC2329" "explicit-path lint did not keep SC2329"
  rm -f "$fixture"
  pass "fm-lint.sh changed mode reports the cross-file and own-file codes that explicit paths report"
}

# One ShellCheck process per root. Passing the whole canonical set in a
# single invocation still follows in-set sources and is not the own-file pass.
fm_lint_nox_one_root() {
  local index=$1 path=$2 outdir=$3
  shellcheck --norc --format gcc -- "$path" > "$outdir/$index" || true
}

test_changed_flag_runs_both_passes_in_ci() {
  local tmp fakebin log flag_log mode_log diff_file out target
  tmp=$(fm_test_tmproot fm-lint-changed-flag)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  log="$tmp/shellcheck.log"
  flag_log="$tmp/flags.log"
  mode_log="$tmp/mode.log"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  diff_file="$tmp/diff.nul"
  target="bin/fm-afk-launch.sh"
  fm_lint_write_diff_file "$diff_file" "$target" "README.md"

  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature \
    FM_TEST_GIT_DIFF_FILE="$diff_file" \
    FM_TEST_FLAG_LOG="$flag_log" FM_TEST_MODE_LOG="$mode_log" \
    "$LINT" --changed --partition 1of4 2>&1) \
    || fail "CI --changed lint failed"$'\n'"$out"
  [ "$(cat "$log")" = "$target" ] \
    || fail "CI --changed did not lint exactly the changed canonical file"$'\n'"logged: $(cat "$log")"
  fm_lint_assert_two_passes "$flag_log" 1
  pass "fm-lint.sh --changed in CI runs both passes on the changed set"
}

test_changed_flag_upgrades_when_lint_definition_changes() {
  local tmp fakebin listed expected diff_file out
  tmp=$(fm_test_tmproot fm-lint-changed-upgrade)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  fm_lint_write_diff_file "$diff_file" "bin/fm-lint.sh" "README.md"
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)

  listed=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_DIFF_FILE="$diff_file" \
    "$LINT" --changed --list-files 2>"$tmp/err")
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "--changed did not upgrade to the full canonical set when lint tooling changed"
  assert_contains "$(cat "$tmp/err")" "lint definition files changed" \
    "--changed upgrade did not explain why it used the full set"
  pass "fm-lint.sh --changed upgrades to full lint when lint definition files change"
}

test_empty_changed_partition_is_a_successful_noop() {
  local tmp fakebin diff_file out rc telemetry roots_log
  tmp=$(fm_test_tmproot fm-lint-empty-partition)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  fm_lint_stub_shellcheck "$fakebin" "$tmp/shellcheck.log"
  diff_file="$tmp/diff.nul"
  telemetry="$tmp/partition-2.tsv"
  roots_log="$tmp/partition-2.roots.tsv"
  fm_lint_write_diff_file "$diff_file" "bin/fm-afk-launch.sh"

  rc=0
  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_DIFF_FILE="$diff_file" \
    "$LINT" --changed --partition 2of4 --telemetry "$telemetry" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "an empty changed partition must exit 0, got $rc"$'\n'"$out"
  assert_contains "$out" "no lint targets in this partition" \
    "empty changed partition did not note the empty target set"
  [ ! -s "$tmp/shellcheck.log" ] || fail "empty partition invoked ShellCheck"
  [ -f "$telemetry" ] || fail "empty partition wrote no --telemetry snapshot"$'\n'"$out"
  assert_grep $'format\tfm-lint-telemetry-v1' "$telemetry" \
    "empty partition telemetry omitted the format marker"
  assert_grep $'root_count\t0' "$telemetry" \
    "empty partition telemetry did not record root_count=0"
  assert_grep $'partition\t2of4' "$telemetry" \
    "empty partition telemetry did not record its partition"
  assert_grep $'wall_seconds\t' "$telemetry" \
    "empty partition telemetry omitted wall_seconds"
  [ -f "$roots_log" ] || fail "empty partition wrote no roots sidecar beside telemetry"
  pass "fm-lint.sh treats an empty --changed partition as a successful no-op that still writes telemetry"
}

test_changed_flag_upgrades_when_a_sourced_helper_changes() {
  local tmp fakebin listed expected diff_file out
  tmp=$(fm_test_tmproot fm-lint-sourced-helper)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  diff_file="$tmp/diff.nul"
  fm_lint_write_diff_file "$diff_file" "bin/fm-wake-lib.sh" "README.md"
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)

  listed=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_DIFF_FILE="$diff_file" \
    "$LINT" --changed --list-files 2>"$tmp/err")
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "--changed did not upgrade to the full canonical set when a sourced helper changed"
  assert_contains "$(cat "$tmp/err")" "a sourced helper changed" \
    "--changed upgrade did not explain why a sourced helper used the full set"
  pass "fm-lint.sh --changed upgrades to full lint when a sourced helper changes"
}

test_changed_flag_upgrades_when_a_sourced_helper_is_deleted() {
  local tmp fakebin listed expected status_file
  tmp=$(fm_test_tmproot fm-lint-deleted-helper)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  status_file="$tmp/name-status"
  fm_lint_write_name_status "$status_file" $'D\tbin/fm-wake-lib.sh' $'M\tREADME.md'
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)

  listed=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_NAME_STATUS_FILE="$status_file" \
    "$LINT" --changed --list-files 2>"$tmp/err")
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "--changed did not upgrade to the full canonical set when a sourced helper was deleted"
  assert_contains "$(cat "$tmp/err")" "a sourced helper changed" \
    "--changed upgrade did not explain why a deleted sourced helper used the full set"
  pass "fm-lint.sh --changed upgrades to full lint when a sourced helper is deleted"
}

test_changed_flag_upgrades_when_a_sourced_helper_is_renamed() {
  local tmp fakebin listed expected status_file
  tmp=$(fm_test_tmproot fm-lint-renamed-helper)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  status_file="$tmp/name-status"
  fm_lint_write_name_status "$status_file" \
    $'R100\tbin/fm-wake-lib.sh\tbin/fm-wake-lib-moved.sh'
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)

  listed=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_NAME_STATUS_FILE="$status_file" \
    "$LINT" --changed --list-files 2>"$tmp/err")
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "--changed did not upgrade to the full canonical set when a sourced helper was renamed"
  assert_contains "$(cat "$tmp/err")" "a sourced helper changed" \
    "--changed upgrade did not explain why a renamed sourced helper used the full set"
  pass "fm-lint.sh --changed upgrades to full lint when a sourced helper is renamed"
}

test_changed_flag_upgrades_when_a_lint_definition_is_renamed() {
  local tmp fakebin listed expected status_file
  tmp=$(fm_test_tmproot fm-lint-renamed-definition)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_git "$fakebin"
  status_file="$tmp/name-status"
  fm_lint_write_name_status "$status_file" \
    $'R100\tbin/fm-timeout-lib.sh\tbin/fm-timeout-lib-moved.sh' $'M\tREADME.md'
  expected=$(find bin bin/backends tests -maxdepth 1 -type f -name '*.sh' ! -name '.*' -print | LC_ALL=C sort)

  listed=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true \
    FM_TEST_GIT_BRANCH=feature FM_TEST_GIT_NAME_STATUS_FILE="$status_file" \
    "$LINT" --changed --list-files 2>"$tmp/err")
  [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
    || fail "--changed did not upgrade to the full canonical set when a lint definition file was renamed"
  assert_contains "$(cat "$tmp/err")" "lint definition files changed" \
    "--changed upgrade did not explain why a renamed lint definition used the full set"
  pass "fm-lint.sh --changed upgrades to full lint when a lint definition file is renamed"
}

test_installer_skips_download_when_pinned_binary_is_present() {
  local tmp fakebin destination out
  tmp=$(fm_test_tmproot fm-shellcheck-cached)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  mkdir -p "$destination"
  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  cat > "$destination/shellcheck" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: ${REQUIRED}\n'
  exit 0
fi
exit 0
SH
  chmod +x "$destination/shellcheck"

  out=$(CURL_COUNT="$tmp/curl-count" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) \
    || fail "installer failed to reuse a pinned ShellCheck"$'\n'"$out"
  assert_contains "$out" "already at" "installer did not skip a present pinned binary"
  [ ! -f "$tmp/curl-count" ] || fail "installer downloaded ShellCheck even though the pin was already present"
  pass "ShellCheck installer skips download when the pinned binary is already present"
}

test_cross_file_codes_cover_every_no_source_code() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): cross-file code completeness"
    return
  fi
  local tmp files_file out unexpected code path found i batch
  local -a files
  tmp=$(fm_test_tmproot fm-lint-nox-complete)
  files_file="$tmp/files"
  CI=true "$LINT" --list-files > "$files_file"
  [ -s "$files_file" ] || fail "CI --list-files returned no canonical lint roots"
  files=()
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    files+=("$path")
  done < "$files_file"
  [ "${#files[@]}" -gt 0 ] || fail "CI --list-files returned no readable lint roots"
  mkdir -p "$tmp/gcc"
  i=0
  batch=0
  for path in "${files[@]}"; do
    i=$((i + 1))
    fm_lint_nox_one_root "$i" "$path" "$tmp/gcc" &
    batch=$((batch + 1))
    if [ "$batch" -eq 4 ]; then
      wait
      batch=0
    fi
  done
  wait
  found=$(find "$tmp/gcc" -type f | wc -l | tr -d '[:space:]')
  [ "$found" = "${#files[@]}" ] \
    || fail "completeness sweep linted $found roots, expected ${#files[@]}"
  out=$(cat "$tmp/gcc"/* 2>/dev/null || true)
  unexpected=
  while IFS= read -r code; do
    [ -n "$code" ] || continue
    case "$code" in
      SC1091|SC2034|SC2153|SC2154) ;;
      *) unexpected="${unexpected}${unexpected:+ }$code" ;;
    esac
  done < <(printf '%s\n' "$out" | sed -n 's/.*\[\(SC[0-9][0-9]*\)\].*/\1/p' | LC_ALL=C sort -u)
  [ -z "$unexpected" ] \
    || fail "a no-source run emitted codes the own-file pass does not exclude: $unexpected"
  pass "the cross-file codes cover every code a no-source ShellCheck run emits"
}

test_pins_an_explicit_version() {
  [ -n "$REQUIRED" ] || fail "fm-lint.sh --required-version printed nothing"
  # The captain-agreed pin: adopt ShellCheck 0.11.0's rule set consistently,
  # which is also what drops the upstream-retired, false-positive-prone SC2015.
  assert_contains "$REQUIRED" "0.11.0" "fm-lint.sh must pin ShellCheck 0.11.0"
  pass "fm-lint.sh pins an explicit ShellCheck version ($REQUIRED)"
}

test_installer_retries_transient_download_failure() {
  local tmp fakebin destination out
  tmp=$(fm_test_tmproot fm-shellcheck-download)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  # Reproduce the CI incident: the release endpoint returned 503 for all three
  # formerly configured attempts before recovering. Force linux/x86_64 so the
  # retry path stays the CI archive even when this suite runs on macOS.
  out=$(CURL_COUNT="$tmp/curl-count" CURL_FAIL_UNTIL=3 \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) \
    || fail "installer did not recover from a transient download failure"$'\n'"$out"
  [ "$(cat "$tmp/curl-count")" -eq 4 ] || fail "installer did not recover after three failed downloads"
  assert_contains "$out" "download attempt 3 failed; retrying" "installer did not disclose its third retry"
  [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck after retrying"
  pass "ShellCheck installer retries a transient download failure"
}

test_installer_selects_platform_archive_url_and_checksum() {
  local tmp fakebin destination out url_log uname_s uname_m archive sha
  tmp=$(fm_test_tmproot fm-shellcheck-platform)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  url_log="$tmp/curl-url.log"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  while IFS=$'\t' read -r uname_s uname_m archive sha; do
    [ -n "$uname_s" ] || continue
    rm -rf "$destination"
    : > "$url_log"
    out=$(CURL_URL_LOG="$url_log" SHA256_STUB_HASH="$sha" \
      FM_TEST_UNAME_S="$uname_s" FM_TEST_UNAME_M="$uname_m" \
      PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) \
      || fail "installer failed for ${uname_s}/${uname_m}"$'\n'"$out"
    assert_contains "$(cat "$url_log")" "$archive" \
      "installer did not download $archive for ${uname_s}/${uname_m}"
    assert_contains "$(cat "$url_log")" \
      "https://github.com/koalaman/shellcheck/releases/download/v${REQUIRED}/${archive}" \
      "installer used the wrong URL for ${uname_s}/${uname_m}"
    [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck for ${uname_s}/${uname_m}"
  done <<EOF
Linux	x86_64	shellcheck-v${REQUIRED}.linux.x86_64.tar.xz	$SHELLCHECK_SHA_LINUX_X86_64
Linux	amd64	shellcheck-v${REQUIRED}.linux.x86_64.tar.xz	$SHELLCHECK_SHA_LINUX_X86_64
Linux	aarch64	shellcheck-v${REQUIRED}.linux.aarch64.tar.xz	$SHELLCHECK_SHA_LINUX_AARCH64
Linux	arm64	shellcheck-v${REQUIRED}.linux.aarch64.tar.xz	$SHELLCHECK_SHA_LINUX_AARCH64
Darwin	x86_64	shellcheck-v${REQUIRED}.darwin.x86_64.tar.xz	$SHELLCHECK_SHA_DARWIN_X86_64
Darwin	amd64	shellcheck-v${REQUIRED}.darwin.x86_64.tar.xz	$SHELLCHECK_SHA_DARWIN_X86_64
Darwin	arm64	shellcheck-v${REQUIRED}.darwin.aarch64.tar.xz	$SHELLCHECK_SHA_DARWIN_AARCH64
Darwin	aarch64	shellcheck-v${REQUIRED}.darwin.aarch64.tar.xz	$SHELLCHECK_SHA_DARWIN_AARCH64
EOF
  pass "ShellCheck installer selects the official archive, URL, and checksum per OS/arch"
}

test_installer_rejects_wrong_checksum() {
  local tmp fakebin destination out rc
  tmp=$(fm_test_tmproot fm-shellcheck-badsum)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  rc=0
  out=$(SHA256_STUB_HASH=0000000000000000000000000000000000000000000000000000000000000000 \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted a wrong checksum"$'\n'"$out"
  assert_contains "$out" "checksum mismatch" "installer did not report a checksum mismatch"
  assert_contains "$out" "shellcheck-v${REQUIRED}.linux.x86_64.tar.xz" \
    "mismatch did not name the selected archive"
  assert_contains "$out" "$SHELLCHECK_SHA_LINUX_X86_64" \
    "mismatch did not name the pinned linux/x86_64 checksum"
  [ ! -e "$destination/shellcheck" ] || fail "installer installed ShellCheck after a checksum mismatch"
  pass "ShellCheck installer rejects a wrong checksum"
}

test_installer_falls_back_to_shasum() {
  local tmp fakebin destination out hasher_log tool
  tmp=$(fm_test_tmproot fm-shellcheck-shasum)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  hasher_log="$tmp/hasher.log"

  for tool in bash dirname mktemp rm awk mkdir install cat chmod; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" shasum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  # Restricted PATH: shasum is present, sha256sum is not.
  : > "$hasher_log"
  out=$(CURL_URL_LOG="$tmp/curl-url.log" HASHER_LOG="$hasher_log" \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin" "$INSTALLER" "$destination" 2>&1) \
    || fail "installer did not fall back to shasum -a 256"$'\n'"$out"
  assert_grep 'shasum -a 256' "$hasher_log" "installer did not invoke shasum -a 256"
  [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck via shasum"
  pass "ShellCheck installer falls back to shasum -a 256 when sha256sum is absent"
}

test_installer_prefers_sha256sum_over_shasum() {
  local tmp fakebin destination hasher_log
  tmp=$(fm_test_tmproot fm-shellcheck-sha256sum-pref)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  hasher_log="$tmp/hasher.log"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_hasher "$fakebin" shasum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  : > "$hasher_log"
  PATH="$fakebin:$PATH" HASHER_LOG="$hasher_log" \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    "$INSTALLER" "$destination" >/dev/null \
    || fail "installer failed when both hashers were present"
  assert_grep 'sha256sum' "$hasher_log" "installer did not prefer sha256sum"
  if grep -q 'shasum' "$hasher_log"; then
    fail "installer invoked shasum even though sha256sum was present"$'\n'"$(cat "$hasher_log")"
  fi
  pass "ShellCheck installer prefers sha256sum when both hashers are present"
}

test_installer_rejects_unsupported_platform() {
  local tmp fakebin destination out rc
  tmp=$(fm_test_tmproot fm-shellcheck-unsupported)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"

  rc=0
  out=$(FM_TEST_UNAME_S=FreeBSD FM_TEST_UNAME_M=amd64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted an unsupported OS"$'\n'"$out"
  assert_contains "$out" "unsupported platform" "installer did not name the unsupported platform"
  assert_contains "$out" "FreeBSD-amd64" "installer did not report the detected OS/arch"

  rc=0
  out=$(FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=ppc64le \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted an unsupported architecture"$'\n'"$out"
  assert_contains "$out" "unsupported platform" "installer did not reject linux/ppc64le"
  pass "ShellCheck installer rejects an unsupported OS or architecture"
}

test_missing_shellcheck_fails_closed() {
  local tmp fakebin out rc tool
  tmp=$(fm_test_tmproot fm-lint-noshellcheck)
  fakebin=$(fm_fakebin "$tmp")
  for tool in bash dirname; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  rc=0
  out=$(PATH="$fakebin" CI=true GITHUB_ACTIONS=true "$LINT" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "missing ShellCheck expected exit 1, got $rc"$'\n'"$out"
  assert_contains "$out" "ShellCheck not found" \
    "missing ShellCheck did not name the required linter"
  assert_contains "$out" "$REQUIRED" \
    "missing ShellCheck did not name the pinned version"
  assert_contains "$out" "fm-install-shellcheck.sh" \
    "missing ShellCheck did not name the pinned installer"
  pass "missing ShellCheck fails closed"
}

test_rejects_wrong_shellcheck_version() {
  # Version-independent: a fake shellcheck reporting a different version must be
  # refused before any lint, proving local and CI cannot silently diverge.
  local tmp fakebin out rc
  tmp=$(fm_test_tmproot fm-lint-ver)
  fakebin=$(fm_fakebin "$tmp")
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.9.9\nlicense: x\nwebsite: y\n'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/shellcheck"
  rc=0
  out=$(PATH="$fakebin:$PATH" "$LINT" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh accepted a shellcheck version other than the pin"$'\n'"$out"
  assert_contains "$out" "$REQUIRED" "fm-lint.sh did not name the required version on mismatch"
  assert_contains "$out" "0.9.9" "fm-lint.sh did not report the resolved (wrong) version"
  pass "fm-lint.sh refuses to lint under a non-pinned ShellCheck version"
}

test_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): lint-defect regression check"
    return
  fi
  # A script with a genuine ShellCheck finding must make the one owner exit
  # non-zero, proving local now runs real shellcheck instead of the old no-op
  # lint step. We deliberately do NOT assert SC2015 (PR 475's actual failure):
  # ShellCheck removed SC2015 in the pinned 0.11.0, so asserting it would make
  # this test itself version-fragile - the very trap being fixed. SC1007 is a
  # warning present at default severity (and is itself one of the recurring
  # classes that slipped through, PR 474).
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-bad)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$("$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not report the expected ShellCheck finding"
  pass "fm-lint.sh catches a real lint defect the old no-op gate passed"
}

test_rejects_direct_beads_cli_invocations() {
  local tmp fakebin log lint_copy invocation out rc
  tmp=$(fm_test_tmproot fm-lint-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  cp "$LINT" "$lint_copy"
  cat > "$tmp/repo/bin/fm-lint-workflows.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/bin/backends/noop.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/tests/noop.test.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$lint_copy" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for invocation in \
    'bd update fm-example --status in_progress' \
    'BD_ACTOR=firstmate bd update fm-example --status closed' \
    'env bd close fm-example' \
    'env -i BD_ACTOR=firstmate bd close fm-example' \
    'env -u BD_ACTOR bd close fm-example' \
    'env -- bd close fm-example' \
    '/usr/local/bin/bd close fm-example' \
    '"/usr/local/bin/bd" close fm-example' \
    "'/usr/local/bin/bd' close fm-example" \
    "b'd' close fm-example" \
    "/usr/local/bin/b'd' close fm-example" \
    "\$'bd' close fm-example" \
    '$"bd" close fm-example' \
    "\$'\\x62\\x64' close fm-example" \
    "\$'\\142\\144' close fm-example" \
    "b\$'\\x64' close fm-example"
  do
    printf '#!/usr/bin/env bash\n%s\n' "$invocation" > "$tmp/repo/bin/direct-beads.sh"
    rc=0
    out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint accepted a direct Beads CLI invocation: $invocation"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "lint did not identify the backend-boundary violation: $invocation"
  done
  pass "fm-lint.sh rejects direct Beads CLI invocations in firstmate core"
}

test_rejects_direct_beads_cli_in_explicit_core_path() {
  local tmp fakebin log lint_copy target spelling out rc
  tmp=$(fm_test_tmproot fm-lint-explicit-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  target="$tmp/repo/bin/direct-beads.sh"
  cp "$LINT" "$lint_copy"
  printf '#!/usr/bin/env bash\nbd close fm-example\n' > "$target"
  chmod +x "$lint_copy"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for spelling in bin/direct-beads.sh bin/../bin/direct-beads.sh; do
    rc=0
    out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" "$lint_copy" "$spelling" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "explicit core path bypassed backend-purity lint: $spelling"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "explicit core path did not report the backend-boundary violation: $spelling"
  done
  pass "fm-lint.sh enforces backend purity for explicit core paths"
}

test_source_boundary_rejects_test_edges_into_production() {
  local tmp fakebin log lint_copy out rc spelling
  tmp=$(fm_test_tmproot fm-lint-source-boundary)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  cp "$LINT" "$lint_copy"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/repo/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\nprod_setting=1\n' > "$tmp/repo/bin/prod-lib.sh"
  printf '#!/usr/bin/env bash\nadapter_setting=1\n' > "$tmp/repo/bin/backends/adapter.sh"
  printf '#!/usr/bin/env bash\nhelper_setting=1\n' > "$tmp/repo/tests/helper.sh"
  chmod +x "$lint_copy" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  # Lines 3, 5, and 22 must be reported; every other source is allowed or is
  # not a command ShellCheck follows.
  cat > "$tmp/repo/tests/edges.test.sh" <<'SH'
#!/usr/bin/env bash
ROOT=$(pwd)
FM_X=1 . "$ROOT/bin/prod-lib.sh"
# shellcheck source=bin/backends/adapter.sh
. "$ROOT/bin/backends/adapter.sh"
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$ROOT/bin/prod-lib.sh"
# shellcheck source=tests/helper.sh
. "$ROOT/tests/helper.sh"
. "$ROOT/bin/missing-lib.sh"
bash -c '. "$1/bin/prod-lib.sh"' _ "$ROOT"
echo "
. \"$ROOT/bin/prod-lib.sh\"
"
cat <<'EOF'
. "$ROOT/bin/prod-lib.sh"
EOF
# shellcheck source=bin/prod-lib.sh # Followed once for context: it reads a setting.
. "$ROOT/bin/prod-lib.sh"
echo "$prod_setting $helper_setting $adapter_setting"
# shellcheck source=bin/prod-lib.sh # Followed once for context: again.
. "$ROOT/bin/prod-lib.sh"
SH

  for spelling in '' tests/edges.test.sh tests/../tests/edges.test.sh; do
    rc=0
    if [ -z "$spelling" ]; then
      out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
    else
      out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" "$lint_copy" "$spelling" 2>&1) || rc=$?
    fi
    [ "$rc" -eq 1 ] || fail "lint did not fail on test edges into production roots (${spelling:-full}, rc=$rc)"$'\n'"$out"
    assert_contains "$out" "tests/edges.test.sh:3: ShellCheck silently follows this directive-less source into production lint root bin/prod-lib.sh" \
      "the directive-less variable-path source was not surfaced (${spelling:-full})"
    assert_contains "$out" "tests/edges.test.sh:5: source=bin/backends/adapter.sh inlines production lint root bin/backends/adapter.sh into a test" \
      "the directive inlining a production root was not reported (${spelling:-full})"
    assert_contains "$out" "tests/edges.test.sh:22: bin/prod-lib.sh is already followed for context at line 19" \
      "a second context follow of one library was not reported (${spelling:-full})"
    assert_contains "$out" "Do not exclude the file from lint." \
      "the boundary failure did not name the fix (${spelling:-full})"
    [ "$(printf '%s\n' "$out" | grep -c '^tests/edges\.test\.sh:')" -eq 3 ] \
      || fail "the boundary check reported an allowed or non-command source (${spelling:-full})"$'\n'"$out"
  done

  sed -i.bak '20,22d;1,5d' "$tmp/repo/tests/edges.test.sh"
  rc=0
  out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint rejected cut edges and one context follow"$'\n'"$out"
  pass "fm-lint.sh keeps test source analysis out of production lint roots"
}

test_killed_pass_names_its_cause() {
  local tmp fakebin fixture log out rc bounded
  local -a modes
  tmp=$(fm_test_tmproot fm-lint-killed-root)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/killed-by-cap.sh"
  log="$tmp/invocations.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
# shellcheck source=bin/fm-timeout-lib.sh
. "$1"
# shellcheck source=bin/fm-timeout-lib.sh
. "$1"
SH
  # A cgroup memory cap stops the scope with SIGTERM and leaves no output.
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
printf '%s\n' "$*" >> "$FM_TEST_INVOCATION_LOG"
kill -TERM "$$"
SH
  chmod +x "$fakebin/shellcheck"
  modes=(0)
  if fm_lint_bounds_supported; then
    modes+=(1)
  fi

  for bounded in "${modes[@]}"; do
    : > "$log"
    rc=0
    out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS="$bounded" \
      FM_TEST_INVOCATION_LOG="$log" "$LINT" "$fixture" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "a killed root passed (bounded=$bounded)"$'\n'"$out"
    assert_contains "$out" "the cross-file pass on $fixture was killed (signal:TERM) before ShellCheck finished" \
      "the cross-file kill was not reported as a kill (bounded=$bounded)"
    assert_contains "$out" "does not mean the file is too big to lint" \
      "the kill note did not rule out file size (bounded=$bounded)"
    assert_contains "$out" "this root follows bin/fm-timeout-lib.sh x2 at" \
      "the cross-file kill note did not name the repeated source (bounded=$bounded)"
    assert_contains "$out" "the own-file pass on $fixture was killed (signal:TERM) before ShellCheck finished" \
      "the own-file kill was not reported as a kill (bounded=$bounded)"
    assert_contains "$out" "this pass follows no sources and analyzes only the file itself" \
      "the own-file kill note did not name the file's own cost (bounded=$bounded)"
    assert_contains "$out" "do not exclude the file" \
      "the kill notes did not rule out excluding the file (bounded=$bounded)"
    [ "$(wc -l < "$log" | tr -d '[:space:]')" -eq 2 ] \
      || fail "a killed root did not run exactly its two passes (bounded=$bounded)"$'\n'"$(cat "$log")"
    [ "$(grep -c -- '--include=SC1091,SC2034,SC2153,SC2154' "$log")" -eq 1 ] \
      && [ "$(grep -c -- '--exclude=SC1091,SC2034,SC2153,SC2154' "$log")" -eq 1 ] \
      || fail "a killed pass was retried with narrower analysis (bounded=$bounded)"$'\n'"$(cat "$log")"
  done
  pass "fm-lint.sh names the cause when a memory cap kills either pass (modes: ${modes[*]})"
}

test_listed_root_defers_only_its_own_file_pass_outside_bounds() {
  local tmp fakebin log lint_copy out rc bounded listed unlisted
  local -a modes
  tmp=$(fm_test_tmproot fm-lint-own-file-deferred)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/invocations.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  cp "$LINT" "$lint_copy"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$tmp/repo/bin/fm-timeout-lib.sh"
  # The lint owner lists this path; the fixture stands in for the real file.
  listed=bin/fm-spawn.sh
  unlisted=bin/unlisted.sh
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/repo/$listed"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/repo/$unlisted"
  chmod +x "$lint_copy"
  # A cgroup memory cap ends only the dataflow pass, with SIGKILL and no output.
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
printf '%s\n' "$*" >> "$FM_TEST_INVOCATION_LOG"
case " $* " in
  *" --external-sources "*) exit 0 ;;
esac
kill -KILL "$$"
SH
  chmod +x "$fakebin/shellcheck"

  : > "$log"
  rc=0
  out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_TEST_INVOCATION_LOG="$log" \
    "$lint_copy" --telemetry "$tmp/deferred.tsv" "$listed" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a listed root's killed own-file pass failed an unbounded run (rc=$rc)"$'\n'"$out"
  assert_contains "$out" "the own-file pass on $listed ended with reason=signal:KILL here and is deferred to CI" \
    "the deferral was not disclosed"
  assert_contains "$out" "This is not an exclusion from lint." \
    "the deferral did not say the root is still linted"
  assert_contains "$out" "reason=own-file-deferred" "the deferred root's end was not reported"
  awk -F '\t' '$1 == "end" && $3 == "bin/fm-spawn.sh" && $9 == 0 && $10 == "own-file-deferred" { found=1 } END { exit !found }' \
    "$tmp/deferred.roots.tsv" || fail "the deferral was not recorded distinctly from ok"
  [ "$(wc -l < "$log" | tr -d '[:space:]')" -eq 2 ] \
    || fail "the deferred root did not attempt both passes"$'\n'"$(cat "$log")"

  rc=0
  out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_TEST_INVOCATION_LOG="$log" \
    "$lint_copy" "$unlisted" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an unlisted root's killed own-file pass was deferred"$'\n'"$out"
  assert_contains "$out" "the own-file pass on $unlisted was killed (signal:KILL) before ShellCheck finished" \
    "the unlisted root's kill was not named"
  assert_not_contains "$out" "deferred to CI" "an unlisted root was deferred"

  if fm_lint_bounds_supported; then
    rc=0
    out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS=1 \
      FM_TEST_INVOCATION_LOG="$log" "$lint_copy" "$listed" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "a required-bounds run deferred a listed root's own-file pass"$'\n'"$out"
    assert_not_contains "$out" "deferred to CI" "a required-bounds run deferred a listed root"
  fi
  pass "a listed root defers only its own-file pass, only outside a required-bounds run"
}

test_ignores_ambient_shellcheck_opts() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): ambient options regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-opts)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(SHELLCHECK_OPTS='--exclude=SC1007' "$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh allowed ambient SHELLCHECK_OPTS to hide a finding"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not neutralize ambient SHELLCHECK_OPTS"
  pass "fm-lint.sh ignores ambient ShellCheck options"
}

test_clean_fixture_passes() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): clean fixture check"
    return
  fi
  local tmp good rc
  tmp=$(fm_test_tmproot fm-lint-good)
  mkdir -p "$tmp"
  good="$tmp/good.sh"
  cat > "$good" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -n "${1:-}" ] && [ -d "$1" ]; then
  printf 'ok\n'
fi
SH
  rc=0
  "$LINT" "$good" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-lint.sh flagged a clean fixture (exit $rc)"
  pass "fm-lint.sh passes a clean fixture"
}

test_jobs_are_deterministic_and_complete() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): deterministic bounded jobs check"
    return
  fi
  local tmp good bad_a bad_b out_clean_1 out_clean_2 out_fail_1 out_fail_2 out_fail_2b
  local telemetry telemetry_out cleanup_tmp cleanup_out rc_clean_1 rc_clean_2 rc_fail_1 rc_fail_2 rc_fail_2b rc_bad_jobs
  tmp=$(fm_test_tmproot fm-lint-jobs)
  mkdir -p "$tmp"
  good="$tmp/good.sh"
  bad_a="$tmp/bad-a.sh"
  bad_b="$tmp/bad-b.sh"
  telemetry="$tmp/telemetry.tsv"
  cat > "$good" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  cat > "$bad_a" <<'SH'
#!/usr/bin/env bash
bad_a() {
  local a= b=
  printf '%s\n' "$a$b"
}
SH
  cat > "$bad_b" <<'SH'
#!/usr/bin/env bash
bad_b() {
  printf '%s\n' $1
}
SH

  rc_clean_1=0
  out_clean_1=$(FM_LINT_JOBS=1 "$LINT" "$good" 2>&1) || rc_clean_1=$?
  rc_clean_2=0
  out_clean_2=$(FM_LINT_JOBS=2 "$LINT" "$good" 2>&1) || rc_clean_2=$?
  [ "$rc_clean_1" -eq 0 ] && [ "$rc_clean_2" -eq 0 ] || fail "clean jobs=1/jobs=2 paths must both pass"
  [ "$out_clean_1" = "$out_clean_2" ] || fail "clean jobs=1/jobs=2 output differs"

  rc_fail_1=0
  out_fail_1=$(FM_LINT_JOBS=1 "$LINT" "$bad_a" "$bad_b" 2>&1) || rc_fail_1=$?
  rc_fail_2=0
  out_fail_2=$(FM_LINT_JOBS=2 "$LINT" "$bad_a" "$bad_b" 2>&1) || rc_fail_2=$?
  rc_fail_2b=0
  out_fail_2b=$(FM_LINT_JOBS=2 "$LINT" "$bad_a" "$bad_b" 2>&1) || rc_fail_2b=$?
  [ "$rc_fail_1" -ne 0 ] && [ "$rc_fail_1" -eq "$rc_fail_2" ] && [ "$rc_fail_2" -eq "$rc_fail_2b" ] \
    || fail "failing jobs=1/jobs=2 exit results differ: $rc_fail_1/$rc_fail_2/$rc_fail_2b"
  [ "$out_fail_1" = "$out_fail_2" ] && [ "$out_fail_2" = "$out_fail_2b" ] \
    || fail "failing diagnostics are not byte-identical and deterministic across jobs"
  assert_contains "$out_fail_1" "SC1007" "the first failing root diagnostic was lost"
  assert_contains "$out_fail_1" "SC2086" "the later failing root diagnostic was lost"
  rc_bad_jobs=0
  FM_LINT_JOBS=3 "$LINT" "$good" >/dev/null 2>&1 || rc_bad_jobs=$?
  [ "$rc_bad_jobs" -eq 2 ] || fail "the lint owner must reject unbounded worker counts"

  telemetry_out=$(FM_LINT_JOBS=2 FM_LINT_TELEMETRY="$telemetry" "$LINT" "$good" 2>&1) \
    || fail "telemetry-enabled clean lint failed"
  [ "$telemetry_out" = "$out_clean_2" ] || fail "quiet telemetry changed routine lint output"
  assert_grep $'format\tfm-lint-telemetry-v1' "$telemetry" "telemetry format marker is missing"
  assert_grep $'analysis_mode\tfull' "$telemetry" "telemetry did not record full analysis mode"
  assert_grep $'jobs\t2' "$telemetry" "telemetry did not record bounded jobs"
  assert_grep $'root_count\t1' "$telemetry" "telemetry did not record root count"
  assert_grep $'wall_seconds\t' "$telemetry" "telemetry did not record wall time"
  assert_grep $'user_seconds\t' "$telemetry" "telemetry did not record user CPU"
  assert_grep $'system_seconds\t' "$telemetry" "telemetry did not record system CPU"
  assert_grep $'max_worker_rss_kib\t' "$telemetry" "telemetry did not record maximum RSS"
  assert_grep $'source_boundary_directives\t' "$telemetry" "telemetry did not record source-graph boundaries"
  assert_grep $'shellcheck_processes_start\t' "$telemetry" "telemetry did not record competing ShellCheck conditions"

  cleanup_tmp="$tmp/lint-tmp"
  mkdir -p "$cleanup_tmp"
  cleanup_out=$(TMPDIR="$cleanup_tmp" FM_LINT_JOBS=2 "$LINT" "$good" 2>&1) \
    || fail "cleanup fixture lint failed"
  [ "$cleanup_out" = "$out_clean_2" ] || fail "cleanup fixture changed routine diagnostics"
  [ -z "$(find "$cleanup_tmp" -mindepth 1 -maxdepth 1 -name 'fm-lint.*' -print -quit)" ] \
    || fail "bounded lint left temporary worker state behind"
  pass "jobs=1 and jobs=2 preserve deterministic diagnostics, failures, cleanup bounds, and quiet telemetry"
}

test_worker_trees_stop_on_signal() {
  local tmp fakebin fixture jobs telemetry lint_tmp pid_file out_file telemetry_file
  local parent_pid shellcheck_pid i parent_rc survivor
  tmp=$(fm_test_tmproot fm-lint-signal)
  mkdir -p "$tmp"
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/good.sh"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
printf '%s\n' "$$" > "$FM_TEST_SHELLCHECK_PID"
trap 'exit 143' HUP INT TERM
while :; do
  sleep 1
done
SH
  chmod +x "$fakebin/shellcheck"

  for jobs in 1 2; do
    for telemetry in off on; do
      lint_tmp="$tmp/lint-$jobs-$telemetry"
      pid_file="$tmp/shellcheck-$jobs-$telemetry.pid"
      out_file="$tmp/output-$jobs-$telemetry"
      telemetry_file=
      mkdir -p "$lint_tmp"
      if [ "$telemetry" = on ]; then
        telemetry_file="$tmp/telemetry-$jobs.tsv"
      fi
      PATH="$fakebin:$PATH" TMPDIR="$lint_tmp" FM_LINT_JOBS="$jobs" \
        FM_LINT_TELEMETRY="$telemetry_file" FM_TEST_SHELLCHECK_PID="$pid_file" \
        "$LINT" "$fixture" > "$out_file" 2>&1 &
      parent_pid=$!
      i=0
      while [ "$i" -lt 500 ] && [ ! -s "$pid_file" ]; do
        kill -0 "$parent_pid" 2>/dev/null || break
        sleep 0.01
        i=$((i + 1))
      done
      [ -s "$pid_file" ] || {
        kill -TERM "$parent_pid" 2>/dev/null || true
        wait "$parent_pid" 2>/dev/null || true
        fail "jobs=$jobs telemetry=$telemetry did not start ShellCheck"
      }
      shellcheck_pid=$(cat "$pid_file")
      kill -TERM "$parent_pid" 2>/dev/null \
        || fail "jobs=$jobs telemetry=$telemetry parent could not be interrupted"
      parent_rc=0
      wait "$parent_pid" 2>/dev/null || parent_rc=$?
      survivor=0
      i=0
      while [ "$i" -lt 100 ] && kill -0 "$shellcheck_pid" 2>/dev/null; do
        sleep 0.01
        i=$((i + 1))
      done
      if kill -0 "$shellcheck_pid" 2>/dev/null; then
        survivor=1
        kill -KILL "$shellcheck_pid" 2>/dev/null || true
      fi
      [ "$parent_rc" -eq 143 ] \
        || fail "jobs=$jobs telemetry=$telemetry signal exit was $parent_rc, expected 143"
      [ "$survivor" -eq 0 ] \
        || fail "jobs=$jobs telemetry=$telemetry left ShellCheck running"
      [ -z "$(find "$lint_tmp" -mindepth 1 -maxdepth 1 -name 'fm-lint.*' -print -quit)" ] \
        || fail "jobs=$jobs telemetry=$telemetry left temporary worker state"
    done
  done
  pass "jobs=1 and jobs=2 stop complete worker trees with and without telemetry"
}

test_root_deadline_names_the_root_and_reaps_the_tree() {
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): root deadline kill check"
    return
  fi
  local tmp fakebin stub_log telemetry roots_log out rc
  local blocker ok sentinel_pid child_pid_file stub_pid_file child_pid stub_pid
  tmp=$(fm_test_tmproot fm-lint-bound-deadline)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_reactive_shellcheck "$fakebin"
  stub_log="$tmp/stub.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  child_pid_file="$tmp/child.pid"
  stub_pid_file="$tmp/stub.pid"
  blocker="$tmp/blocker.sh"
  ok="$tmp/ok.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$blocker"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ok"

  sleep 300 &
  sentinel_pid=$!
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
    FM_LINT_REQUIRE_BOUNDS=1 \
    FM_LINT_ROOT_SECONDS=1 FM_LINT_ROOT_GRACE=1 \
    FM_TEST_STUB_LOG="$stub_log" FM_TEST_CHILD_PID="$child_pid_file" \
    FM_TEST_STUB_PID="$stub_pid_file" FM_TEST_BLOCK_SECS=300 \
    "$LINT" --telemetry "$telemetry" "$ok" "$blocker" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a root pinned at the wall deadline unexpectedly passed"
  assert_contains "$out" "blocker.sh" "the timed-out root was not named"
  assert_contains "$out" "reason=timeout" "the timed-out root was not reported as a timeout"
  kill -0 "$sentinel_pid" 2>/dev/null \
    || fail "the lint deadline killed an unrelated sentinel process"
  kill -KILL "$sentinel_pid" 2>/dev/null || true
  wait "$sentinel_pid" 2>/dev/null || true
  if [ -s "$child_pid_file" ]; then
    child_pid=$(cat "$child_pid_file")
    kill -0 "$child_pid" 2>/dev/null \
      && fail "the blocked root's child survived the deadline kill"
  else
    fail "the blocked root never recorded its child pid"
  fi
  if [ -s "$stub_pid_file" ]; then
    stub_pid=$(cat "$stub_pid_file")
    kill -0 "$stub_pid" 2>/dev/null \
      && fail "the blocked root's ShellCheck process survived the deadline kill"
  else
    fail "the blocked root never recorded its ShellCheck pid"
  fi
  [ -f "$roots_log" ] || fail "the run kept no retained per-root sidecar"
  awk -F '\t' '$1 == "end" && $3 ~ /ok\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar lost the completed root's ok record"
  awk -F '\t' '$1 == "end" && $3 ~ /blocker\.sh$/ && $10 == "timeout" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar did not record the timed-out root by name"
  pass "a root pinned at the wall deadline fails by name, reaps its tree, and leaves the sentinel alive"
}

test_root_memory_limit_reports_a_named_death() {
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): memory-limit death check"
    return
  fi
  local tmp fakebin stub_log telemetry roots_log out rc hoarder ok
  local sentinel_pid
  tmp=$(fm_test_tmproot fm-lint-bound-memory)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_reactive_shellcheck "$fakebin"
  stub_log="$tmp/stub.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  hoarder="$tmp/hoarder.sh"
  ok="$tmp/ok.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$hoarder"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ok"

  # Control: with no memory limit the same allocator succeeds, so a memory
  # death below can only come from the enforced cap.
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
    FM_TEST_STUB_LOG="$stub_log" \
    "$LINT" --telemetry "$tmp/control.tsv" "$ok" "$hoarder" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "the allocator failed without any memory limit"$'\n'"$out"
  grep -q $'^meta\tbounds_enforced\t0$' "$tmp/control.roots.tsv" \
    || fail "the control run was not unbounded"
  awk -F '\t' '$1 == "end" && $3 ~ /hoarder\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$tmp/control.roots.tsv" || fail "the uncapped allocator root did not complete ok"

  # The hoarder stub allocates 512 MiB; under a 256 MiB address-space limit
  # the allocator is refused and the run must name the root, not survive.
  sleep 300 &
  sentinel_pid=$!
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
    FM_LINT_REQUIRE_BOUNDS=1 FM_LINT_ROOT_MEMORY_KIB=262144 \
    FM_TEST_STUB_LOG="$stub_log" \
    "$LINT" --telemetry "$telemetry" "$ok" "$hoarder" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a root killed by its memory limit unexpectedly passed"
  assert_contains "$out" "hoarder.sh" "the memory-limited root was not named"
  assert_contains "$out" "reason=memory" "the memory-limit death was not classified as memory"
  kill -0 "$sentinel_pid" 2>/dev/null \
    || fail "the memory-limit kill took an unrelated sentinel process with it"
  kill -KILL "$sentinel_pid" 2>/dev/null || true
  wait "$sentinel_pid" 2>/dev/null || true
  awk -F '\t' '$1 == "end" && $3 ~ /hoarder\.sh$/ && $10 == "memory" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar did not record the memory-limited root by name"
  awk -F '\t' '$1 == "end" && $3 ~ /ok\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the sidecar lost the clean root's record"
  pass "a root refused by its enforced memory limit fails by name with a memory reason"
}

test_memory_failure_is_not_retried_with_narrower_analysis() {
  local tmp fakebin fixture out rc log rss_kib require_bounds=0 mode
  local -a modes=(0)
  if fm_lint_bounds_supported; then
    require_bounds=1
    modes=(1 0)
  fi
  tmp=$(fm_test_tmproot fm-lint-memory-no-retry)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/teardown.sh"
  log="$tmp/flags.log"
  printf '#!/usr/bin/env bash\n# shellcheck source=lib.sh\nexit 0\n' > "$fixture"
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
follow=no
include=none
exclude=none
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
  case "$1" in
    --external-sources) follow=yes ;;
    --include=*) include=${1#--include=} ;;
    --exclude=*) exclude=${1#--exclude=} ;;
  esac
  shift
done
shift
printf '%s\t%s\t%s\n' "$follow" "$include" "$exclude" >> "$FM_TEST_PASS_LOG"
if [ "$follow" = yes ]; then
  printf 'shellcheck: Heap exhausted;\n' >&2
  exit 251
fi
exit 0
SH
  chmod +x "$fakebin/shellcheck"

  for mode in "${modes[@]}"; do
    : > "$log"
    rc=0
    out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS="$mode" \
      FM_TEST_PASS_LOG="$log" "$LINT" --telemetry "$tmp/fail.$mode.tsv" "$fixture" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "a cross-file memory failure passed on a clean own-file pass (bounded=$mode)"$'\n'"$out"
    assert_grep $'source_directives\t1' "$tmp/fail.$mode.tsv" "telemetry lost the root's source directive"
    [ "$(cat "$log")" = "$(printf 'yes\tSC1091,SC2034,SC2153,SC2154\tnone\nno\tnone\tSC1091,SC2034,SC2153,SC2154')" ] \
      || fail "the memory failure changed which passes ran or which codes they checked"$'\n'"$(cat "$log")"
    assert_contains "$out" "the cross-file pass on $fixture ran out of memory" \
      "the memory failure's pass was not named"
    assert_contains "$out" "does not mean the file is too big to lint" \
      "the memory failure note did not rule out file size"
    awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ && $9 == 251 && $10 == "memory" { found=1 } END { exit !found }' \
      "$tmp/fail.$mode.roots.tsv" || fail "the cross-file memory failure was not recorded as the root's result"
    rss_kib=$(awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ { print $11 }' "$tmp/fail.$mode.roots.tsv")
    if [ "$mode" -eq 1 ]; then
      assert_grep $'meta\tbounds_enforced\t1' "$tmp/fail.$mode.roots.tsv" \
        "the bounded run did not enforce bounds"
      case "$rss_kib" in ''|*[!0-9]*) fail "the two passes lost per-root RSS reporting: $rss_kib" ;; esac
    else
      assert_grep $'meta\tbounds_enforced\t0' "$tmp/fail.$mode.roots.tsv" \
        "the unbounded run unexpectedly enforced bounds"
      [ "$rss_kib" = unavailable ] || fail "the unbounded run unexpectedly reported RSS: $rss_kib"
    fi
  done

  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): real own-file finding beside a memory failure"
    return
  fi
  local real_shellcheck
  real_shellcheck=$(command -v shellcheck)
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  exec "$FM_REAL_SHELLCHECK" "$@"
fi
for arg in "$@"; do
  if [ "$arg" = --external-sources ]; then
    printf 'shellcheck: Heap exhausted;\n' >&2
    exit 251
  fi
done
exec "$FM_REAL_SHELLCHECK" "$@"
SH
  chmod +x "$fakebin/shellcheck"
  # shellcheck disable=SC2016 # The fixture intentionally contains an unexpanded parameter.
  printf '#!/usr/bin/env bash\nx=$1\nprintf "%%s\\n" $x\n' > "$fixture"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_REAL_SHELLCHECK="$real_shellcheck" \
    FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS="$require_bounds" \
    "$LINT" --telemetry "$tmp/finding.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a memory failure beside a real finding passed lint"$'\n'"$out"
  assert_contains "$out" "SC2086" "the own-file pass's real finding was lost behind the memory failure"
  awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ && $10 == "memory" { found=1 } END { exit !found }' \
    "$tmp/finding.roots.tsv" || fail "the memory failure did not outrank the finding as the root's reason"
  pass "a memory failure fails its root without a narrower retry and still reports the other pass's finding"
}

test_own_file_pass_spends_only_the_remaining_root_deadline() {
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): shared root deadline check"
    return
  fi
  local tmp fakebin fixture log out rc duration_ms
  tmp=$(fm_test_tmproot fm-lint-shared-deadline)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/teardown.sh"
  log="$tmp/attempts.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture"
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'
  exit 0
fi
for arg in "$@"; do
  if [ "$arg" = --external-sources ]; then
    printf 'cross-file\n' >> "$FM_TEST_ATTEMPT_LOG"
    sleep "$FM_TEST_FIRST_SECS"
    exit 0
  fi
done
printf 'own-file\n' >> "$FM_TEST_ATTEMPT_LOG"
sleep 60
exit 0
SH
  chmod +x "$fakebin/shellcheck"

  # A 3s cross-file pass leaves about 3s of the 6s deadline, so the own-file
  # pass is killed there; a fresh deadline would let the root run for about 9s.
  : > "$log"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS=1 \
    FM_LINT_ROOT_SECONDS=6 FM_LINT_ROOT_GRACE=1 \
    FM_TEST_ATTEMPT_LOG="$log" FM_TEST_FIRST_SECS=3 \
    "$LINT" --telemetry "$tmp/partial.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an own-file pass cut off by the root deadline unexpectedly passed"
  [ "$(cat "$log")" = "$(printf 'cross-file\nown-file')" ] \
    || fail "the root did not run each pass once"$'\n'"$(cat "$log")"
  assert_contains "$out" "the own-file pass on $fixture ended with reason=timeout" \
    "the own-file pass was not stopped by the root's remaining deadline"$'\n'"$out"
  duration_ms=$(awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ { print $8 }' "$tmp/partial.roots.tsv")
  [ "$duration_ms" -lt 8000 ] \
    || fail "the two passes together exceeded the root deadline, its whole-second rounding, and grace: ${duration_ms}ms"
  awk -F '\t' '$1 == "end" && $3 ~ /teardown\.sh$/ && $10 == "timeout" { found=1 } END { exit !found }' \
    "$tmp/partial.roots.tsv" || fail "the cut-off own-file pass was not recorded as a timeout"

  pass "the own-file pass runs only within the time the cross-file pass left in its root's deadline"
}

test_memory_evidence_outranks_findings_and_signal_reasons() {
  local tmp fakebin roots_log out rc name reason bounded
  local -a roots modes
  tmp=$(fm_test_tmproot fm-lint-memory-evidence)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_reactive_shellcheck "$fakebin"
  roots=()
  for name in oom-exit1 oom-heap oom-kill oom-text-findings; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/$name.sh"
    roots+=("$tmp/$name.sh")
  done
  modes=(0)
  if fm_lint_bounds_supported; then
    modes+=(1)
  fi

  # A memory death reports memory whether the runtime exits 1 with a
  # program-prefixed OOM error, exits with GHC's heap-exhaustion status, or is
  # SIGKILLed after printing OOM text; a findings root whose echoed source line
  # merely quotes "out of memory" stays findings.
  for bounded in "${modes[@]}"; do
    roots_log="$tmp/lint.$bounded.roots.tsv"
    rc=0
    if [ "$bounded" = 1 ]; then
      out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 FM_LINT_REQUIRE_BOUNDS=1 \
        "$LINT" --telemetry "$tmp/lint.$bounded.tsv" "${roots[@]}" 2>&1) || rc=$?
    else
      out=$(PATH="$fakebin:$PATH" FM_LINT_JOBS=1 \
        "$LINT" --telemetry "$tmp/lint.$bounded.tsv" "${roots[@]}" 2>&1) || rc=$?
    fi
    [ "$rc" -ne 0 ] || fail "memory deaths unexpectedly passed (bounded=$bounded)"
    for name in oom-exit1 oom-heap oom-kill oom-text-findings; do
      reason=$(awk -F '\t' -v root="/$name.sh" \
        '$1 == "end" && substr($3, length($3) - length(root) + 1) == root { print $10 }' \
        "$roots_log")
      case "$name" in
        oom-text-findings)
          [ "$reason" = findings ] \
            || fail "$name was classified '$reason', expected findings (bounded=$bounded)"$'\n'"$out"
          ;;
        *)
          [ "$reason" = memory ] \
            || fail "$name was classified '$reason', expected memory (bounded=$bounded)"$'\n'"$out"
          ;;
      esac
    done
  done
  pass "explicit memory evidence outranks findings and signal reasons (modes: ${modes[*]})"
}

test_source_excerpt_with_oom_text_stays_findings() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): OOM-text source excerpt check"
    return
  fi
  local tmp fixture out rc reason
  tmp=$(fm_test_tmproot fm-lint-oom-text-excerpt)
  fixture="$tmp/excerpt.sh"
  # The finding's echoed source excerpt reads like a runtime OOM error; the
  # root still exits with ordinary findings and must be reported as findings.
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
x=$1
shellcheck: out of memory $x
SH
  rc=0
  out=$("$LINT" --telemetry "$tmp/lint.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "a root with an ordinary finding exited $rc, expected 1"$'\n'"$out"
  assert_contains "$out" "shellcheck: out of memory" "the source excerpt was not echoed with the finding"
  assert_contains "$out" "SC2086" "the ordinary finding was not reported"
  reason=$(awk -F '\t' '$1 == "end" && $3 ~ /excerpt\.sh$/ { print $10 }' "$tmp/lint.roots.tsv")
  [ "$reason" = findings ] \
    || fail "a source excerpt quoting OOM text was classified '$reason', expected findings"$'\n'"$out"

  # A root whose path contains OOM words and cannot be opened fails with an
  # ordinary file error that names the path on stderr; it is an error, not a
  # memory death.
  rc=0
  out=$("$LINT" --telemetry "$tmp/missing.tsv" "$tmp/out of memory.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing root unexpectedly passed"$'\n'"$out"
  assert_contains "$out" "out of memory.sh" "the missing root's file error did not name its path"
  reason=$(awk -F '\t' '$1 == "end" && $3 ~ /out of memory\.sh$/ { print $10 }' "$tmp/missing.roots.tsv")
  case "$reason" in
    error:*) ;;
    *) fail "a missing root named with OOM words was classified '$reason', expected error"$'\n'"$out" ;;
  esac
  pass "OOM words in a source excerpt or a root path never classify a root as memory"
}

test_require_bounds_refuses_when_enforcement_is_missing() {
  local tmp fakebin stub_log fixture out rc lone_dir
  tmp=$(fm_test_tmproot fm-lint-require-bounds)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_shellcheck "$fakebin" "$tmp/stub.log"
  stub_log="$tmp/stub.log"
  fixture="$tmp/clean.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture"

  # A script copied without its sibling watchdog library cannot enforce the
  # wall deadline, so a required-bounds run must refuse before ShellCheck.
  lone_dir="$tmp/lone"
  mkdir -p "$lone_dir"
  cp "$LINT" "$lone_dir/fm-lint.sh"
  chmod +x "$lone_dir/fm-lint.sh"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=1 \
    "$lone_dir/fm-lint.sh" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a watchdog-less run under REQUIRE_BOUNDS exited $rc, expected 2"
  assert_contains "$out" "fm-timeout-lib.sh" "the refusal did not name the missing watchdog library"
  assert_contains "$out" "refusing to lint uncapped" "the refusal did not explain itself"
  [ ! -s "$stub_log" ] \
    || fail "a watchdog-refused run still invoked ShellCheck"

  if ( ulimit -v 65536 ) 2>/dev/null; then
    # The host accepts the memory limit, so a required-bounds run proceeds and
    # still lints the root.
    rc=0
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=1 \
      "$LINT" "$fixture" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] || fail "an enforceable bounded run was refused"$'\n'"$out"
    [ -s "$stub_log" ] || fail "an enforceable bounded run never invoked ShellCheck"
  else
    # The host rejects the address-space limit outright (macOS), so the run
    # must refuse by name rather than lint uncapped.
    rc=0
    out=$(PATH="$fakebin:$PATH" FM_LINT_REQUIRE_BOUNDS=1 \
      "$LINT" "$fixture" 2>&1) || rc=$?
    [ "$rc" -eq 2 ] || fail "an unenforceable memory limit under REQUIRE_BOUNDS exited $rc, expected 2"
    assert_contains "$out" "FM_LINT_ROOT_MEMORY_KIB" \
      "the refusal did not name the unenforceable memory limit"
    assert_contains "$out" "refusing to lint uncapped" "the refusal did not explain itself"
    [ ! -s "$stub_log" ] \
      || fail "a bound-refused run still invoked ShellCheck"
  fi
  pass "FM_LINT_REQUIRE_BOUNDS refuses missing enforcement and proceeds when enforceable"
}

test_pinned_shellcheck_memory_limit() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): pinned memory-envelope check"
    return
  fi
  if ! fm_lint_bounds_supported; then
    pass "SKIP (host cannot enforce the bounded envelope): pinned memory-envelope check"
    return
  fi
  local tmp telemetry roots_log out rc fixture
  tmp=$(fm_test_tmproot fm-lint-pinned-memory)
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  fixture="$tmp/small.sh"
  printf '#!/usr/bin/env bash\nprintf ok\n' > "$fixture"

  # The pinned ShellCheck must start and lint under the configured memory
  # limit - this is what proves the address-space cap leaves GHC enough head
  # room instead of discovering the conflict mid-partition in CI.
  rc=0
  out=$(FM_LINT_REQUIRE_BOUNDS=1 "$LINT" \
    --telemetry "$telemetry" "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "pinned ShellCheck did not lint under the default memory limit"$'\n'"$out"
  grep -q $'^meta\tbounds_enforced\t1$' "$roots_log" \
    || fail "the sidecar did not record enforced bounds"
  grep -q $'^meta\troot_memory_limit_kib\t12582912$' "$roots_log" \
    || fail "the sidecar did not record the applied memory limit"
  awk -F '\t' '$1 == "end" && $3 ~ /small\.sh$/ && $10 == "ok" { found=1 } END { exit !found }' \
    "$roots_log" || fail "the pinned root did not complete ok under the memory limit"

  # A limit below the pinned binary's own mapped size must bind the same
  # pinned root: it is refused or killed and named, never silently uncapped.
  # GHC shrinks its heap reservation to fit a larger cap, so a small file can
  # still lint under a few hundred MiB; only a cap under the binary itself
  # binds on every Linux architecture.
  rc=0
  out=$(FM_LINT_REQUIRE_BOUNDS=1 FM_LINT_ROOT_MEMORY_KIB=8192 \
    "$LINT" --telemetry "$tmp/tiny.tsv" "$fixture" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "pinned ShellCheck ignored an 8 MiB address-space limit"
  assert_contains "$out" "small.sh" "the memory-bound pinned root was not named"
  awk -F '\t' '$1 == "end" && $3 ~ /small\.sh$/ && $10 != "ok" && $10 != "findings" { found=1 } END { exit !found }' \
    "$tmp/tiny.roots.tsv" || fail "the over-limit pinned root was not recorded as an abnormal end"$'\n'"$out"
  pass "the pinned ShellCheck both respects and survives under the memory envelope"
}

test_sidecar_result_exit_reflects_final_status() {
  local tmp fakebin log telemetry roots_log out rc
  tmp=$(fm_test_tmproot fm-lint-sidecar-result)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests" "$tmp/repo/.github/workflows"
  cp "$LINT" "$tmp/repo/bin/fm-lint.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$tmp/repo/bin/fm-timeout-lib.sh"
  cat > "$tmp/repo/bin/fm-lint-workflows.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/bin/backends/noop.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/tests/noop.test.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  printf '#!/usr/bin/env bash\nbd close fm-example\n' > "$tmp/repo/bin/direct-beads.sh"
  chmod +x "$tmp/repo/bin/fm-lint.sh" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  # Every ShellCheck root passes, then the backend-purity check fails the run:
  # the retained records must carry that final status, not the clean lint exit.
  rc=0
  out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" \
    "$tmp/repo/bin/fm-lint.sh" --telemetry "$telemetry" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "a backend-purity failure did not fail the lint run (exit $rc)"$'\n'"$out"
  assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
    "the run did not report its backend-purity failure"
  grep -q $'^meta\tresult_exit\t1$' "$roots_log" \
    || fail "the sidecar recorded the pre-check status instead of the final exit"
  grep -q $'^result_exit\t1$' "$telemetry" \
    || fail "telemetry recorded the pre-check status instead of the final exit"
  pass "the roots sidecar and telemetry record the run's final exit status"
}

test_roots_sidecar_records_per_root_lifecycle() {
  local tmp fakebin stub_log telemetry roots_log out rc
  local alpha beta gamma
  tmp=$(fm_test_tmproot fm-lint-roots-log)
  fakebin=$(fm_fakebin "$tmp")
  fm_lint_stub_shellcheck "$fakebin" "$tmp/stub.log"
  stub_log="$tmp/stub.log"
  telemetry="$tmp/lint.tsv"
  roots_log="$tmp/lint.roots.tsv"
  alpha="$tmp/alpha.sh"; beta="$tmp/beta.sh"; gamma="$tmp/gamma.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$alpha"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$beta"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$gamma"

  rc=0
  out=$(PATH="$fakebin:$PATH" FM_TEST_STUB_LOG="$stub_log" \
    "$LINT" --telemetry "$telemetry" "$alpha" "$beta" "$gamma" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a clean bounded run failed"$'\n'"$out"
  [ -f "$roots_log" ] || fail "the run wrote no per-root sidecar beside telemetry"
  grep -q $'^format\tfm-lint-roots-v1$' "$roots_log" \
    || fail "the sidecar is missing its format header"
  grep -q $'^meta\tbounds_enforced\t0$' "$roots_log" \
    || fail "the sidecar did not record the unenforced bounds state"
  grep -q $'^meta\ttiming_mechanism\tnone$' "$roots_log" \
    || fail "the sidecar did not record the timing mechanism"
  grep -q $'^meta\troot_deadline_seconds\tunbounded$' "$roots_log" \
    || fail "the sidecar did not record the unbounded deadline state"
  grep -q $'^meta\troot_memory_limit_kib\tunbounded$' "$roots_log" \
    || fail "the sidecar did not record the unbounded memory state"
  grep -q $'^meta\troots_completed\t3$' "$roots_log" \
    || fail "the sidecar did not count three completed roots"
  [ "$(grep -c '^begin' "$roots_log")" -eq 3 ] \
    || fail "the sidecar did not log a begin record per root"
  [ "$(awk -F '\t' '$1 == "end" && $10 == "ok" { n++ } END { print n + 0 }' "$roots_log")" -eq 3 ] \
    || fail "the sidecar did not log an ok end record per root"
  [ "$(awk -F '\t' '$1 == "end" && ($8 == "" || $8 !~ /^[0-9]+$/) { n++ } END { print n + 0 }' "$roots_log")" -eq 0 ] \
    || fail "an end record is missing its exit status"
  pass "the retained sidecar records each root's lifecycle with a mode, reason, and duration"
}

test_seeded_module_boundary_parity() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): seeded source-boundary parity check"
    return
  fi
  local tmp adapter dispatcher dep owner test_root out rc
  tmp=$(fm_test_tmproot fm-lint-parity)
  adapter="$tmp/adapter.sh"
  dispatcher="$tmp/dispatcher.sh"
  dep="$tmp/owner-dep.sh"
  owner="$tmp/owner.sh"
  test_root="$tmp/test-local.sh"

  cat > "$adapter" <<'SH'
#!/usr/bin/env bash
adapter_bad() {
  rm $1
}
SH
  cat > "$dispatcher" <<SH
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "$adapter"
dispatcher_bad() {
  local a= b=
  printf '%s\n' "\$a\$b"
}
SH
  cat > "$dep" <<'SH'
#!/usr/bin/env bash
owner_dependency_value=ok
SH
  cat > "$owner" <<SH
#!/usr/bin/env bash
# shellcheck source=$dep
. "$dep"
owner_bad() {
  printf '%s\n' "\$owner_dependency_value"
  cd "\$1"
}
SH
  cat > "$test_root" <<SH
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "$owner"
test_local_bad() {
  local output=\$(printf ok)
  printf '%s\n' "\$output"
}
SH

  rc=0
  out=$(FM_LINT_JOBS=2 "$LINT" "$dispatcher" "$adapter" "$owner" "$test_root" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "seeded module-boundary defects unexpectedly passed"
  assert_contains "$out" "SC1007" "representative dispatcher defect was hidden"
  assert_contains "$out" "SC2086" "representative canonical adapter defect was hidden"
  assert_contains "$out" "SC2164" "representative production-owner defect was hidden"
  assert_contains "$out" "SC2155" "representative test-local defect was hidden"
  assert_not_contains "$out" "SC2154 (" "the production owner lost source-aware dependency context"
  [ "$(printf '%s\n' "$out" | grep -Fc 'SC2086 (info)')" -eq 1 ] \
    || fail "the dispatcher boundary re-imported the adapter diagnostic"
  [ "$(printf '%s\n' "$out" | grep -Fc 'SC2164 (warning)')" -eq 1 ] \
    || fail "the test boundary re-imported the production-owner diagnostic"
  pass "seeded dispatcher, adapter, production-owner, and test-local diagnostics preserve parity"
}

test_now_ms_accepts_any_decimal_separator
test_help_reports_the_complete_interface
test_list_files_reports_the_shell_inventory
test_canonical_partitions_preserve_full_lint
test_fast_mode_disables_extended_analysis
test_ci_defaults_to_full_analysis
test_ci_rejects_explicit_fast_mode
test_fast_mode_catches_a_real_lint_defect
test_pins_an_explicit_version
test_installer_retries_transient_download_failure
test_installer_skips_download_when_pinned_binary_is_present
test_installer_selects_platform_archive_url_and_checksum
test_installer_rejects_wrong_checksum
test_installer_falls_back_to_shasum
test_installer_prefers_sha256sum_over_shasum
test_installer_rejects_unsupported_platform
test_missing_shellcheck_fails_closed
test_rejects_wrong_shellcheck_version
test_catches_a_real_lint_defect
test_rejects_direct_beads_cli_invocations
test_rejects_direct_beads_cli_in_explicit_core_path
test_source_boundary_rejects_test_edges_into_production
test_killed_pass_names_its_cause
test_listed_root_defers_only_its_own_file_pass_outside_bounds
test_ignores_ambient_shellcheck_opts
test_clean_fixture_passes
test_jobs_are_deterministic_and_complete
test_worker_trees_stop_on_signal
test_root_deadline_names_the_root_and_reaps_the_tree
test_root_memory_limit_reports_a_named_death
test_memory_failure_is_not_retried_with_narrower_analysis
test_own_file_pass_spends_only_the_remaining_root_deadline
test_memory_evidence_outranks_findings_and_signal_reasons
test_source_excerpt_with_oom_text_stays_findings
test_require_bounds_refuses_when_enforcement_is_missing
test_pinned_shellcheck_memory_limit
test_sidecar_result_exit_reflects_final_status
test_roots_sidecar_records_per_root_lifecycle
test_seeded_module_boundary_parity
test_changed_mode_lints_only_the_changed_file
test_ci_forces_full_lint_even_with_empty_diff
test_main_branch_forces_full_lint
test_explicit_path_bypasses_changed_logic
test_timing_summary_reads_any_decimal_separator
test_non_dot_decimal_locale_finishes
test_private_mode_never_continues_as_owner
test_zero_changed_files_exits_clean
test_list_files_respects_changed_mode
test_changed_mode_runs_both_passes
test_changed_mode_invokes_shellcheck_once_per_pass_per_root
test_ci_runs_both_passes
test_main_branch_runs_both_passes
test_merge_base_less_runs_both_passes
test_explicit_path_runs_both_passes
test_fast_mode_on_a_local_branch_keeps_source_following
test_changed_mode_reports_cross_file_codes_like_explicit_paths
test_changed_flag_runs_both_passes_in_ci
test_changed_flag_upgrades_when_lint_definition_changes
test_changed_flag_upgrades_when_a_sourced_helper_changes
test_changed_flag_upgrades_when_a_sourced_helper_is_deleted
test_changed_flag_upgrades_when_a_sourced_helper_is_renamed
test_changed_flag_upgrades_when_a_lint_definition_is_renamed
test_empty_changed_partition_is_a_successful_noop
test_cross_file_codes_cover_every_no_source_code
