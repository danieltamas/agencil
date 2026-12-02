#!/usr/bin/env bash
# The Swift test step: the suite once, in parallel; on a failure, only the suites that failed are run again,
# one at a time. A suite that fails under the parallel run's load and passes alone (a timing bound, a port, a
# lock) costs its own minutes, not the whole suite's. A failure that survives the serial rerun is real.
#   test.sh --scratch <dir> [--skip-build]
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=${SCRATCH:-$HOME/.cache/agencil-build}
extra=()
while (($#)); do
  case $1 in
    --scratch) scratch=$2; shift ;;
    --skip-build) extra+=(--skip-build) ;;
    *) echo "usage: test.sh [--scratch <dir>] [--skip-build]" >&2; exit 2 ;;
  esac
  shift
done
log="$scratch/last-run.log"
mkdir -p "$scratch"
# TEST_SKIP (a regex over test names, CI only) leaves out the tests that need the owner's Mac: the real sandbox,
# layout at a trackpad's overlay scrollbars, built assets. The local gate runs them all.
if [[ -n ${TEST_SKIP:-} ]]; then extra+=(--skip "$TEST_SKIP"); skip=(--skip "$TEST_SKIP"); else skip=(); fi

# TEST_DEADLINE (seconds, CI only) bounds the parallel pass. A pass that outlives it is a hang: the stacks and
# the process tree are printed, the runner is killed and the gate fails without a rerun. A runner's output
# reaches the CI log in bursts, so the log alone cannot name the test that hangs; the stacks can.
deadline=${TEST_DEADLINE:-0}
expired="$scratch/deadline-expired"
rm -f "$expired"

# Test brokers detach into their own session, so the runner's process group does not hold them. Only an
# AgencilCLI executable under this scratch path is one; the path is compared literally, never as a pattern.
test_brokers() {
  local pid command
  for pid in $(pgrep -x AgencilCLI); do
    command=$(ps -o command= -p "$pid") || continue
    if [[ $command == "$scratch"/*/AgencilCLI || $command == "$scratch"/*/AgencilCLI\ * ]]; then
      echo "$pid"
    fi
  done
}

descendants() {
  local child
  for child in $(pgrep -P "$1"); do
    echo "$child"
    descendants "$child"
  done
}

# swift-test starts the test helper in a process group of its own, so the runner's group alone misses the
# process that runs the tests: the tree is the group plus every descendant.
runner_tree() {
  { pgrep -g "$1" || true; descendants "$1"; } | sort -un
}

dump_and_kill() {
  local pid brokers tree
  echo "test.sh: the parallel pass outlived ${deadline}s; process tree and stacks follow" >&2
  ps -axo pid,ppid,pgid,etime,command >&2
  tree=$(runner_tree "$1")
  for pid in $tree; do
    sample "$pid" 3 -mayDie >&2 2>&1 || true
  done
  brokers=$(test_brokers)
  for pid in $brokers; do
    lsof -p "$pid" >&2 || true
  done
  # Every pid seen is kept, since one whose parent exits leaves the tree. The tree is stopped before the last look,
  # so it cannot start a process that escapes it; then every group it leads is killed, and the brokers again.
  # Repeated until a pass finds nothing new: each pass stops every known pid and its group, then adds the
  # descendants of all of them, so a child of an orphaned descendant is found too.
  local next pass
  kill -STOP -- "-$1" 2>/dev/null || true
  for pass in 1 2 3 4 5 6 7 8; do
    for pid in $tree; do
      kill -STOP -- "-$pid" "$pid" 2>/dev/null || true
    done
    next=$(printf '%s\n' $tree $(runner_tree "$1") $(for pid in $tree; do descendants "$pid"; done) | sed '/^$/d' | sort -un)
    [[ $next != "$tree" ]] || break
    tree=$next
  done
  kill -9 -- "-$1" 2>/dev/null || true
  for pid in $tree; do
    kill -9 -- "-$pid" "$pid" 2>/dev/null || true
  done
  kill -9 $brokers $(test_brokers) 2>/dev/null || true
}

status=0
if ((deadline == 0)); then
  swift test "${extra[@]}" --scratch-path "$scratch" 2>&1 | tee "$log" || status=$?
else
  # The runner leads its own process group (job control on only while it starts), and the subshell joins tee, so
  # the log is complete when the runner is reaped and a tee failure fails the pass, as the plain pipeline did.
  # Outside the terminal's foreground group the runner misses a Ctrl-C, so the wrapper passes it on. A trap only
  # records the signal and stops what has started; once both pids are known the stop is repeated and the wrapper
  # exits, so a signal that lands before either `$!` is read leaves nothing running.
  runner=
  watchdog=
  interrupted=0
  stop() {
    [[ -z $runner ]] || kill "-$1" -- "-$runner" 2>/dev/null || true
    [[ -z $watchdog ]] || kill "$watchdog" 2>/dev/null || true
  }
  trap 'interrupted=130; stop INT' INT
  trap 'interrupted=143; stop TERM' TERM
  set -m
  (swift test "${extra[@]}" --scratch-path "$scratch" 2>&1 | tee "$log") &
  runner=$!
  set +m
  # Until the deadline, TERM ends the watchdog and its sleep. Past it, TERM is ignored: the expiry is recorded first
  # and the dump and cleanup always run to the end. The sleep holds no output, so one that outlives a TERM between
  # its start and `nap=$!` cannot keep the output pipe open.
  (
    nap=
    trap '[[ -z $nap ]] || kill "$nap" 2>/dev/null || true; exit 0' TERM
    sleep "$deadline" >/dev/null 2>&1 &
    nap=$!
    wait "$nap"
    trap '' TERM
    kill -0 "$runner" 2>/dev/null || exit 0
    touch "$expired"
    dump_and_kill "$runner"
  ) &
  watchdog=$!
  ((interrupted == 130)) && stop INT
  ((interrupted == 143)) && stop TERM
  ((interrupted)) || wait "$runner" || status=$?
  ((interrupted == 130)) && stop INT
  ((interrupted == 143)) && stop TERM
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  trap - INT TERM
  ((interrupted == 0)) || exit "$interrupted"
fi
if [[ -f $expired ]]; then
  echo "test.sh: the parallel pass hung; not rerunning" >&2
  exit 1
fi
((status)) || exit 0

# A runner killed by a signal is a defect, not load: no test teardown ran, so every live test broker is orphaned.
# A serial rerun that passes would hide it, so the gate fails here.
# SwiftPM's line can be glued to the end of a test's line, so it is matched anywhere, not at a line start.
if crash=$(grep -m1 -oE 'error: Exited with unexpected signal code [0-9]+' "$log"); then
  echo "test.sh: the test runner was killed by a signal ($crash); not rerunning" >&2
  exit 1
fi

# "Suite Name failed after ..." names what to run again. A suite with a display name is printed in quotes and
# filtered by its type, the struct under its @Suite line. A suite whose type is not found, or none named at all
# (a build error), runs the whole suite again serially.
names=$(sed -nE 's/.*Suite "([^"]+)" failed after.*/\1/p; s/.*Suite ([A-Za-z0-9_]+) failed after.*/\1/p' "$log" | sort -u)
suites=()
while IFS= read -r name; do
  [[ -n $name ]] || continue
  if [[ $name =~ ^[A-Za-z0-9_]+$ ]]; then
    suites+=("$name")
  else
    type=$(grep -rh -A1 -F "@Suite(\"$name\"" Tests | sed -nE 's/^(final )?(struct|class|actor|enum) ([A-Za-z0-9_]+).*/\3/p' | head -1)
    if [[ -z $type ]]; then
      echo "test.sh: no type found for suite \"$name\", running the suite again serially" >&2
      exec swift test --skip-build --no-parallel "${skip[@]+"${skip[@]}"}" --scratch-path "$scratch"
    fi
    suites+=("$type")
  fi
done <<< "$names"
if [[ ${#suites[@]} -eq 0 ]]; then
  echo "test.sh: no failed suite named in the log, running the suite again serially" >&2
  exec swift test --skip-build --no-parallel "${skip[@]+"${skip[@]}"}" --scratch-path "$scratch"
fi

filter=$(IFS='|'; echo "${suites[*]}")
echo "test.sh: running again serially: ${suites[*]}" >&2
exec swift test --skip-build --no-parallel "${skip[@]+"${skip[@]}"}" --scratch-path "$scratch" --filter "$filter"
