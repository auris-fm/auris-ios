# The test step's verdict for the test phase, shared by the pipeline step and
# its self-test so both exercise the same decision.
#
# The coverage guard, not xcodebuild's raw exit status, decides whether a red
# xcodebuild run fails the step — and only a red with real, listed failures is
# tolerated. The guard distinguishes its acceptances: exit 0 is a run with no
# test failures at all, exit 10 is a run whose failures are all on the
# known-failures list with the whole plan run. So a red xcodebuild beside a
# guard 10 is the known-failures case and passes; a red xcodebuild beside a
# guard 0 is exactly the infrastructure failure the guard cannot see, and
# stays red; the two agreeing on green passes; and a guard rejection — an
# unlisted failure, missing coverage, an unreadable bundle — is never
# tolerated, whichever way xcodebuild went. A green xcodebuild beside a guard
# 10 means the two disagree about whether anything failed, and fails.

# tests_verdict TEST_STATUS COVERAGE_STATUS
# Exits with the step's exit code for the test phase. Prints one line saying
# what a red xcodebuild was taken to mean, so the step's output explains its
# verdict.
tests_verdict() {
  test_status="$1"
  coverage_status="$2"
  if [ "$coverage_status" -eq 10 ]; then
    if [ "$test_status" -eq 0 ]; then
      echo "xcodebuild reported no failing tests but the coverage guard counted known failures; the disagreement fails the step."
      return 10
    fi
    echo "xcodebuild exited $test_status, and the coverage guard accepted the run: every failing test is on the known-failures list and the whole plan ran."
    return 0
  fi
  if [ "$coverage_status" -ne 0 ]; then
    echo "the coverage guard rejected the run (exit $coverage_status): an unlisted failure, missing coverage, or a bundle it could not read."
    return "$coverage_status"
  fi
  if [ "$test_status" -ne 0 ]; then
    echo "xcodebuild exited $test_status with no test failures; that is an infrastructure failure the coverage guard cannot see, so the step stays red."
    return "$test_status"
  fi
  return 0
}

# result_bundle_gate MAIN_BUNDLE STRICT_BUNDLE TEST_STATUS COVERAGE_STATUS STRICT_STATUS
# The upload decision for both result bundles, shared by the pipeline step and
# its self-test so the tested code is the code that runs. The main bundle is
# wanted exactly when the verdict — tests_verdict, not the raw statuses — is
# red: a coverage exit 10 beside a red xcodebuild is a green (known-failures)
# run and must not ship a bundle. The strict voice-resolution bundle follows
# its own plan's status. A red run zips the bundle for upload and removes the
# directory; a green run keeps nothing. Logs are untouched either way.
result_bundle_gate() {
  local main_bundle="$1" strict_bundle="$2"
  local test_status="$3" coverage_status="$4" strict_status="$5"
  local log_dir
  log_dir="$(dirname "$main_bundle")"
  # A failed zip must not abort the step under its errexit before the Result
  # block runs: log it, keep the directory (its .log siblings and the Result
  # section stay reachable), and let the verdict decide the exit.
  gate_zip() {
    if (cd "$log_dir" && zip -qry "$(basename "$1").zip" "$(basename "$1")"); then
      rm -rf "$1"
    else
      # A killed or disk-full zip can leave a partial archive that the
      # artifact glob would upload as the result; remove it and keep only
      # the directory for inspection.
      rm -f "$1.zip"
      echo "zip of $(basename "$1") failed; the bundle directory is kept for inspection"
    fi
  }
  if ! tests_verdict "$test_status" "$coverage_status" >/dev/null; then
    [ -d "$main_bundle" ] && gate_zip "$main_bundle"
  elif [ -d "$main_bundle" ]; then
    rm -rf "$main_bundle"
    echo "green run: result bundle not uploaded and removed"
  fi
  if [ "$strict_status" -ne 0 ] && [ -d "$strict_bundle" ]; then
    gate_zip "$strict_bundle"
  elif [ -d "$strict_bundle" ]; then
    rm -rf "$strict_bundle"
    echo "strict plan green: its result bundle not uploaded and removed"
  fi
}

# step_result
# The step's final block: prints the Result section and exits with the step's
# exit code. Reads the statuses by the variable names the pipeline step sets —
# TEST_STATUS, COVERAGE_STATUS, one per self-test, and IB_CLEANUP_STATUS — so
# the caller is one line and the self-test can exercise the exact code that
# runs in CI by setting the same names. Must run in the step's own shell: it
# exits the process.
step_result() {
  # Ends in exit or return either way, and every status here is an expected,
  # handled value: errexit must not end the block at the first non-zero gate
  # before its messages are printed.
  set +e
  echo "--- :result: Result"
  echo "xcodebuild exit: $TEST_STATUS"
  echo "coverage check exit: $COVERAGE_STATUS"
  # Every self-test in one list, so a new one is added here and cannot be
  # printed without also being checked: a red self-test must redden the step.
  # Each entry is VARIABLE|message; the status is read by name with eval.
  SELF_TESTS="\
SELFTEST_STATUS|the coverage guard did not prove it can fail
BUILD_STEP_SELFTEST_STATUS|the build step did not prove it can be killed and still report why
WATCHDOG_SELFTEST_STATUS|the watchdog did not prove it can stop a run
REPLAY_SELFTEST_STATUS|the silent-trigger replay did not prove the guards fire on a wedged log
BUILD_WATCHDOG_SELFTEST_STATUS|the build watchdog did not prove it can stop a build
IB_SELFTEST_STATUS|the Interface Builder cleanup did not prove it kills only what it recorded
CANCEL_SELFTEST_STATUS|a cancelled job would skip the exit cleanup
GRANTS_SELFTEST_STATUS|the grants step did not prove it retries a not-ready privacy service
FILTER_SELFTEST_STATUS|the live log would lose a failure's detail
VERDICT_SELFTEST_STATUS|the step verdict did not prove it trusts the guard
BETA_UPLOAD_SELFTEST_STATUS|the beta-upload step did not prove it refuses a misconfigured agent
RELEASE_ARTIFACT_SELFTEST_STATUS|the release-artifact gate did not prove it refuses a bad bundle
RETRY_SELFTEST_STATUS|the startup-race retry did not prove it resets and retries once
STRICT_VOICE_GATE_SELFTEST_STATUS|the strict-voice gate did not prove when the plan runs and when it skips
DRAFT_SKIP_SELFTEST_STATUS|the draft-PR skip did not prove every PR step carries the condition
SELFTEST_LAUNCH_COVERAGE_STATUS|a lib self-test is not launched by this step
MAIN_SUITE_SKIP_SELFTEST_STATUS|the main-suite skip guard did not prove when main may skip the suite
MAIN_SUITE_UPLOAD_SELFTEST_STATUS|the pipeline-upload generator did not prove which steps it uploads"
  # One pass: every status is printed, and the first failure is remembered so it
  # can end the step after the loop (all of them are visible, not just the first).
  SELF_TEST_FAILED=""
  SELF_TEST_FAILED_STATUS=0
  while IFS='|' read -r name message; do
    status="$(eval "echo \"\${$name}\"")"
    echo "$name ($message): exit $status"
    if [ "$status" -ne 0 ] && [ -z "$SELF_TEST_FAILED" ]; then
      SELF_TEST_FAILED="$name|$message"
      SELF_TEST_FAILED_STATUS="$status"
    fi
  done <<EOF
$SELF_TESTS
EOF
  echo "strict voice-resolution plan exit: $STRICT_VOICE_RESOLUTION_STATUS"
  if [ "${STRICT_VOICE_RESOLUTION_SKIPPED:-0}" -eq 1 ]; then
    echo "strict voice-resolution plan: skipped (no voice or CI change on this branch)"
  else
    echo "strict voice-resolution runner started: $STRICT_VOICE_RESOLUTION_RUNNER_STARTED"
  fi
  # The verdict is decided in one place, tests_verdict above: a red xcodebuild
  # passes only beside a guard 10. No gate on the raw status exists outside it,
  # so a known-only run cannot exit red here however the lines are ordered.
  VERDICT_OUT="$(tests_verdict "$TEST_STATUS" "$COVERAGE_STATUS")"
  TESTS_VERDICT=$?
  [ -n "$VERDICT_OUT" ] && echo "$VERDICT_OUT"
  # The first red self-test ends the step, after every one was printed above so
  # the log names them all rather than only the first.
  if [ -n "$SELF_TEST_FAILED" ]; then
    echo "${SELF_TEST_FAILED#*|}"
    exit "$SELF_TEST_FAILED_STATUS"
  fi
  if [ "$STRICT_VOICE_RESOLUTION_STATUS" -ne 0 ]; then
    # A runner that never connected says nothing about voice resolution: that
    # failure is CI infrastructure. Only an actual test failure in the strict
    # plan can claim the regression.
    if [ "$STRICT_VOICE_RESOLUTION_RUNNER_STARTED" -eq 0 ]; then
      echo "the strict voice-resolution plan's test runner never started a test"
    else
      echo "the strict voice-resolution plan failed: voice lookup still reaches the cooperative pool"
    fi
    exit "$STRICT_VOICE_RESOLUTION_STATUS"
  fi
  [ "$TESTS_VERDICT" -eq 0 ] || exit "$TESTS_VERDICT"
  [ "$IB_CLEANUP_STATUS" -eq 0 ] || { echo "this build's Interface Builder processes could not all be stopped"; exit "$IB_CLEANUP_STATUS"; }
  echo "Build and full plan passed."
  return 0
}
