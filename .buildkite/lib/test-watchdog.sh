#!/bin/bash
# Prove each way the watchdog can stop a run, with a stub in place of xcodebuild.
#
# The watchdog body is SOURCED from lib/progress-guards.sh — the same file the
# pipeline script sources — so this proves the code that runs. Deadlines are
# shortened so the cases take seconds; the shapes are the real ones.
#
# Each case asserts the exit status and that the report names what was running: a
# stop that says nothing leaves the next person to guess which test hung.
#
# The no-progress window must stay above the pipeline's maximum per-test execution
# allowance. Below it, this would kill a test xcodebuild was about to time out and
# name itself, and the report would lose that name.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
GUARDS="$HERE/progress-guards.sh"
POLL=5

# Runner: sources the shared guards, then calls the real loop. Deadlines go in
# via BUILDKITE_AURIS_TEST_* because the lib reads them ONCE at source time;
# TEST_TICK shortens the loop cadence to keep the cases in seconds.
make_runner() {
  local out="$1"
  cat > "$out" <<RUNNER
#!/bin/bash
export LOG_DIR="\$1" XCODEBUILD_PID="\$2"
export BUILDKITE_AURIS_TEST_START_DEADLINE="\$3"
export BUILDKITE_AURIS_TEST_PROGRESS_DEADLINE="\$4"
export BUILDKITE_AURIS_TEST_TOTAL_DEADLINE="\$5"
export TEST_TICK=5
. "$GUARDS"
progress_watchdog_loop
RUNNER
}

run_case() {
  local name="$1" behaviour="$2" expect="$3" expect_text="$4"
  local dir; dir=$(mktemp -d)
  mkdir -p "$dir/artifacts"
  local LOG_DIR="$dir/artifacts"
  : > "$LOG_DIR/test.log"
  make_runner "$dir/watchdog.sh"

  case "$behaviour" in
    silent)      ( sleep 300 ) & ;;
    start-stall) ( sleep 1; echo "Testing started"; echo "Test Case '-[X.Y testZ]' started."; sleep 300 ) >> "$LOG_DIR/test.log" & ;;
    slow)        ( sleep 1; echo "Testing started"; for i in $(seq 1 40); do echo "Test Case '-[X.Y test$i]' passed (0.1 seconds)."; sleep 3; done ) >> "$LOG_DIR/test.log" & ;;
    healthy)     ( sleep 1; echo "Testing started"; for i in $(seq 1 4); do echo "Test Case '-[X.Y test$i]' passed (0.1 seconds)."; sleep 2; done ) >> "$LOG_DIR/test.log" & ;;
  esac
  local stub=$!

  bash "$dir/watchdog.sh" "$LOG_DIR" "$stub" 20 20 40 2>"$dir/verdict.txt"
  local status=$?
  wait "$stub" 2>/dev/null

  local ok=1
  [ "$status" -eq "$expect" ] || ok=0
  if [ -n "$expect_text" ] && ! grep -q "$expect_text" "$dir/verdict.txt"; then ok=0; fi
  if [ "$ok" -eq 1 ]; then echo "PASS  $name"; else echo "FAIL  $name (status $status, wanted $expect)"; fi
  sed 's/^/        /' "$dir/verdict.txt"
  rm -rf "$dir"
  return $((1 - ok))
}

fails=0
run_case "testing never starts" silent 1 "runner never connected" || fails=$((fails+1))
run_case "starts then stops making progress" start-stall 3 "testZ" || fails=$((fails+1))
run_case "keeps running past the total cap" slow 2 "exceeded" || fails=$((fails+1))
run_case "a healthy run is left alone" healthy 0 "" || fails=$((fails+1))

if [ "$fails" -eq 0 ]; then
  echo "4/4 watchdog cases behaved as intended"
else
  echo "$fails watchdog case(s) did not behave as intended"
fi
exit "$fails"
