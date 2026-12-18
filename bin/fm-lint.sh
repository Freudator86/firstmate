#!/usr/bin/env bash
# fm-lint.sh - the single owner of firstmate's lint definition.
#
# Runs its file set with ShellCheck's default severity, ambient configuration
# disabled, and one exact ShellCheck version. CI selects canonical partitions;
# no-mistakes invokes the context-selected default, so both use this owner
# without duplicating lint configuration.
#
# Every root is analyzed in two ShellCheck passes, in every mode except --fast:
#   cross-file  --external-sources --extended-analysis=false, restricted with
#               --include to SC1091, SC2034, SC2153, and SC2154: the missing
#               source and unused, misspelled, and undefined variable codes,
#               which only a view of every sourced library can decide and
#               which do not use dataflow.
#   own-file    no --external-sources, full dataflow, those four codes
#               excluded: every other check, including unreachable code and
#               never-invoked functions, on the file's own text.
# One combined run would follow every source and run whole-program dataflow
# over all of it. ShellCheck re-inlines a file at every source site, and its
# dataflow memory grows with statements times distinct variables, so that
# combined run needed more than 8 GB on the heaviest roots; each half alone
# stays near 1 GB there. The split gives up one check: unreachable code after
# a call to a sourced function that always exits, which needs dataflow across
# a source boundary. A function that only a sourced library calls is flagged
# by the own-file pass and takes `# shellcheck disable=SC2329 # <who calls it>`.
# Both passes always run, a finding or failure in either fails the root, and
# neither is a fallback for the other. The explicit --fast mode is local-only
# and runs the single source-following pass with dataflow disabled and every
# code enabled.
#
# Tests stop source analysis at imported production modules because every
# production shell is analyzed separately as a canonical root.
# The source-boundary check enforces that, without running ShellCheck: a test
# root may not follow a source into a bin/*.sh or bin/backends/*.sh root. It
# reads sources the way ShellCheck 0.11 --external-sources does, including
# directive-less ones such as `. "$ROOT/bin/x.sh"`, which ShellCheck follows
# silently by dropping the leading variable. Such edges multiplied single test
# roots past 10 GB under the combined run and still multiply what the
# cross-file pass parses. Mark the edge `# shellcheck source=/dev/null`; a test
# that needs a library for context (settings it reads) may follow it once,
# through an explicit directive noted "Followed once for context".
#
# A pass that ends in a memory failure or a kill signal, which is how a memory
# cap ends it, fails the root with a note naming the cause, so it is not
# mistaken for a file too big to lint: the cross-file pass names the bytes and
# the repeated sources it analyzed, and the own-file pass names the file's own
# size. Nothing is retried with narrower analysis. The one disclosed exception
# is OWN_FILE_CI_ONLY_ROOTS below: roots whose own-file pass needs more memory
# on their own text than a host capping ShellCheck near 3 GB allows. Outside a
# required-bounds run, a memory failure or kill of that pass on a listed root
# is reported as own-file-deferred and does not fail the run, because CI runs
# the pass under its enforced bounds; under FM_LINT_REQUIRE_BOUNDS=1 the same
# result fails. The cross-file pass is never deferred.
#
# The default (no explicit-path) path also runs bin/fm-lint-workflows.sh so a
# malformed GitHub workflow, including a self-broken ci.yml, fails locally
# before merge instead of only failing to run as CI.
#
# With no explicit paths, the file set depends on context:
#   - In CI without --changed, on the main branch, or when no merge-base
#     against origin/main (or local main) can be found, it lints the full
#     canonical set: bin/*.sh bin/backends/*.sh tests/*.sh. Main-push CI and
#     any run that changes lint tooling keep this full gate.
#   - --changed (CI pull requests) lints only the canonical-set files changed
#     since the merge-base. If a lint-definition
#     file changed (including a delete or rename of fm-lint.sh,
#     fm-lint-workflows.sh, a pinned installer, or fm-timeout-lib.sh), or a
#     changed, deleted, or renamed file is sourced by another canonical script
#     (via `# shellcheck source=` on the merge-base tree), selection upgrades
#     to the full canonical set.
#   - Otherwise (an ordinary local branch with a real merge-base, including
#     the no-mistakes lint step) it lints only the canonical-set files changed
#     since that merge-base, including uncommitted local edits, via plain
#     local `git diff` (no network, no `gh`), with the same two upgrades. A
#     branch with zero matching changed files skips ShellCheck and prints a
#     "no changed lint targets" note, then still runs the backend-purity and
#     source-boundary checks and validates workflows.
# Explicit paths always bypass this file-set selection and lint exactly the
# given paths, matching the same config, without the workflow YAML check.
# Explicit core bin/ and bin/backends/ scripts still receive the
# backend-purity check, and explicit tests/ scripts the source-boundary
# check. The backend-purity check rejects direct Beads CLI
# invocations in the core bin/ and bin/backends/ scripts so every configured
# backlog backend follows the same tasks-axi lifecycle path.
#
# Lint defaults to two concurrency-limited workers over two stable logical
# shards, and each worker runs ONE canonical root at a time, one ShellCheck
# process per pass, so a run holds at most JOBS concurrent ShellCheck
# processes. Diagnostics replay in stable shard/root order, cross-file pass
# first. FM_LINT_JOBS=1 changes concurrency, not diagnostics or exit selection.
# --partition <k>of<n> splits the selected inventory across n CI runners,
# each with those same concurrency-limited workers. Partitions of the full
# canonical set are complete, disjoint, and byte-weight balanced; --list-files
# exposes their actual roots. --changed --partition splits only the changed
# roots the same way, and an empty partition is a successful no-op for
# ShellCheck while still running workflow lint, backend-purity, and
# source-boundary checks. Partition mode does not accept --fast or explicit
# paths. Each partition also runs those checks, keeping either invocation
# independently useful.
#
# With FM_LINT_REQUIRE_BOUNDS=1, which CI sets, every per-root ShellCheck
# process runs under an enforced envelope: a wall deadline
# (FM_LINT_ROOT_SECONDS, default 1200) that both passes of a root share, a
# terminate-then-kill cleanup grace (FM_LINT_ROOT_GRACE, default 5), and a
# per-process address-space limit
# (FM_LINT_ROOT_MEMORY_KIB, default 12582912 = 12 GiB of virtual address
# space per analysis process). The sizing rationale lives beside
# ROOT_MEMORY_KIB below. This is not a resident-memory ceiling;
# check aggregate runner RSS in CI. The watchdog uses the shared
# bin/fm-timeout-lib.sh group-kill pattern, so a deadline or an interrupt
# removes the owned process group. Bounds mode proves the watchdog can
# actually bound a probe command and that the host accepts the memory limit
# BEFORE any root starts; when either check fails the run refuses with a
# named error, so a required-bounds run never lints uncapped. Without
# FM_LINT_REQUIRE_BOUNDS (a local developer lint, where hosts like macOS
# cannot apply the address-space limit at all) each root still runs its
# passes in separate ShellCheck processes with identical diagnostics, just
# unbounded. The own-file pass gets only the time the cross-file pass left in
# the root's deadline, rounded up to a whole second; with none left it does
# not start and the root ends as a timeout.
#
# Per-root evidence is incremental: workers append begin/end records (root,
# mode, shard, start, end, duration, final exit status, reason, peak RSS when
# measured, and a constant 1 kept for format stability, since every root's
# first pass follows sources) to a roots log
# as each root completes, so a mid-run kill still leaves the completed record
# and names the root in flight as begun-but-unfinished. One record covers both
# passes: the peak RSS is the larger pass's, and the reason is the first
# abnormal pass's, else findings, else own-file-deferred, else ok. With
# --telemetry the log is retained at
# <telemetry-without-.tsv>.roots.tsv (or <telemetry>.roots.tsv if there is no
# .tsv suffix); otherwise it lives only in the
# run's scratch dir. Reason values are ok, findings, own-file-deferred,
# timeout, memory, signal:<sig>, limit-unavailable, or error:<rc>.
# Memory requires process-level evidence (a GHC exhaustion status or runtime
# error on stderr), not an echoed source excerpt or an OOM phrase in a
# filename. In partition mode begin/end
# lines also stream to stderr, and an abnormal root end is always reported
# there.
#
# Optional quiet telemetry writes one bounded TSV snapshot of content and source
# graph identity, wall/CPU/RSS, shard load, and competing ShellCheck processes.
# source_followed_directives counts the selected roots' directives that name a
# followed target.
#
# Usage:
#   fm-lint.sh                         lint the context-selected file set (see above)
#   fm-lint.sh --fast [path]...       local lint with extended analysis disabled
#   fm-lint.sh <path>...               lint explicit roots with the same config
#   fm-lint.sh --jobs <1|2> [path]...  override concurrent worker count
#   fm-lint.sh --partition <k>of<n>     lint one canonical CI partition
#   fm-lint.sh --changed ...            lint changed canonical roots (sourced helpers and lint-definition files upgrade to the full set)
#   fm-lint.sh --telemetry <path> ...  write a quiet metrics snapshot
#   fm-lint.sh --required-version      print the ShellCheck pin
#   fm-lint.sh --list-files            print the file set that would be linted
#   fm-lint.sh --help                  print this usage
set -u

REQUIRED_SHELLCHECK=0.11.0
# The codes only a view of every sourced library can decide. The cross-file
# pass checks exactly these; the own-file pass excludes exactly these.
CROSS_FILE_CODES=SC1091,SC2034,SC2153,SC2154
# Roots whose own-file pass may be deferred to CI outside a required-bounds
# run; the header owns the rule. Each exceeded a 3 GiB resident cap on its own
# text with no source followed (koalaman/shellcheck#3442) and passes under
# CI's bounds. A root belongs here only on that measured evidence, never to
# make a failing lint pass.
OWN_FILE_CI_ONLY_ROOTS='bin/fm-spawn.sh tests/fm-procevent.test.sh'
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SELF="$SELF_DIR/fm-lint.sh"
ROOT="$(cd "$SELF_DIR/.." && pwd -P)"
cd "$ROOT" || exit 1

# The sibling timeout library supplies the shared group-kill watchdog that
# bounds each root when FM_LINT_REQUIRE_BOUNDS=1 requires it; without the
# library a required-bounds run refuses in preflight rather than lint uncapped.
if [ -r "$SELF_DIR/fm-timeout-lib.sh" ]; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SELF_DIR/fm-timeout-lib.sh"
fi

FM_LINT_WORKER_RUN_PID=
FM_LINT_SOURCE_PASS_ARGS=()
FM_LINT_OWN_FILE_ARGS=()
# shellcheck disable=SC2329 # Registered by the private worker's signal traps.
fm_lint_worker_stop() {
  [ -n "$FM_LINT_WORKER_RUN_PID" ] || return 0
  kill "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  wait "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  FM_LINT_WORKER_RUN_PID=
}

# EPOCHREALTIME's decimal separator follows the locale - ".", ",", or the
# Arabic "٫" - so the two digit runs are split on whatever separates them. An
# arithmetic error here would abort a private worker mode and fall through into
# a full owner run that spawns workers again.
fm_lint_now_ms() {
  local raw=${EPOCHREALTIME:-} seconds micros
  seconds=${raw%%[!0-9]*}
  micros=${raw##*[!0-9]}
  if [ -n "$seconds" ] && [ -n "$micros" ] && [ "$seconds" != "$raw" ]; then
    micros="${micros}000"
    printf '%s\n' "$((10#$seconds * 1000 + 10#${micros:0:3}))"
  else
    printf '%s\n' "$(($(date +%s) * 1000))"
  fi
}

# Names are listed only for signal numbers that agree on Linux and macOS; any
# other number reports itself.
fm_lint_signal_name() {  # <signal-number>
  case "$1" in
    1) printf 'HUP\n' ;; 2) printf 'INT\n' ;; 3) printf 'QUIT\n' ;;
    6) printf 'ABRT\n' ;; 8) printf 'FPE\n' ;; 9) printf 'KILL\n' ;;
    11) printf 'SEGV\n' ;; 13) printf 'PIPE\n' ;; 14) printf 'ALRM\n' ;;
    15) printf 'TERM\n' ;; 24) printf 'XCPU\n' ;; 25) printf 'XFSZ\n' ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# Peak RSS of a finished root process: GNU time writes max_rss_kib=<KiB> while
# BSD time -l writes "maximum resident set size" in bytes.
fm_lint_root_rss() {  # <rss-file>
  local file=$1 kib
  kib=$(awk '
    /^max_rss_kib=/ { value = substr($0, 13) + 0; found = 1 }
    /maximum resident set size/ { value = int($1 / 1024); found = 1 }
    END { if (found) print value }
  ' "$file" 2>/dev/null)
  printf '%s\n' "${kib:-unavailable}"
}

fm_lint_max_root_rss() {  # <rss-kib> <rss-kib>
  local first=$1 second=$2
  case "$first" in ''|unavailable|*[!0-9]*) printf '%s\n' "$second"; return ;; esac
  case "$second" in ''|unavailable|*[!0-9]*) printf '%s\n' "$first"; return ;; esac
  if [ "$first" -gt "$second" ]; then
    printf '%s\n' "$first"
  else
    printf '%s\n' "$second"
  fi
}

# Map a root's exit status onto the reported reason vocabulary without
# pretending every signal or nonzero exit is a memory kill: only process-level
# memory-failure evidence earns the memory reason - GHC's heap-exhaustion
# status 251, or a complete runtime memory-error line on the root's stderr -
# and that evidence is checked before a generic findings or signal reason.
# Diagnostics and their echoed source excerpts are on stdout and never count,
# and each stderr form is matched whole to its line end, so a root path that
# merely contains OOM words inside a file error never counts either.
fm_lint_classify_root() {  # <rc> <root-stderr-file>
  local rc=$1 err=$2
  case "$rc" in
    0) printf 'ok\n'; return 0 ;;
    97) printf 'limit-unavailable\n'; return 0 ;;
    251) printf 'memory\n'; return 0 ;;
  esac
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] && [ "$rc" = 124 ]; then
    printf 'timeout\n'; return 0
  fi
  if grep -qE '^[^[:space:]:]+: (out of memory \(requested [0-9]+ bytes\)|Heap exhausted;)$|: resource exhausted \((Cannot allocate memory|out of memory)\)$' "$err" 2>/dev/null; then
    printf 'memory\n'; return 0
  fi
  if [ "$rc" = 1 ]; then
    printf 'findings\n'; return 0
  fi
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ]; then
    case "$rc" in
      137)
        # The perl watchdog exits 124 on its own bound, so a bare 137 is a real
        # SIGKILL of the child; GNU/BSD timeout instead report 137 when their
        # configured kill had to fire at the bound.
        if [ "${FM_LINT_INTERNAL_BOUNDED:-}" = perl ]; then
          printf 'signal:KILL\n'; return 0
        fi
        printf 'timeout\n'; return 0
        ;;
    esac
  fi
  case "$rc" in
    ''|*[!0-9]*) printf 'error\n' ;;
    *)
      if [ "$rc" -gt 128 ]; then
        printf 'signal:%s\n' "$(fm_lint_signal_name "$((rc - 128))")"
      else
        printf 'error:%s\n' "$rc"
      fi
      ;;
  esac
}

# Read the source edges ShellCheck 0.11 --external-sources follows, from the
# repository root as ShellCheck runs here: a `# shellcheck source=` directive
# names the target; without one, ShellCheck keeps the literal text after the
# last expansion, so `. "$ROOT/bin/x.sh"` follows bin/x.sh. Only targets that
# exist count, and quoted strings and heredoc bodies are not commands.
#   boundary <path>...  one line per test edge into a production lint root
#   weight <root>       bytes<TAB>inlined-sites<TAB>largest repeats, inlining
#                       at every site and guarding only recursion, as ShellCheck does
fm_lint_source_scan() {  # <boundary|weight> <path>...
  "${PERL_BIN:-${FM_LINT_PERL_BIN:-perl}}" - "$@" <<'PERL'
use strict;
use warnings;
my $mode = shift @ARGV;
my $context_note = 'Followed once for context';
my %cache;

sub mask_line {
  my ($line, $state) = @_;
  my $out = '';
  pos($line) = 0;
  while (pos($line) < length($line)) {
    if ($state eq "'") {
      if ($line =~ /\G([^']+)/gc) { $out .= 'X' x length($1) }
      elsif ($line =~ /\G'/gc) { $state = ''; $out .= "'" }
    } elsif ($state eq '"') {
      if ($line =~ /\G([^"\\]+)/gc) { $out .= 'X' x length($1) }
      elsif ($line =~ /\G(\\.?)/gc) { $out .= 'X' x length($1) }
      elsif ($line =~ /\G"/gc) { $state = ''; $out .= '"' }
    } else {
      if ($line =~ /\G([^'"\\#]+)/gc) { $out .= $1 }
      elsif ($line =~ /\G\\./gc) { $out .= 'XX' }
      elsif ($line =~ /\G\\/gc) { $out .= '\\' }
      elsif ($line =~ /\G(['"])/gc) { $state = $1; $out .= $1 }
      elsif ($line =~ /\G#/gc) {
        my $at = pos($line) - 1;
        last if $at == 0 || substr($line, $at - 1, 1) =~ /[ \t;&|(]/;
        $out .= '#';
      }
    }
  }
  return ($out, $state);
}

sub literal_tail {
  my ($arg) = @_;
  if (length($arg) >= 2 && $arg =~ /^'(.*)'$/s) { return ($1, 'literal') }
  $arg = $1 if length($arg) >= 2 && $arg =~ /^"(.*)"$/s;
  my $last = -1;
  while ($arg =~ /\$\{[^}]*\}|\$\([^)]*\)|\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9@*#?\$!-]|`[^`]*`/g) {
    $last = pos($arg);
  }
  return ($arg, 'literal') if $last < 0;
  (my $tail = substr($arg, $last)) =~ s{^/+}{};
  return ($tail, 'directive-less');
}

# [line, kind, target, has-context-note] for every followed edge of a file.
sub edges {
  my ($path) = @_;
  return $cache{$path} if $cache{$path};
  my @edges;
  my ($pending, $noted, $state, @heredocs) = (undef, 0, '');
  open(my $fh, '<', $path) or return $cache{$path} = [];
  while (my $line = <$fh>) {
    chomp $line;
    if (@heredocs) {
      (my $bare = $line) =~ s/^\t+//;
      shift @heredocs if $bare eq $heredocs[0];
      next;
    }
    if ($state eq '') {
      if ($line =~ /^\s*#\s*shellcheck\s+(.*)$/) {
        my $directive = $1;
        if ($directive =~ /\bsource=(\S+)/) {
          $pending = $1;
          $noted = index($directive, $context_note) >= 0 ? 1 : 0;
        }
        next;
      }
      next if $line =~ /^\s*#/;
      if ($line !~ /\S/) { $pending = undef; next }
    }
    my $start = $state;
    my $masked;
    ($masked, $state) = mask_line($line, $state);
    if ($start eq '') {
      while ($masked =~ /(?:^|[;&|({]|\bthen\b|\bdo\b|\belse\b|!)\s*(?:[A-Za-z_][A-Za-z0-9_]*=(?:"X*"|'X*'|[^\s;&|]*)\s+)*(?:\.|source)\s+/g) {
        my $from = pos($masked);
        my $to = $from;
        $to++ while $to < length($masked) && substr($masked, $to, 1) !~ /[\s;&|)]/;
        my ($target, $kind) = defined $pending
          ? ($pending, 'directive')
          : literal_tail(substr($line, $from, $to - $from));
        push @edges, [$., $kind, $target, defined $pending ? $noted : 0]
          if $target ne '' && $target ne '/dev/null' && -f $target;
      }
    }
    while ($masked =~ /(?<!<)<<(?!<)/g) {
      my $rest = substr($line, pos($masked));
      push @heredocs, $2 if $rest =~ /^-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1/;
    }
    $pending = undef;
  }
  close $fh;
  return $cache{$path} = \@edges;
}

if ($mode eq 'boundary') {
  for my $path (@ARGV) {
    my %followed;
    for my $edge (@{ edges($path) }) {
      my ($line, $kind, $target, $noted) = @$edge;
      next unless $target =~ m{^bin/(?:backends/)?[^/]+\.sh$};
      if ($kind ne 'directive') {
        print "$path:$line: ShellCheck silently follows this $kind source into production lint root $target\n";
      } elsif (!$noted) {
        print "$path:$line: source=$target inlines production lint root $target into a test\n";
      } elsif (exists $followed{$target}) {
        print "$path:$line: $target is already followed for context at line $followed{$target}; ShellCheck re-inlines it at every site\n";
      } else {
        $followed{$target} = $line;
      }
    }
  }
} elsif ($mode eq 'weight') {
  my $root = $ARGV[0];
  my ($bytes, $sites) = (0, 0);
  my $walk;
  $walk = sub {
    my ($path, $stack) = @_;
    my $size = -s $path;
    for my $edge (@{ edges($path) }) {
      my $target = $edge->[2];
      next if $stack->{$target};
      $sites++;
      $size += $walk->($target, { %$stack, $target => 1 });
    }
    return $size;
  };
  my (%count, %each);
  for my $edge (@{ edges($root) }) {
    my $target = $edge->[2];
    next if $target eq $root;
    $count{$target}++;
    $each{$target} //= $walk->($target, { $root => 1, $target => 1 });
  }
  $sites = 0;
  $bytes = $walk->($root, { $root => 1 });
  my @largest = sort { $count{$b} * $each{$b} <=> $count{$a} * $each{$a} || $a cmp $b } keys %count;
  splice(@largest, 3) if @largest > 3;
  print join("\t", $bytes, $sites,
    join(', ', map { sprintf('%s x%d at %d KiB each', $_, $count{$_}, $each{$_} / 1024) } @largest) || 'none'), "\n";
}
PERL
}

# Name the cause when a pass runs out of memory or is killed: a memory cap ends
# a pass that way, which a reader can otherwise mistake for a file too big to
# lint.
fm_lint_memory_note() {  # <path> <pass> <reason>
  local path=$1 pass=$2 reason=$3 weight bytes own sites largest tab how
  own=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
  case "$own" in ''|*[!0-9]*) return 0 ;; esac
  case "$reason" in
    memory) how='ran out of memory' ;;
    *) how="was killed ($reason) before ShellCheck finished, which is how a memory cap such as a cgroup MemoryMax limit or the OOM killer ends it" ;;
  esac
  if [ "$pass" = own-file ]; then
    printf 'fm-lint: the own-file pass on %s %s. That does not mean the file is too big to lint: this pass follows no sources and analyzes only the file itself (%s KiB), and ShellCheck dataflow memory grows with statements times distinct variables (koalaman/shellcheck#3442). Give the pass more memory or reduce the statements and variables in this one file; do not exclude the file or turn dataflow off.\n' \
      "$path" "$how" "$((own / 1024))"
    return 0
  fi
  weight=$(fm_lint_source_scan weight "$path" 2>/dev/null) || return 0
  tab=$(printf '\t')
  IFS="$tab" read -r bytes sites largest <<EOF
$weight
EOF
  case "$bytes" in ''|*[!0-9]*) return 0 ;; esac
  printf 'fm-lint: the %s pass on %s %s. That does not mean the file is too big to lint: with --external-sources ShellCheck analyzes %s KiB here: the file itself (%s KiB) plus a copy of each sourced file at every one of its %s source sites (this root follows %s). Source each library once per file, and in tests cut edges into separately linted roots with "# shellcheck source=/dev/null" (see the source-boundary check); do not exclude the file.\n' \
    "$pass" "$path" "$how" "$((bytes / 1024))" "$((own / 1024))" "$sites" "$largest"
}

fm_lint_own_file_ci_only() {  # <path>
  local path=${1#"$ROOT"/} listed
  for listed in $OWN_FILE_CI_ONLY_ROOTS; do
    [ "$path" != "$listed" ] || return 0
  done
  return 1
}

# Run one ShellCheck invocation under the given deadline and the per-root
# address-space limit, returning its exit status in FM_LINT_LAST_RC.
fm_lint_exec_root() {  # <path> <stdout-file> <stderr-file> <rss-file> <seconds> <args...>
  local path=$1 root_out=$2 root_err=$3 rss_file=$4 seconds=$5 invocation_rc=0
  shift 5
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ]; then
    # The watchdog runs in a process group of its own (the same setpgrp hop the
    # workers use), so the owner's TERM-then-KILL group sweep cannot kill it
    # before it has forwarded the signal to the root's own group. If the worker
    # dies before its trap can signal the watchdog, the watchdog's parent-death
    # check still starts the same terminate-then-kill escalation; the worker
    # names itself as that owner before the launch, so a worker that dies while
    # the watchdog is still starting is detected too.
    ( FM_EXEC_TIMED_OWNER_PID=$$ exec "${FM_LINT_PERL_BIN:-perl}" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        "${BASH:-bash}" "$SELF" --internal-timed \
        "$seconds" "$FM_LINT_INTERNAL_GRACE" \
        "${BASH:-bash}" "$SELF" --internal-root "$rss_file" "$FM_LINT_INTERNAL_MEMORY_KIB" \
        "$FM_LINT_SHELLCHECK" "$@" -- "$path" ) > "$root_out" 2> "$root_err" &
    FM_LINT_WORKER_RUN_PID=$!
    wait "$FM_LINT_WORKER_RUN_PID" || invocation_rc=$?
    FM_LINT_WORKER_RUN_PID=
  else
    "$FM_LINT_SHELLCHECK" "$@" -- "$path" > "$root_out" 2> "$root_err" &
    FM_LINT_WORKER_RUN_PID=$!
    wait "$FM_LINT_WORKER_RUN_PID" || invocation_rc=$?
    FM_LINT_WORKER_RUN_PID=
  fi
  FM_LINT_LAST_RC=$invocation_rc
}

# Run one selected root through its passes, record its lifecycle in the roots
# log, and append each pass's diagnostics. The header owns the pass contract.
fm_lint_run_root() {  # <index> <path> <output-dir> <shard-index>
  local index=$1 path=$2 output_dir=$3 shard_index=$4
  local stem="$output_dir/root.$shard_index.$index"
  local shard_out="$output_dir/shard.$shard_index.out"
  local start_ms end_ms duration_ms invocation_rc=0 reason=ok rss_kib=unavailable
  local pass pass_rc pass_reason pass_secs abnormal=0
  local -a passes
  if [ "${FM_LINT_INTERNAL_FAST:-0}" -eq 1 ]; then
    passes=(fast)
  else
    passes=(cross-file own-file)
  fi
  start_ms=$(fm_lint_now_ms)
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'begin\t%s\t%s\t%s\t%s\t%s\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" "$start_ms" \
      >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ]; then
    printf 'fm-lint: begin %s (shard %s, %s mode)\n' \
      "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-unknown}" >&2
  fi
  for pass in "${passes[@]}"; do
    # A later pass spends what is left of this root's one deadline, rounded up
    # to the watchdog's whole seconds, rather than a fresh one, so the passes
    # together still fit the budget CI sized its job timeout around.
    pass_secs=$FM_LINT_INTERNAL_ROOT_SECS
    [ "$pass" = "${passes[0]}" ] \
      || pass_secs=$(( (start_ms + FM_LINT_INTERNAL_ROOT_SECS * 1000 - $(fm_lint_now_ms) + 999) / 1000 ))
    if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] && [ "$pass_secs" -lt 1 ]; then
      printf 'fm-lint: %s has no time left in its %ss deadline to start the %s pass\n' \
        "$path" "$FM_LINT_INTERNAL_ROOT_SECS" "$pass" >> "$shard_out"
      pass_rc=124
      pass_reason=timeout
    else
      if [ "$pass" = own-file ]; then
        fm_lint_exec_root "$path" "$stem.$pass.out" "$stem.$pass.err" "$stem.$pass.rss" \
          "$pass_secs" "${FM_LINT_OWN_FILE_ARGS[@]}"
      else
        fm_lint_exec_root "$path" "$stem.$pass.out" "$stem.$pass.err" "$stem.$pass.rss" \
          "$pass_secs" "${FM_LINT_SOURCE_PASS_ARGS[@]}"
      fi
      pass_rc=$FM_LINT_LAST_RC
      pass_reason=$(fm_lint_classify_root "$pass_rc" "$stem.$pass.err")
      rss_kib=$(fm_lint_max_root_rss "$rss_kib" "$(fm_lint_root_rss "$stem.$pass.rss")")
      cat "$stem.$pass.out" "$stem.$pass.err" >> "$shard_out"
      case "$pass_reason" in
        memory|signal:KILL|signal:TERM)
          if [ "$pass" = own-file ] && [ "${FM_LINT_INTERNAL_BOUNDED:-none}" = none ] \
            && fm_lint_own_file_ci_only "$path"; then
            printf 'fm-lint: the own-file pass on %s ended with reason=%s here and is deferred to CI. The root is listed in OWN_FILE_CI_ONLY_ROOTS because that pass needs more memory on its own text than a host capping ShellCheck near 3 GB allows; CI runs it under enforced bounds, where the same result fails. The cross-file pass ran here. This is not an exclusion from lint.\n' \
              "$path" "$pass_reason" >> "$shard_out"
            pass_rc=0
            pass_reason='own-file-deferred'
          else
            fm_lint_memory_note "$path" "$pass" "$pass_reason" >> "$shard_out"
          fi
          ;;
        signal:*) fm_lint_memory_note "$path" "$pass" "$pass_reason" >> "$shard_out" ;;
      esac
    fi
    case "$pass_reason" in
      ok|own-file-deferred)
        [ "$reason" != ok ] || reason=$pass_reason
        ;;
      findings)
        case "$reason" in
          ok|own-file-deferred)
            reason=findings
            invocation_rc=$pass_rc
            ;;
        esac
        ;;
      *)
        printf 'fm-lint: the %s pass on %s ended with reason=%s rc=%s\n' \
          "$pass" "$path" "$pass_reason" "$pass_rc" >> "$shard_out"
        if [ "$abnormal" -eq 0 ]; then
          abnormal=1
          reason=$pass_reason
          invocation_rc=$pass_rc
        fi
        ;;
    esac
    # Neither result can change in the next pass: the deadline is spent, or the
    # host refused the memory limit every pass runs under.
    case "$pass_reason" in
      timeout|limit-unavailable) break ;;
    esac
  done
  end_ms=$(fm_lint_now_ms)
  duration_ms=$((end_ms - start_ms))
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'end\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t1\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" \
      "$start_ms" "$end_ms" "$duration_ms" "$invocation_rc" "$reason" "$rss_kib" \
      >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ] || { [ "$reason" != ok ] && [ "$reason" != findings ]; }; then
    printf 'fm-lint: end %s reason=%s rc=%s duration_ms=%s rss_kib=%s\n' \
      "$path" "$reason" "$invocation_rc" "$duration_ms" "$rss_kib" >&2
  fi
  return "$invocation_rc"
}

fm_lint_worker() {  # <manifest> <output-dir> <shard-index>
  local manifest=$1 output_dir=$2 shard_index=$3 tab entry index path output invocation_rc rc=0
  local -a root_entries
  root_entries=()
  tab=$(printf '\t')
  while IFS="$tab" read -r index path || [ -n "${index:-}${path:-}" ]; do
    [ -n "${index:-}" ] || continue
    root_entries+=("$index	$path")
  done < "$manifest"
  output="$output_dir/shard.$shard_index"
  if [ "${#root_entries[@]}" -gt 0 ]; then
    trap 'fm_lint_worker_stop; exit 129' HUP
    trap 'fm_lint_worker_stop; exit 130' INT
    trap 'fm_lint_worker_stop; exit 143' TERM
    FM_LINT_SOURCE_PASS_ARGS=(--norc --external-sources --extended-analysis=false)
    FM_LINT_OWN_FILE_ARGS=(--norc "--exclude=$CROSS_FILE_CODES")
    if [ "${FM_LINT_INTERNAL_FAST:-0}" -ne 1 ]; then
      FM_LINT_SOURCE_PASS_ARGS+=("--include=$CROSS_FILE_CODES")
    fi
    : > "$output.out"
    for entry in "${root_entries[@]}"; do
      index=${entry%%"$tab"*}
      path=${entry#*"$tab"}
      invocation_rc=0
      fm_lint_run_root "$index" "$path" "$output_dir" "$shard_index" || invocation_rc=$?
      if [ "$rc" -eq 0 ] && [ "$invocation_rc" -ne 0 ]; then
        rc=$invocation_rc
      fi
    done
    trap - HUP INT TERM
  else
    : > "$output.out"
  fi
  printf '%s\n' "$rc" > "$output.rc"
  return "$rc"
}

# Private subprocess mode used only by the bounded parent above.
if [ "${1:-}" = "--internal-worker" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-worker is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -eq 4 ] && [ -n "${FM_LINT_SHELLCHECK:-}" ] || exit 2
  fm_lint_worker "$2" "$3" "$4"
  exit $?
fi

# Private per-root payload mode used only by the bounded runner above: apply
# the per-process address-space limit (a positive KiB count), then exec
# /usr/bin/time for the per-root peak-RSS record when it is available, else the
# tool itself. A limit the host cannot apply exits 97 so the parent reports
# limit-unavailable instead of running uncapped.
if [ "${1:-}" = "--internal-root" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-root is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 4 ] || exit 2
  internal_rss_file=$2
  internal_memory_kib=$3
  shift 3
  case "$internal_memory_kib" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: --internal-root memory limit must be a positive KiB count, got %s\n' \
        "$internal_memory_kib" >&2
      exit 2
      ;;
  esac
  ulimit -v "$internal_memory_kib" 2>/dev/null || {
    printf 'fm-lint.sh: per-root memory limit %s KiB is not enforceable on this host\n' \
      "$internal_memory_kib" >&2
    exit 97
  }
  if [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      exec /usr/bin/time -l -o "$internal_rss_file" "$@"
    fi
    exec /usr/bin/time -f 'max_rss_kib=%M' -o "$internal_rss_file" "$@"
  fi
  exec "$@"
fi

# Private bounded-run mode used only by the per-root runner above: the caller
# has already moved this process into its own group, so re-enter through SELF
# keeps the watchdog out of the worker's killable group while resolving the
# shared fm_exec_timed implementation through the same source path.
if [ "${1:-}" = "--internal-timed" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-timed is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 4 ] || exit 2
  declare -F fm_exec_timed >/dev/null 2>&1 || {
    printf 'fm-lint.sh: fm-timeout-lib.sh is required for bounded runs.\n' >&2
    exit 127
  }
  fm_exec_timed "$2" "$3" "${@:4}"
fi

# A private mode must never reach the owner body below. Bash answers an
# expansion error inside a top-level compound command by discarding that whole
# command, its trailing `exit` included, and resuming at the next one, so a
# worker that hit one would run as a fresh owner, launch workers of its own,
# and fork without bound. This separate top-level command stops that.
case "${1:-}" in
  --internal-*)
    printf 'fm-lint.sh: private mode %s did not exit; refusing to continue as the lint owner\n' "$1" >&2
    exit 70
    ;;
esac

if [ "${1:-}" = "--required-version" ]; then
  printf '%s\n' "$REQUIRED_SHELLCHECK"
  exit 0
fi

fm_lint_usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$SELF"
}

# Default no-args lint also validates GitHub workflows. Explicit paths stay a
# ShellCheck-only override so callers can target one shell root.
fm_lint_run_workflows() {
  [ "$EXPLICIT_PATHS" -eq 0 ] || return 0
  "$SELF_DIR/fm-lint-workflows.sh"
}

# Backend adapters belong behind tasks-axi. Keep direct Beads CLI invocations
# out of firstmate's core scripts so every configured backend follows the same
# lifecycle path.
fm_lint_run_backend_purity() {
  local findings path canonical
  local -a purity_roots
  purity_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    purity_roots=(bin/*.sh bin/backends/*.sh)
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV.
      canonical=$("$PERL_BIN" -MCwd=realpath -e '
        my $resolved = realpath($ARGV[0]);
        exit 1 unless defined $resolved;
        print $resolved;
      ' "$path" 2>/dev/null) || continue
      case "$canonical" in
        "$ROOT"/bin/*.sh|"$ROOT"/bin/backends/*.sh)
          purity_roots+=("$canonical")
          ;;
      esac
    done
  fi
  [ "${#purity_roots[@]}" -gt 0 ] || return 0
  findings=$(LC_ALL=C awk '
    function hex_value(character) {
      return index("0123456789abcdef", tolower(character)) - 1
    }
    function ansi_number(digits, base,    i, value) {
      value=0
      for (i=1; i <= length(digits); i++) value=value * base + hex_value(substr(digits, i, 1))
      return value
    }
    # Non-printable and non-ASCII bytes can never spell the bd command, so a
    # placeholder keeps them from colliding into it.
    function ansi_character(value) {
      if (value < 32 || value > 126) return "?"
      return sprintf("%c", value)
    }
    function invokes_bd(segment) {
      sub(/^[[:space:]]+/, "", segment)
      while (1) {
        previous=segment
        sub(/^(if|then|elif|else|while|until|do)[[:space:]]+/, "", segment)
        sub(/^![[:space:]]+/, "", segment)
        sub(/^(command|exec)[[:space:]]+/, "", segment)
        sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
        if (segment ~ /^env[[:space:]]+/) {
          sub(/^env[[:space:]]+/, "", segment)
          while (1) {
            if (segment ~ /^--[[:space:]]+/) {
              sub(/^--[[:space:]]+/, "", segment)
              break
            }
            if (segment ~ /^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/) {
              sub(/^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/) {
              sub(/^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/) {
              sub(/^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/) {
              sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            break
          }
        }
        if (segment == previous) break
      }
      command_word=""
      quote=""
      ansi=0
      for (position=1; position <= length(segment); position++) {
        character=substr(segment, position, 1)
        if (quote == "") {
          if (character ~ /[[:space:]]/) break
          if (character == "$" && position < length(segment)) {
            next_character=substr(segment, position + 1, 1)
            if (next_character == "\"" || next_character == sprintf("%c", 39)) {
              position++
              quote=next_character
              ansi=(next_character == sprintf("%c", 39)) ? 1 : 0
              continue
            }
          }
          if (character == "\"" || character == sprintf("%c", 39)) {
            quote=character
            ansi=0
            continue
          }
          if (character == "\\") {
            position++
            if (position > length(segment)) return 0
            character=substr(segment, position, 1)
          }
          command_word=command_word character
          continue
        }
        if (character == quote) {
          quote=""
          ansi=0
          continue
        }
        if (character == "\\" && (quote == "\"" || ansi)) {
          position++
          if (position > length(segment)) return 0
          escape=substr(segment, position, 1)
          if (ansi) {
            # ANSI-C quoting decodes escapes, so an encoded spelling of the
            # command still runs bd and must be decoded here to be caught.
            value=-1
            if (escape == "x" || escape == "u" || escape == "U") {
              max_digits=2
              if (escape == "u") max_digits=4
              if (escape == "U") max_digits=8
              digits=""
              while (length(digits) < max_digits && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-9A-Fa-f]/) break
                digits=digits digit
                position++
              }
              if (digits == "") {
                # An escape prefix with no digits yields the prefix character.
                command_word=command_word escape
                continue
              }
              value=ansi_number(digits, 16)
            } else if (escape ~ /[0-7]/) {
              digits=escape
              while (length(digits) < 3 && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-7]/) break
                digits=digits digit
                position++
              }
              value=ansi_number(digits, 8)
            }
            if (value >= 0) {
              if (value == 0) {
                # NUL truncates the bash word.
                quote=""
                break
              }
              command_word=command_word ansi_character(value)
              continue
            }
            if (escape == "c") {
              # Control characters can never spell the bd command.
              if (position < length(segment)) position++
              command_word=command_word "?"
              continue
            }
            if (escape ~ /^[abeEfnrtv]$/) {
              command_word=command_word "?"
              continue
            }
            # Remaining ANSI-C escapes keep their character, and bash drops
            # the backslash before any other character.
            command_word=command_word escape
            continue
          }
          character=escape
        }
        command_word=command_word character
      }
      if (quote != "") return 0
      return command_word ~ /(^|\/)bd$/
    }
    function split_commands(line, segments,   position, character, quote, current, count) {
      delete segments
      count=0
      current=""
      quote=""
      for (position=1; position <= length(line); position++) {
        character=substr(line, position, 1)
        if (quote != "") {
          current=current character
          if (character == quote) {
            quote=""
          } else if (quote == "\"" && character == "\\") {
            position++
            if (position <= length(line)) current=current substr(line, position, 1)
          }
          continue
        }
        if (character == "\\") {
          current=current character
          position++
          if (position <= length(line)) current=current substr(line, position, 1)
          continue
        }
        if (character == "\"" || character == sprintf("%c", 39)) {
          quote=character
          current=current character
          continue
        }
        if (character ~ /[();|&{}]/) {
          segments[++count]=current
          current=""
          continue
        }
        current=current character
      }
      if (quote != "") return split(line, segments, /[();|&{}]+/)
      segments[++count]=current
      return count
    }
    /^[[:space:]]*#/ { next }
    {
      count=split_commands($0, segments)
      for (i=1; i<=count; i++) {
        if (invokes_bd(segments[i])) {
          print FILENAME ":" FNR ": direct Beads CLI invocation bypasses tasks-axi"
          break
        }
      }
    }
  ' "${purity_roots[@]}")
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# Tests stop source analysis at production lint roots; the header owns the
# rule and the scan above owns ShellCheck's source resolution.
fm_lint_run_source_boundary() {
  local findings path canonical
  local -a boundary_roots
  boundary_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    for path in tests/*.sh; do
      [ -f "$path" ] && boundary_roots+=("$path")
    done
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV.
      canonical=$("$PERL_BIN" -MCwd=realpath -e '
        my $resolved = realpath($ARGV[0]);
        exit 1 unless defined $resolved;
        print $resolved;
      ' "$path" 2>/dev/null) || continue
      case "$canonical" in
        "$ROOT"/tests/*.sh) boundary_roots+=("${canonical#"$ROOT"/}") ;;
      esac
    done
  fi
  [ "${#boundary_roots[@]}" -gt 0 ] || return 0
  findings=$(fm_lint_source_scan boundary "${boundary_roots[@]}") || {
    printf 'fm-lint.sh: the source-boundary scan failed.\n' >&2
    return 2
  }
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    printf '%s\n' 'fm-lint: tests stop source analysis at production lint roots, which CI lints separately. ShellCheck re-inlines a sourced file at every source site and its dataflow memory grows with statements times distinct variables, so these edges multiply a small test into a program that can exhaust memory. Mark each edge "# shellcheck source=/dev/null # Analyzed separately as a canonical lint root."; a test that needs the library for context may follow it once with "# shellcheck source=<path> # Followed once for context: <why>.". Do not exclude the file from lint.' >&2
    return 1
  }
}

JOBS=${FM_LINT_JOBS:-2}
TELEMETRY=${FM_LINT_TELEMETRY:-}
FAST=0
ANALYSIS_MODE=full
PARTITION=
PARTITION_REQUESTED=0
FORCE_CHANGED=0
LIST_FILES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --jobs requires 1 or 2.\n' >&2; exit 2; }
      JOBS=$2
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#*=}
      shift
      ;;
    --telemetry)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --telemetry requires a path.\n' >&2; exit 2; }
      TELEMETRY=$2
      shift 2
      ;;
    --telemetry=*)
      TELEMETRY=${1#*=}
      shift
      ;;
    --partition)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --partition requires <k>of<n>.\n' >&2; exit 2; }
      PARTITION=$2
      PARTITION_REQUESTED=1
      shift 2
      ;;
    --partition=*)
      PARTITION=${1#*=}
      PARTITION_REQUESTED=1
      shift
      ;;
    --changed)
      FORCE_CHANGED=1
      shift
      ;;
    --fast)
      FAST=1
      ANALYSIS_MODE=fast
      shift
      ;;
    --list-files)
      LIST_FILES=1
      shift
      ;;
    --help|-h)
      fm_lint_usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    *) break ;;
  esac
done

case "$JOBS" in
  1|2) ;;
  *) printf 'fm-lint.sh: jobs must be 1 or 2, got %s.\n' "$JOBS" >&2; exit 2 ;;
esac

PARTITION_INDEX=
PARTITION_COUNT=
case "$PARTITION" in
  '')
    if [ "$PARTITION_REQUESTED" -eq 1 ]; then
      printf 'fm-lint.sh: --partition requires <k>of<n>.\n' >&2
      exit 2
    fi
    ;;
  *of*)
    PARTITION_INDEX=${PARTITION%%of*}
    PARTITION_COUNT=${PARTITION#*of}
    case "$PARTITION_INDEX" in ''|*[!0-9]*|0) PARTITION_INDEX=invalid ;; esac
    case "$PARTITION_COUNT" in ''|*[!0-9]*|0) PARTITION_COUNT=invalid ;; esac
    if [ "$PARTITION_INDEX" = invalid ] || [ "$PARTITION_COUNT" = invalid ] \
      || [ "$PARTITION_INDEX" -gt "$PARTITION_COUNT" ]; then
      printf 'fm-lint.sh: --partition must be <k>of<n> with 1 <= k <= n, got %s.\n' "$PARTITION" >&2
      exit 2
    fi
    if [ "$FAST" -eq 1 ] || [ "$#" -gt 0 ]; then
      printf 'fm-lint.sh: --partition cannot combine with --fast or explicit paths.\n' >&2
      exit 2
    fi
    ;;
  *) printf 'fm-lint.sh: --partition must be <k>of<n>, got %s.\n' "$PARTITION" >&2; exit 2 ;;
esac

if [ "$FAST" -eq 1 ] && { [ "${GITHUB_ACTIONS:-}" = true ] || [ "${CI:-}" = true ]; }; then
  printf 'fm-lint.sh: --fast is local-only; CI uses full ShellCheck analysis.\n' >&2
  exit 2
fi

# fm_lint_changed_base_ref prints the ref to diff the working branch against:
# the local origin/main tracking ref when present, else local main. Returns
# nonzero when neither is resolvable, which the caller treats as "no
# merge-base found" and falls back to a full lint.
fm_lint_changed_base_ref() {
  if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
    printf 'origin/main\n'
    return 0
  fi
  if git rev-parse --verify -q main >/dev/null 2>&1; then
    printf 'main\n'
    return 0
  fi
  return 1
}

# fm_lint_is_canonical_root tests membership in the canonical set (a direct
# *.sh child of bin/, bin/backends/, or tests/) without the shell case
# statement's non-pathname wildcard matching a path separator by accident.
fm_lint_is_canonical_root() {
  local path=$1 dir base
  case "$path" in
    */*) dir=${path%/*}; base=${path##*/} ;;
    *) dir=; base=$path ;;
  esac
  case "$base" in
    *.sh) : ;;
    *) return 1 ;;
  esac
  case "$dir" in
    bin|bin/backends|tests) return 0 ;;
    *) return 1 ;;
  esac
}

CHANGED_MODE=0
EXPLICIT_PATHS=0
fm_lint_collect_changed_roots() {  # <merge-base>
  local merge_base=$1 changed_path
  ROOTS=()
  while IFS= read -r -d '' changed_path; do
    fm_lint_is_canonical_root "$changed_path" || continue
    [ -f "$changed_path" ] || continue
    ROOTS+=("$changed_path")
  done < <(git diff --name-only --diff-filter=ACMR -z "$merge_base" -- 2>/dev/null | LC_ALL=C sort -z)
}

# git diff --name-only drops a rename's old path, and --diff-filter=ACMR drops
# deletions, so both upgrade checks walk name-status ACDMR and treat a rename
# or copy as both of its paths.
fm_lint_changed_paths() {  # <merge-base>
  local merge_base=$1 status p1 p2
  while IFS=$'\t' read -r status p1 p2; do
    [ -n "$status" ] || continue
    case "$status" in
      R*|C*)
        [ -n "$p1" ] && printf '%s\n' "$p1"
        [ -n "$p2" ] && printf '%s\n' "$p2"
        ;;
      *)
        [ -n "$p1" ] && printf '%s\n' "$p1"
        ;;
    esac
  done < <(git diff --name-status --diff-filter=ACDMR "$merge_base" -- 2>/dev/null)
}

# Changing the lint owner, its pinned installers, or the bounds watchdog is a
# definition change: a PR that only lists those files still needs the full
# canonical gate rather than a changed-file subset. A delete or
# rename of any of those paths counts, including the old name of a rename.
fm_lint_is_definition_path() {  # <path>
  case "$1" in
    bin/fm-lint.sh|bin/fm-lint-workflows.sh|bin/fm-install-shellcheck.sh|bin/fm-install-actionlint.sh|bin/fm-timeout-lib.sh)
      return 0
      ;;
  esac
  return 1
}

fm_lint_definition_changed() {  # <merge-base>
  local merge_base=$1 path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    fm_lint_is_definition_path "$path" && return 0
  done < <(fm_lint_changed_paths "$merge_base")
  return 1
}

# A changed canonical file that another canonical script sources (via a
# `# shellcheck source=` directive) can introduce a ShellCheck finding only in
# that unchanged consumer. Changed-file lint would miss it and leave main's
# full gate red, so those PRs take the full set like a lint-definition change.
# Resolve targets lexically so a deleted or renamed-away helper still matches;
# walk the merge-base source graph when git can list that tree.
fm_lint_resolve_source_target() {  # <consumer> <target>
  local consumer=$1 target=$2 dir
  case "$target" in
    ''|/dev/null|/*) return 1 ;;
  esac
  case "$target" in
    */*)
      printf '%s\n' "$target"
      return 0
      ;;
  esac
  dir=$(dirname "$consumer")
  printf '%s/%s\n' "$dir" "$target"
}

fm_lint_source_targets_from_text() {
  awk '
    /^[[:space:]]*# shellcheck source=/ {
      target=$0
      sub(/^[[:space:]]*# shellcheck source=/, "", target)
      sub(/[[:space:]].*$/, "", target)
      print target
    }
  '
}

fm_lint_sourced_helper_changed() {  # <merge-base>
  local merge_base=$1 consumer target resolved changed consumers body
  changed=$(fm_lint_changed_paths "$merge_base") || return 1
  [ -n "$changed" ] || return 1
  consumers=$(git ls-tree -r --name-only "$merge_base" 2>/dev/null \
    | grep -E '^(bin/[^/]+\.sh|bin/backends/[^/]+\.sh|tests/[^/]+\.sh)$' || true)
  if [ -z "$consumers" ]; then
    consumers=$(printf '%s\n' bin/*.sh bin/backends/*.sh tests/*.sh)
  fi
  while IFS= read -r consumer; do
    [ -n "$consumer" ] || continue
    if ! body=$(git show "$merge_base:$consumer" 2>/dev/null); then
      [ -f "$consumer" ] || continue
      body=$(cat "$consumer")
    fi
    while IFS= read -r target; do
      resolved=$(fm_lint_resolve_source_target "$consumer" "$target") || continue
      [ "$resolved" != "$consumer" ] || continue
      printf '%s\n' "$changed" | grep -Fxq "$resolved" || continue
      return 0
    done < <(printf '%s\n' "$body" | fm_lint_source_targets_from_text)
  done <<EOF
$consumers
EOF
  return 1
}

if [ "$#" -gt 0 ]; then
  EXPLICIT_PATHS=1
  ROOTS=("$@")
else
  full_lint=1
  merge_base=
  want_changed=0
  if [ "$FORCE_CHANGED" -eq 1 ]; then
    want_changed=1
  elif [ -z "$PARTITION" ] && [ "${GITHUB_ACTIONS:-}" != true ] && [ "${CI:-}" != true ] \
    && command -v git >/dev/null 2>&1 \
    && git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    && [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" != main ]; then
    want_changed=1
  fi
  if [ "$want_changed" -eq 1 ]; then
    base_ref=$(fm_lint_changed_base_ref) || base_ref=
    [ -z "$base_ref" ] || merge_base=$(git merge-base "$base_ref" HEAD 2>/dev/null) || merge_base=
    if [ -n "$merge_base" ]; then
      if fm_lint_definition_changed "$merge_base"; then
        printf 'fm-lint.sh: lint definition files changed; using full canonical lint\n' >&2
        full_lint=1
      elif fm_lint_sourced_helper_changed "$merge_base"; then
        printf 'fm-lint.sh: a sourced helper changed; using full canonical lint\n' >&2
        full_lint=1
      else
        full_lint=0
      fi
    elif [ "$FORCE_CHANGED" -eq 1 ]; then
      printf 'fm-lint.sh: --changed needs a merge-base against origin/main or main.\n' >&2
      exit 2
    fi
  fi

  if [ "$full_lint" -eq 1 ]; then
    ROOTS=(bin/*.sh bin/backends/*.sh tests/*.sh)
  else
    CHANGED_MODE=1
    fm_lint_collect_changed_roots "$merge_base"
  fi
fi
# The label records the local changed-file selection; the analysis is the same
# two passes as a full run.
if [ "$CHANGED_MODE" -eq 1 ] && [ "$FAST" -eq 0 ] && [ "$FORCE_CHANGED" -eq 0 ]; then
  ANALYSIS_MODE=local
fi
# Stable largest-first packing is shared by cross-runner partition selection
# and the two local workers. Weights are a scheduling proxy, never a skip rule.
TAB=$(printf '\t')
fm_lint_root_weights() {
  local index=1 path weight
  for path in "${ROOTS[@]}"; do
    case "$path" in
      *"$TAB"*|*$'\n'*)
        printf 'fm-lint.sh: paths containing tabs or newlines are not supported: %s\n' "$path" >&2
        return 2
        ;;
    esac
    weight=1
    if [ -f "$path" ]; then
      weight=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
    fi
    case "$weight" in ''|*[!0-9]*) weight=1 ;; esac
    printf '%s\t%s\t%s\n' "$weight" "$index" "$path"
    index=$((index + 1))
  done
}

if [ -n "$PARTITION" ] && [ "${#ROOTS[@]}" -gt 0 ]; then
  PARTITION_ROOTS=()
  partition_weights=$(fm_lint_root_weights) || exit $?
  while IFS="$TAB" read -r index path; do
    PARTITION_ROOTS+=("$path")
  done < <(printf '%s\n' "$partition_weights" | LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n | awk -F '\t' -v want="$PARTITION_INDEX" -v n="$PARTITION_COUNT" '
    {
      best = 1
      for (i = 2; i <= n; i++) {
        if (load[i] + 0 < load[best] + 0) best = i
      }
      load[best] += $1
      if (best == want) print $2 "\t" $3
    }
  ' | LC_ALL=C sort -t "$TAB" -k1,1n)
  if [ "${#PARTITION_ROOTS[@]}" -gt 0 ]; then
    ROOTS=("${PARTITION_ROOTS[@]}")
  else
    ROOTS=()
  fi
fi
ROOT_COUNT=${#ROOTS[@]}

if [ "$LIST_FILES" -eq 1 ]; then
  [ "$#" -eq 0 ] || {
    printf 'fm-lint.sh: --list-files does not accept explicit paths.\n' >&2
    exit 2
  }
  [ "$ROOT_COUNT" -eq 0 ] || printf '%s\n' "${ROOTS[@]}"
  exit 0
fi

if ! command -v shellcheck >/dev/null 2>&1; then
  printf 'fm-lint.sh: ShellCheck not found; install ShellCheck %s with bin/fm-install-shellcheck.sh <destination-directory> and put that directory on PATH.\n' \
    "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
unset SHELLCHECK_OPTS
SHELLCHECK_BIN=$(command -v shellcheck)
if ! PERL_BIN=$(command -v perl); then
  printf 'fm-lint.sh: perl is required for bounded worker cleanup.\n' >&2
  exit 127
fi
resolved=$("$SHELLCHECK_BIN" --version | awk '/^version:/ {print $2; exit}')
printf 'fm-lint.sh: ShellCheck %s (pinned %s)\n' "$resolved" "$REQUIRED_SHELLCHECK" >&2
if [ "$resolved" != "$REQUIRED_SHELLCHECK" ]; then
  printf 'fm-lint.sh: ShellCheck %s required for CI parity, found %s. Install %s with bin/fm-install-shellcheck.sh <destination-directory>.\n' \
    "$REQUIRED_SHELLCHECK" "$resolved" "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
if [ "$FAST" -eq 1 ]; then
  printf 'fm-lint.sh: fast local mode; ShellCheck extended analysis disabled\n' >&2
else
  printf 'fm-lint.sh: two ShellCheck passes per root: cross-file codes (%s) with sources followed, then own-file extended analysis\n' \
    "$CROSS_FILE_CODES" >&2
fi

if [ "$ROOT_COUNT" -eq 0 ]; then
  if [ -n "$PARTITION" ]; then
    printf 'fm-lint.sh: no lint targets in this partition\n'
  elif [ "$CHANGED_MODE" -eq 1 ]; then
    printf 'fm-lint.sh: no changed lint targets\n'
  else
    printf 'fm-lint.sh: no lint targets\n'
  fi
fi

if [ -n "$TELEMETRY" ]; then
  telemetry_parent=$(dirname "$TELEMETRY")
  [ -d "$telemetry_parent" ] || {
    printf 'fm-lint.sh: telemetry directory does not exist: %s\n' "$telemetry_parent" >&2
    exit 2
  }
fi

# Per-root bounded-execution envelope. Under FM_LINT_REQUIRE_BOUNDS=1 the
# watchdog is probed and the host's acceptance of ulimit -v is checked before
# any root starts; failed checks refuse with a named error. A required-bounds run
# never lints uncapped. Without it each root still runs alone in its own
# ShellCheck process, unbounded, for local developer lint.
ROOT_SECONDS=${FM_LINT_ROOT_SECONDS:-1200}
ROOT_GRACE=${FM_LINT_ROOT_GRACE:-5}
# 12 GiB of virtual address space per analysis process. ulimit -v caps
# address space, not resident memory; ShellCheck's GHC runtime reserves about
# a third of that space, leaving ~8 GiB usable heap per pass. The heaviest
# measured pass is the own-file pass of an OWN_FILE_CI_ONLY_ROOTS root, above
# 3 GiB resident; every other pass of every root peaked under about 2.1 GiB.
# CI runs one root per lint job, so worst-case resident demand is ~8 GiB plus
# runner overhead, inside the 16 GiB runner. Local lint defaults to two
# workers; use FM_LINT_JOBS=1 on smaller local machines. A pass that exceeds
# its cap fails by name. Never raise the cap, drop a pass, or narrow a pass's
# codes to fit a root under it.
ROOT_MEMORY_KIB=${FM_LINT_ROOT_MEMORY_KIB:-12582912}
for bound_pair in \
  "FM_LINT_ROOT_SECONDS=$ROOT_SECONDS" \
  "FM_LINT_ROOT_GRACE=$ROOT_GRACE" \
  "FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB"; do
  case "${bound_pair#*=}" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: %s must be a positive integer, got %s.\n' \
        "${bound_pair%%=*}" "${bound_pair#*=}" >&2
      exit 2
      ;;
  esac
done

BOUND_MECH=none
if [ "$ROOT_COUNT" -gt 0 ] && [ "${FM_LINT_REQUIRE_BOUNDS:-0}" = 1 ]; then
  bounds_problems=()
  if declare -F fm_exec_timed >/dev/null 2>&1; then
    # perl is mandatory above, so fm_exec_timed always takes its perl watchdog.
    BOUND_MECH=perl
  else
    bounds_problems+=('bin/fm-timeout-lib.sh is missing beside fm-lint.sh, so no watchdog is available')
  fi
  if [ "$BOUND_MECH" != none ]; then
    # Exercise the real bound end to end before any root starts: a clean probe
    # must exit 0 and an over-deadline probe must come back as a timeout, so a
    # watchdog that cannot actually bound a command (a perl without
    # Time::HiRes, say) refuses the run here instead of failing every root at
    # run time.
    probe_rc=0
    ( fm_exec_timed 30 1 true ) >/dev/null 2>&1 || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
      bounds_problems+=("the timeout watchdog could not run a probe command (rc=$probe_rc)")
    else
      probe_rc=0
      ( fm_exec_timed 2 1 sleep 30 ) >/dev/null 2>&1 || probe_rc=$?
      case "$probe_rc" in
        124|137) : ;;
        *) bounds_problems+=("the timeout watchdog did not bound an over-deadline probe (rc=$probe_rc)") ;;
      esac
    fi
  fi
  ( ulimit -v "$ROOT_MEMORY_KIB" ) 2>/dev/null \
    || bounds_problems+=("per-root memory limit FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB KiB is not enforceable on this host (ulimit -v)")
  if [ "${#bounds_problems[@]}" -gt 0 ]; then
    for problem in "${bounds_problems[@]}"; do
      printf 'fm-lint.sh: bounds required but %s.\n' "$problem" >&2
    done
    printf 'fm-lint.sh: refusing to lint uncapped under FM_LINT_REQUIRE_BOUNDS=1.\n' >&2
    exit 2
  fi
fi

PROGRESS=0
if [ -n "$PARTITION" ]; then
  PROGRESS=1
fi

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-lint.XXXXXX") || exit 1
ACTIVE_PIDS=()
# shellcheck disable=SC2329 # Registered by the EXIT and signal traps below.
fm_lint_cleanup() {
  local pid
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -TERM -- "-$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -KILL -- "-$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP_ROOT"
}
trap fm_lint_cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

WEIGHTS="$TMP_ROOT/weights"
OUTPUT_DIR="$TMP_ROOT/output"
mkdir -p "$OUTPUT_DIR"

# The roots log is the retained per-root lifecycle sidecar; beside --telemetry
# it survives as ${TELEMETRY%.tsv}.roots.tsv even when a run is killed
# mid-flight.
if [ -n "$TELEMETRY" ]; then
  ROOTS_LOG=${TELEMETRY%.tsv}.roots.tsv
else
  ROOTS_LOG=$TMP_ROOT/roots.tsv
fi
: > "$ROOTS_LOG"
if [ "$BOUND_MECH" != none ]; then
  bounds_applied=1
  root_deadline_meta=$ROOT_SECONDS
  root_grace_meta=$ROOT_GRACE
  root_memory_meta=$ROOT_MEMORY_KIB
else
  bounds_applied=0
  root_deadline_meta=unbounded
  root_grace_meta=unbounded
  root_memory_meta=unbounded
fi
{
  printf 'format\t%s\n' 'fm-lint-roots-v1'
  printf 'meta\t%s\t%s\n' 'shellcheck_version' "$resolved"
  printf 'meta\t%s\t%s\n' 'platform' "$(uname -s) $(uname -m)"
  printf 'meta\t%s\t%s\n' 'image_os' "${ImageOS:-unknown}"
  printf 'meta\t%s\t%s\n' 'image_version' "${ImageVersion:-unknown}"
  printf 'meta\t%s\t%s\n' 'mode' "$ANALYSIS_MODE"
  printf 'meta\t%s\t%s\n' 'partition' "${PARTITION:-all}"
  printf 'meta\t%s\t%s\n' 'jobs' "$JOBS"
  printf 'meta\t%s\t%s\n' 'bounds_enforced' "$bounds_applied"
  printf 'meta\t%s\t%s\n' 'root_deadline_seconds' "$root_deadline_meta"
  printf 'meta\t%s\t%s\n' 'root_kill_grace_seconds' "$root_grace_meta"
  printf 'meta\t%s\t%s\n' 'root_memory_limit_kib' "$root_memory_meta"
  printf 'meta\t%s\t%s\n' 'timing_mechanism' "$BOUND_MECH"
} >> "$ROOTS_LOG"

SHARD_COUNT=2
worker=0
while [ "$worker" -lt "$SHARD_COUNT" ]; do
  : > "$TMP_ROOT/manifest.$worker"
  worker=$((worker + 1))
done

WORKER_LOADS=(0 0)
if [ "$ROOT_COUNT" -gt 0 ]; then
  fm_lint_root_weights > "$WEIGHTS" || exit $?

  # Largest-first deterministic greedy assignment balances the two worker
  # queues without affecting replay order. Direct bytes are a stable portable
  # proxy after the expensive dynamic adapter source fan-out is cut.
  LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n "$WEIGHTS" > "$WEIGHTS.sorted"
  while IFS="$TAB" read -r weight index path; do
    worker=0
    if [ "${WORKER_LOADS[1]}" -lt "${WORKER_LOADS[0]}" ]; then
      worker=1
    fi
    printf '%s\t%s\n' "$index" "$path" >> "$TMP_ROOT/manifest.$worker"
    WORKER_LOADS[worker]=$((WORKER_LOADS[worker] + weight))
  done < "$WEIGHTS.sorted"
  worker=0
  while [ "$worker" -lt "$SHARD_COUNT" ]; do
    LC_ALL=C sort -t "$TAB" -k1,1n "$TMP_ROOT/manifest.$worker" > "$TMP_ROOT/manifest.$worker.sorted"
    mv "$TMP_ROOT/manifest.$worker.sorted" "$TMP_ROOT/manifest.$worker"
    worker=$((worker + 1))
  done
else
  : > "$WEIGHTS"
fi

fm_lint_shellcheck_count() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x shellcheck 2>/dev/null | wc -l | tr -d '[:space:]'
  else
    printf 'unavailable'
  fi
}

fm_lint_load_average() {
  if [ -r /proc/loadavg ]; then
    awk '{print $1 "/" $2 "/" $3}' /proc/loadavg
  elif command -v sysctl >/dev/null 2>&1; then
    sysctl -n vm.loadavg 2>/dev/null | awk '{gsub(/[{}]/, ""); print $1 "/" $2 "/" $3}' || printf 'unavailable'
  else
    printf 'unavailable'
  fi
}

fm_lint_aggregate_cpu() {
  LC_ALL=C ps -A -o %cpu= 2>/dev/null | LC_ALL=C awk '{sum += $1} END {printf "%.2f", sum + 0}'
}

TELEMETRY_START_EPOCH=0
TELEMETRY_SHELLCHECK_START=unavailable
TELEMETRY_LOAD_START=unavailable
TELEMETRY_CPU_START=unavailable
if [ -n "$TELEMETRY" ]; then
  TELEMETRY_START_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_START=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_START=$(fm_lint_load_average)
  TELEMETRY_CPU_START=$(fm_lint_aggregate_cpu)
fi

# /usr/bin/time writes its decimal separator in the caller's locale, and on
# macOS truncates a multibyte one such as the Arabic "٫" to its first byte,
# so the summaries read bytes in the C locale and treat any non-digit run
# between the digits as the decimal point.
fm_lint_timing_summary() {  # <timing-file>...
  if [ "$(uname)" = Darwin ]; then
    LC_ALL=C awk '
      function num(s) { gsub(/[^0-9]+/, ".", s); return s + 0 }
      /^real / {v = num($2); wall += v; if (v > max_wall) max_wall=v}
      /^user / {user += num($2)}
      /^sys / {sys_cpu += num($2)}
      /maximum resident set size/ {
        rss=$1 / 1024
        rss_sum += rss
        if (rss > max_rss) max_rss=rss
      }
      END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
    ' "$@"
  else
    LC_ALL=C awk -F= '
      function num(s) { gsub(/[^0-9]+/, ".", s); return s + 0 }
      $1 == "wall_seconds" {v = num($2); wall += v; if (v > max_wall) max_wall=v}
      $1 == "user_seconds" {user += num($2)}
      $1 == "system_seconds" {sys_cpu += num($2)}
      $1 == "max_rss_kib" {rss_sum += $2; if ($2 > max_rss) max_rss=$2}
      END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
    ' "$@"
  fi
}

fm_lint_run_worker() {  # <worker-index>
  local worker_index=$1 manifest timing
  local -a worker_env
  manifest="$TMP_ROOT/manifest.$worker_index"
  timing="$TMP_ROOT/timing.$worker_index"
  worker_env=(
    FM_LINT_INTERNAL=1
    FM_LINT_INTERNAL_FAST="$FAST"
    FM_LINT_INTERNAL_BOUNDED="$BOUND_MECH"
    FM_LINT_INTERNAL_MEMORY_KIB="$ROOT_MEMORY_KIB"
    FM_LINT_INTERNAL_ROOT_SECS="$ROOT_SECONDS"
    FM_LINT_INTERNAL_GRACE="$ROOT_GRACE"
    FM_LINT_INTERNAL_ROOTS_LOG="$ROOTS_LOG"
    FM_LINT_INTERNAL_MODE="$ANALYSIS_MODE"
    FM_LINT_INTERNAL_PROGRESS="$PROGRESS"
    FM_LINT_SHELLCHECK="$SHELLCHECK_BIN"
    FM_LINT_PERL_BIN="$PERL_BIN"
  )
  if [ -n "$TELEMETRY" ] && [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -lp -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    else
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -f 'wall_seconds=%e\nuser_seconds=%U\nsystem_seconds=%S\nmax_rss_kib=%M' -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    fi
  else
    [ -z "$TELEMETRY" ] || printf 'timing_unavailable=1\n' > "$timing"
    exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
      env "${worker_env[@]}" \
      "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
  fi
}

fm_lint_start_worker() {
  fm_lint_run_worker "$1" &
  ACTIVE_PIDS+=("$!")
}

fm_lint_wait_workers() {
  local pid
  while [ "${#ACTIVE_PIDS[@]}" -gt 0 ]; do
    pid=${ACTIVE_PIDS[0]}
    wait "$pid" 2>/dev/null || true
    ACTIVE_PIDS=("${ACTIVE_PIDS[@]:1}")
  done
}

overall_rc=0
if [ "$ROOT_COUNT" -gt 0 ]; then
  if [ "$JOBS" -eq 1 ]; then
    worker=0
    while [ "$worker" -lt "$SHARD_COUNT" ]; do
      fm_lint_start_worker "$worker"
      fm_lint_wait_workers
      worker=$((worker + 1))
    done
  else
    worker=0
    while [ "$worker" -lt "$SHARD_COUNT" ]; do
      fm_lint_start_worker "$worker"
      worker=$((worker + 1))
    done
    fm_lint_wait_workers
  fi

  # Replay both stable shards in deterministic order and select the first nonzero
  # shard status. ShellCheck processes every root in a shard after earlier findings.
  worker=0
  while [ "$worker" -lt "$SHARD_COUNT" ]; do
    output="$OUTPUT_DIR/shard.$worker"
    [ ! -f "$output.out" ] || cat "$output.out"
    if [ -f "$output.rc" ]; then
      rc=$(cat "$output.rc" 2>/dev/null || printf '2')
      case "$rc" in ''|*[!0-9]*) rc=2 ;; esac
    else
      printf 'fm-lint.sh: worker produced no result for shard %s.\n' "$worker" >&2
      rc=2
    fi
    if [ "$overall_rc" -eq 0 ] && [ "$rc" -ne 0 ]; then
      overall_rc=$rc
    fi
    worker=$((worker + 1))
  done
fi

# Close the roots log with completion counts so a mid-run kill leaves
# begun-but-unfinished roots attributable by name. result_exit is appended
# after the purity and workflow checks so it records the run's final status.
if [ -s "$ROOTS_LOG" ]; then
  read -r roots_completed roots_unfinished roots_begun <<EOF
$(awk -F '\t' '
  $1 == "begin" { begun[$2 FS $3] = 1; total++ }
  $1 == "end" { ended[$2 FS $3] = 1; done_count++ }
  END { unfinished = 0; for (key in begun) if (!(key in ended)) unfinished++
        printf "%d %d %d\n", done_count + 0, unfinished, total + 0 }
' "$ROOTS_LOG")
EOF
  {
    printf 'meta\t%s\t%s\n' 'roots_begun' "$roots_begun"
    printf 'meta\t%s\t%s\n' 'roots_completed' "$roots_completed"
    printf 'meta\t%s\t%s\n' 'roots_unfinished' "$roots_unfinished"
  } >> "$ROOTS_LOG"
fi

purity_rc=0
fm_lint_run_backend_purity || purity_rc=$?
if [ "$overall_rc" -eq 0 ] && [ "$purity_rc" -ne 0 ]; then
  overall_rc=$purity_rc
fi
boundary_rc=0
fm_lint_run_source_boundary || boundary_rc=$?
if [ "$overall_rc" -eq 0 ] && [ "$boundary_rc" -ne 0 ]; then
  overall_rc=$boundary_rc
fi

if [ "$overall_rc" -eq 0 ]; then
  fm_lint_run_workflows || overall_rc=$?
else
  fm_lint_run_workflows || true
fi

if [ -n "$TELEMETRY" ]; then
  TELEMETRY_END_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_END=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_END=$(fm_lint_load_average)
  TELEMETRY_CPU_END=$(fm_lint_aggregate_cpu)

  direct_lines=0
  if [ "$ROOT_COUNT" -gt 0 ]; then
    direct_lines=$(awk 'END {print NR + 0}' "${ROOTS[@]}" 2>/dev/null || printf 'unavailable')
  fi
  direct_bytes=0
  : > "$TMP_ROOT/content-cksums"
  : > "$TMP_ROOT/source-targets"
  source_directives=0
  source_boundaries=0
  source_followed=0
  if [ "$ROOT_COUNT" -gt 0 ]; then
    for path in "${ROOTS[@]}"; do
      if [ -f "$path" ]; then
        bytes=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
        case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
        direct_bytes=$((direct_bytes + bytes))
        cksum "$path" >> "$TMP_ROOT/content-cksums" 2>/dev/null || true
        awk '
          /^[[:space:]]*# shellcheck source=/ {
            target=$0
            sub(/^[[:space:]]*# shellcheck source=/, "", target)
            sub(/[[:space:]].*$/, "", target)
            print target
          }
        ' "$path" > "$TMP_ROOT/root-source-targets"
        cat "$TMP_ROOT/root-source-targets" >> "$TMP_ROOT/source-targets"
        followed_here=$(grep -cv '^/dev/null$' "$TMP_ROOT/root-source-targets" || true)
        source_followed=$((source_followed + followed_here))
      fi
    done
  fi
  source_directives=$(wc -l < "$TMP_ROOT/source-targets" | tr -d '[:space:]')
  source_boundaries=$(grep -c '^/dev/null$' "$TMP_ROOT/source-targets" 2>/dev/null || true)
  case "$source_boundaries" in ''|*[!0-9]*) source_boundaries=0 ;; esac
  source_targets=$(LC_ALL=C sort -u "$TMP_ROOT/source-targets" | wc -l | tr -d '[:space:]')
  content_cksum=$(cksum "$TMP_ROOT/content-cksums" | awk '{print $1 "-" $2}')
  git_head=$(git rev-parse HEAD 2>/dev/null || printf 'unavailable')

  if [ -x /usr/bin/time ]; then
    timing_summary=$(fm_lint_timing_summary "$TMP_ROOT"/timing.*)
    read -r timing_user timing_system timing_worker_wall max_worker_rss worker_rss_sum max_worker_wall <<EOF
$timing_summary
EOF
  else
    timing_user=unavailable
    timing_system=unavailable
    timing_worker_wall=unavailable
    max_worker_rss=unavailable
    worker_rss_sum=unavailable
    max_worker_wall=unavailable
  fi

  telemetry_tmp="$TMP_ROOT/telemetry.tsv"
  {
    printf 'format\tfm-lint-telemetry-v1\n'
    printf 'git_head\t%s\n' "$git_head"
    printf 'content_cksum\t%s\n' "$content_cksum"
    printf 'shellcheck_version\t%s\n' "$resolved"
    printf 'analysis_mode\t%s\n' "$ANALYSIS_MODE"
    printf 'partition\t%s\n' "${PARTITION:-all}"
    printf 'jobs\t%s\n' "$JOBS"
    printf 'root_bounds_enforced\t%s\n' "$bounds_applied"
    printf 'root_deadline_seconds\t%s\n' "$root_deadline_meta"
    printf 'root_kill_grace_seconds\t%s\n' "$root_grace_meta"
    printf 'root_memory_limit_kib\t%s\n' "$root_memory_meta"
    printf 'root_timing_mechanism\t%s\n' "$BOUND_MECH"
    printf 'root_count\t%s\n' "$ROOT_COUNT"
    printf 'direct_lines\t%s\n' "$direct_lines"
    printf 'direct_bytes\t%s\n' "$direct_bytes"
    printf 'source_directives\t%s\n' "$source_directives"
    printf 'source_boundary_directives\t%s\n' "$source_boundaries"
    printf 'source_followed_directives\t%s\n' "$source_followed"
    printf 'source_target_count\t%s\n' "$source_targets"
    printf 'shard_1_weight_bytes\t%s\n' "${WORKER_LOADS[0]}"
    printf 'shard_2_weight_bytes\t%s\n' "${WORKER_LOADS[1]:-0}"
    printf 'wall_seconds\t%s\n' "$((TELEMETRY_END_EPOCH - TELEMETRY_START_EPOCH))"
    printf 'worker_wall_sum_seconds\t%s\n' "$timing_worker_wall"
    printf 'max_worker_wall_seconds\t%s\n' "$max_worker_wall"
    printf 'user_seconds\t%s\n' "$timing_user"
    printf 'system_seconds\t%s\n' "$timing_system"
    printf 'max_worker_rss_kib\t%s\n' "$max_worker_rss"
    printf 'worker_rss_sum_kib\t%s\n' "$worker_rss_sum"
    printf 'shellcheck_processes_start\t%s\n' "$TELEMETRY_SHELLCHECK_START"
    printf 'shellcheck_processes_end\t%s\n' "$TELEMETRY_SHELLCHECK_END"
    printf 'load_average_start\t%s\n' "$TELEMETRY_LOAD_START"
    printf 'load_average_end\t%s\n' "$TELEMETRY_LOAD_END"
    printf 'aggregate_cpu_percent_start\t%s\n' "$TELEMETRY_CPU_START"
    printf 'aggregate_cpu_percent_end\t%s\n' "$TELEMETRY_CPU_END"
    printf 'result_exit\t%s\n' "$overall_rc"
  } > "$telemetry_tmp"
  if ! mv -f "$telemetry_tmp" "$TELEMETRY"; then
    printf 'fm-lint.sh: could not write telemetry to %s.\n' "$TELEMETRY" >&2
    [ "$overall_rc" -ne 0 ] || overall_rc=2
  fi
fi

if [ -s "$ROOTS_LOG" ]; then
  printf 'meta\t%s\t%s\n' 'result_exit' "$overall_rc" >> "$ROOTS_LOG"
fi

exit "$overall_rc"
