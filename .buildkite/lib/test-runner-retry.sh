#!/bin/bash
# Run the REAL test phase AND its startup-race retry — the run_test_phase
# function, the permissions grant, and the retry call site — with stub
# xcodebuild and xcrun earlier in PATH.
#
# The startup race ("The test runner hung before establishing connection") is
# a testmanagerd readiness-notification race, not a test failure: the app's
# XCTest bootstrap waits for a notify that never arrives, so the session never
# pairs. The retry must fire on exactly that signature — and never on a real
# test failure — and give up after one attempt.
set -u
# The fixture creates a stub device and a TCC database; keep both out of the
# real HOME, like the grants self-test does.
HOME_REAL="$HOME"
HOME="$(mktemp -d)"; export HOME
trap 'rm -rf "$HOME"' EXIT
SCRIPT="$(cd "$(dirname "$0")/../commands" && pwd)/auris-build-and-test.sh"
LIBDIR="$(cd "$(dirname "$0")" && pwd)"
PASS=0; FAIL=0
report() { if [ "$1" -eq 0 ]; then echo "PASS  $2"; PASS=$((PASS+1)); else echo "FAIL  $2"; FAIL=$((FAIL+1)); fi; }

# Functions, verbatim: name-anchored extraction, same convention as the grants
# self-test. run_test_phase ends at the "}" after its "return $TEST_STATUS".
extract_fn() {
  local fn="$1"
  # Grants-style extraction: from the name line to the first closing brace at
  # column 0. Every function these cases need keeps all inner braces indented,
  # so the first column-0 "}" is the function's own end.
  awk -v fn="$fn" 'index($0, fn "() {") == 1 {f=1} f{print} f && index($0, "}") == 1 {exit}' "$SCRIPT"
}

# The retry call site, verbatim: the first attempt, the signature gate, the
# reset, the re-grant, and the bounded single retry.
# The shared backstop and the main phase's call site, verbatim: from the
# doc-comment marker through the "End of the startup-race backstop." marker.
# Copying the real lines word for word keeps this self-test from drifting
# from the script's actual call site.
extract_retry_site() {
  awk 'index($0, "# Backstop retry for the test-runner startup race") == 1 {f=1}
       f{print}
       f && index($0, "End of the startup-race backstop") > 0 {exit}' "$SCRIPT"
}

# The strict plan's call site, verbatim, by its own markers.
extract_strict_site() {
  awk 'index($0, "# Strict plan: start of the phase'"'"'s verbatim call site") == 1 {f=1}
       f{print}
       f && index($0, "# Strict plan: end of the phase'"'"'s verbatim call site") > 0 {exit}' "$SCRIPT"
}

make_stubs() {
  local dir="$1" script="$2" mode="${3:-main}"
  mkdir -p "$dir/bin"
  # xcodebuild stub: each invocation records itself, so assertions can count
  # attempts. Attempt 1 behaves per the case; later attempts always pass,
  # except race2, where the race strikes again.
  cat > "$dir/bin/xcodebuild" <<STUB
#!/bin/bash
N=\$(cat "$dir/attempts" 2>/dev/null || echo 0)
N=\$((N+1)); echo "\$N" > "$dir/attempts"
echo "attempt \$N" >> "$dir/xcodebuild-calls"
case "\$1" in
  test-without-building)
    if [ "$mode" = strict ]; then
      # Like the real xcodebuild, the stub refuses a result bundle path that
      # already exists. The first attempt's hang leaves one behind unless the
      # phase removed it before retrying - exactly the bug this case guards.
      RB="$dir/artifacts/auris-strict-voice-resolution.xcresult"
      if [ "\$N" -ne 1 ] && [ -d "\$RB" ]; then
        echo "xcodebuild: error: result bundle path already exists" >&2
        exit 1
      fi
      if [ "\$N" -eq 1 ]; then mkdir -p "\$RB"; fi
    fi
    if [ "\$N" -eq 2 ] && [ "$script" != "race2" ] || [ "\$N" -gt 2 ]; then
      echo "Testing started"
      sleep 1
      echo "Test Case '-[X.Y testA]' passed (0.1 seconds)."
      echo "Executed 1 test, with 0 failures (0 unexpected) in 1.0 (1.0) seconds"
      echo "** TEST SUCCEEDED **"
      exit 0
    fi
    echo "Testing started"
    sleep 1
    if [ "$script" = "testfail" ]; then
      echo "Test Case '-[X.Y testA]' failed (0.1 seconds)."
      echo "Testing failed:"
    elif [ "$script" = "progress-then-signature" ]; then
      # Real test progress, then the signature as a relaunch diagnostic: a
      # failure the backstop must NOT react to.
      echo "Test Case '-[X.Y testA]' passed (0.1 seconds)."
      echo "Restarting after unexpected exit, crash, or test timeout"
      echo "podcasts (12345) encountered an error (The test runner hung before establishing connection.)"
    elif [ "$script" = "phrase-in-test-output" ]; then
      # The full suffix, with no runner process prefix and no test case
      # marker: only the anchored diagnostic may read as the race, not the
      # words appearing in output.
      echo "Testing started"
      echo "captured output: encountered an error (The test runner hung before establishing connection.)"
    else
      # Indented like the real capture: xcodebuild emits the diagnostic with
      # a leading tab (verified against /tmp/hr8, hr12, hr13, hr15-1).
      printf '\tpodcasts (12345) encountered an error (The test runner hung before establishing connection.)\n'
    fi
    echo "** TEST FAILED **"
    exit 1
    ;;
esac
exit 1
STUB
  chmod +x "$dir/bin/xcodebuild"
  # xcrun stub: simctl shutdown/erase log themselves, bootstatus and privacy
  # succeed, `list devices` reports the stub device Booted.
  cat > "$dir/bin/xcrun" <<STUB
#!/bin/bash
case "\$1 \$2" in
  "simctl shutdown") echo "simctl shutdown" >> "$dir/xcrun-calls"; exit 0 ;;
  "simctl erase")    echo "simctl erase" >> "$dir/xcrun-calls"; exit 0 ;;
  "simctl bootstatus") exit 0 ;;
  "simctl list")     echo "    stub-sim (Booted)"; exit 0 ;;
  "simctl privacy")  echo "simctl privacy \$5" >> "$dir/xcrun-calls"; exit 0 ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$dir/bin/xcrun"
  # Test host app for the grants step to read and grant against.
  mkdir -p "$dir/dd/Build/Products/Debug-iphonesimulator/podcasts.app"
  cat > "$dir/dd/Build/Products/Debug-iphonesimulator/podcasts.app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>fm.auris.stub</string></dict></plist>
PLIST
  # The TCC database the grants step writes to must exist and be fresh: rows
  # from an earlier case would make the verify SELECT return several rows and
  # read as unverified.
  rm -f "$HOME/Library/Developer/CoreSimulator/Devices/stub-sim/data/Library/TCC/TCC.db"
  mkdir -p "$HOME/Library/Developer/CoreSimulator/Devices/stub-sim/data/Library/TCC"
  sqlite3 "$HOME/Library/Developer/CoreSimulator/Devices/stub-sim/data/Library/TCC/TCC.db" \
    "CREATE TABLE IF NOT EXISTS access (service TEXT,client TEXT,client_type INTEGER,auth_value INTEGER,auth_reason INTEGER,auth_version INTEGER,indirect_object_identifier TEXT,flags INTEGER,last_modified INTEGER,PRIMARY KEY (service,client));"
}

run_case() {
  local name="$1" script="$2" want_status="$3" want_text="$4" want_attempts="$5" want_erases="$6" want_verdict="${7:-}"
  local dir; dir=$(mktemp -d)
  make_stubs "$dir" "$script"
  mkdir -p "$dir/artifacts"
  {
    echo 'set -euo pipefail'
    echo "LOG_DIR=\"$dir/artifacts\""
    echo "SIMULATOR_ID=\"stub-sim\"; CI_SIMULATOR_NAME=\"stub-sim\"; DERIVED=\"$dir/dd\""
    echo 'TEST_START_DEADLINE=60; TEST_PROGRESS_DEADLINE=60; TEST_TOTAL_DEADLINE=120'
    # Each function's last distinctive line: the extraction ends at the "}"
    # after that line, so a wrong anchor would run to end of file.
    extract_fn wait_simulator_ready
    extract_fn tcc_service_name
    extract_fn tcc_grant
    extract_fn grant_via_simctl
    extract_fn grant_via_tcc
    extract_fn grant_test_permissions
    extract_fn grant_permissions
    extract_fn run_test_phase
    # The trap is installed before the extracted call site too: the gate's
    # exit fires before a trap registered only below it would ever be
    # installed.
    # One EXIT trap, registered before the gate code so the gate's own exit
    # paths (reset or grant failure) still report. A second registration would
    # replace this one, not add to it.
    echo "AURIS_LIB_DIR='$LIBDIR'"
    echo 'trap '"'"'echo "STEP_STATUS=$TEST_STATUS"'"'"' EXIT'
    extract_retry_site
    # The run's real ending: after the gate, the step evaluates coverage and
    # prints the Result block. Running it proves a plain test failure still
    # reaches that path instead of being lost at the gate.
    echo "source \"$LIBDIR/step-verdict.sh\""
    echo 'COVERAGE_STATUS=0; SELFTEST_STATUS=0; BUILD_STEP_SELFTEST_STATUS=0'
    echo 'WATCHDOG_SELFTEST_STATUS=0; BUILD_WATCHDOG_SELFTEST_STATUS=0'
    echo 'CANCEL_SELFTEST_STATUS=0; IB_SELFTEST_STATUS=0; GRANTS_SELFTEST_STATUS=0'
    echo 'FILTER_SELFTEST_STATUS=0; VERDICT_SELFTEST_STATUS=0; BETA_UPLOAD_SELFTEST_STATUS=0'
    echo 'REPLAY_SELFTEST_STATUS=0; RETRY_SELFTEST_STATUS=0; IB_CLEANUP_STATUS=0'
    echo 'STRICT_VOICE_GATE_SELFTEST_STATUS=0'
    echo 'STRICT_VOICE_RESOLUTION_STATUS=0'
    echo 'STRICT_VOICE_RESOLUTION_RUNNER_STARTED=1'

    # step_result exits the child with the step's verdict; the EXIT trap has
    # already been registered, so the status line prints either way.
    echo 'step_result'
  } > "$dir/step.sh"
  local rc=0
  PATH="$dir/bin:$PATH" timeout 240 bash "$dir/step.sh" > "$dir/out.txt" 2>&1 || rc=$?
  local ok=0
  [ "$rc" -eq "$want_status" ] || ok=1
  # A red case must reach the verdict's final rejection, not merely print an
  # early status line: a bypassed verdict would exit 0 and fail this check.
  grep -q "STEP_STATUS=$want_status" "$dir/out.txt" || ok=1
  if [ -n "$want_text" ] && ! grep -q "$want_text" "$dir/out.txt"; then ok=1; fi
  # The gate's behaviour, not just its status: how many times xcodebuild ran
  # and how many erases happened. A second-strike case that never retried
  # would otherwise read as green.
  local attempts erases
  attempts=$(cat "$dir/attempts" 2>/dev/null || echo 0)
  erases=$(grep -c "simctl erase" "$dir/xcrun-calls" 2>/dev/null || echo 0)
  if [ "$attempts" -ne "$want_attempts" ]; then ok=1; fi
  if [ "$erases" -ne "$want_erases" ]; then ok=1; fi
  # Erase wipes TCC permissions, so every reset must be followed by a privacy
  # re-grant before the retry runs; without the reset, none is expected.
  local privacy_after_reset=0
  if [ "$erases" -gt 0 ]; then
    privacy_after_reset=$(awk '/simctl erase/{seen=1} seen && /simctl privacy/{c++} END{print c+0}' "$dir/xcrun-calls" 2>/dev/null)
    [ "$privacy_after_reset" -ge 1 ] || ok=1
  fi
  if [ -n "$want_verdict" ] && ! grep -q "$want_verdict" "$dir/out.txt"; then ok=1; fi
  # The verdict block must actually complete: a missing status variable aborts
  # it midway, and an earlier assertion could then read as a green run.
  if [ "$want_status" -eq 0 ] && ! grep -q "Build and full plan passed." "$dir/out.txt"; then ok=1; fi
  # Both permissions the erase wiped must be re-granted: microphone through
  # simctl (logged above) and speech recognition through the TCC database,
  # which is how the real grants step grants it.
  if [ "$erases" -gt 0 ]; then
    local speech_row
    speech_row=$(sqlite3 "$HOME/Library/Developer/CoreSimulator/Devices/stub-sim/data/Library/TCC/TCC.db" \
      "SELECT auth_value FROM access WHERE service='kTCCServiceSpeechRecognition' AND client='fm.auris.stub';" 2>/dev/null)
    [ "$speech_row" = "2" ] || ok=1
  fi
  report "$ok" "$name (rc=$rc want=$want_status, attempts=$attempts want=$want_attempts, erases=$erases want=$want_erases, privacy-after-reset=$privacy_after_reset)"
  sed 's/^/        /' "$dir/out.txt" | tail -5
  if [ "${SHOW_CALLS:-}" = 1 ]; then
    echo "        xcodebuild attempts: $(cat "$dir/attempts" 2>/dev/null || echo 0), erases: $(grep -c "simctl erase" "$dir/xcrun-calls" 2>/dev/null || echo 0)"
  fi
  [ "${KEEP:-}" = 1 ] || rm -rf "$dir"
}

# The strict voice-resolution plan goes through the SAME backstop function.
# This drives it with the plan's own phase function and log: a first attempt
# that hangs (and leaves a result bundle behind, as the real runner's partial
# output would) must be followed by a second attempt that actually runs - the
# bundle-refusal bug that a main-phase-only self-test could not see.
run_strict_case() {
  local name="$1" want_status="$2" want_attempts="$3" want_erases="$4"
  local dir; dir=$(mktemp -d)
  make_stubs "$dir" strict strict
  mkdir -p "$dir/artifacts"
  {
    echo 'set -euo pipefail'
    echo "LOG_DIR=\"$dir/artifacts\""
    echo "SIMULATOR_ID=\"stub-sim\"; CI_SIMULATOR_NAME=\"stub-sim\"; DERIVED=\"$dir/dd\""
    echo 'TEST_START_DEADLINE=60; TEST_PROGRESS_DEADLINE=60; TEST_TOTAL_DEADLINE=120'
    extract_fn wait_simulator_ready
    extract_fn tcc_service_name
    extract_fn tcc_grant
    extract_fn grant_via_simctl
    extract_fn grant_via_tcc
    extract_fn grant_test_permissions
    extract_fn grant_permissions
    extract_fn run_strict_voice_resolution_phase
    extract_fn startup_race_backstop
    # The extracted strict call site consults the gate and the changed-files
    # helper, so both real bodies must be present here too.
    extract_fn strict_voice_plan_should_run
    extract_fn strict_voice_changed_files
    echo "AURIS_LIB_DIR='$LIBDIR'"
    echo 'trap '"'"'echo "STEP_STATUS=$STRICT_VOICE_RESOLUTION_STATUS"'"'"' EXIT'
    # The flags the shared backstop records into; initialized here, outside the
    # call site itself.
    echo 'BACKSTOP_FIRED=0; BACKSTOP_ATTEMPT1_LOGS=""'
    # Before the extracted call site, not after: the site executes inline at
    # its own position in step.sh, and on the gated call site the branch is
    # what decides the plan runs at all. Set here, it is in place before that
    # line runs; set after (as it once was), the plan skipped and the case
    # failed with attempts=0. Main always runs the plan, so these cases
    # exercise the phase and its backstop, never the skip path.
    echo 'BUILDKITE_BRANCH=main'
    extract_strict_site
    echo 'REPLAY_SELFTEST_STATUS=0; RETRY_SELFTEST_STATUS=0; IB_CLEANUP_STATUS=0'
    echo 'SELFTEST_STATUS=0; BUILD_STEP_SELFTEST_STATUS=0; WATCHDOG_SELFTEST_STATUS=0'
    echo 'BUILD_WATCHDOG_SELFTEST_STATUS=0; IB_SELFTEST_STATUS=0; CANCEL_SELFTEST_STATUS=0'
    echo 'GRANTS_SELFTEST_STATUS=0; FILTER_SELFTEST_STATUS=0; VERDICT_SELFTEST_STATUS=0'
    echo 'BETA_UPLOAD_SELFTEST_STATUS=0'
    echo 'STRICT_VOICE_GATE_SELFTEST_STATUS=0'
    echo 'TEST_STATUS=0; COVERAGE_STATUS=0'
    echo "source \"$LIBDIR/step-verdict.sh\""
    echo 'step_result'
  } > "$dir/step.sh"
  local rc=0
  PATH="$dir/bin:$PATH" timeout 240 bash "$dir/step.sh" > "$dir/out.txt" 2>&1 || rc=$?
  local ok=0
  [ "$rc" -eq "$want_status" ] || ok=1
  grep -q "STEP_STATUS=$want_status" "$dir/out.txt" || ok=1
  local attempts erases
  attempts=$(cat "$dir/attempts" 2>/dev/null || echo 0)
  erases=$(grep -c "simctl erase" "$dir/xcrun-calls" 2>/dev/null || echo 0)
  [ "$attempts" -ne "$want_attempts" ] && ok=1
  [ "$erases" -ne "$want_erases" ] && ok=1
  [ -f "$dir/artifacts/strict-voice-resolution-attempt1.log" ] || ok=1
  if [ "$want_status" -eq 0 ] && ! grep -q "Build and full plan passed." "$dir/out.txt"; then ok=1; fi
  report "$ok" "$name (rc=$rc want=$want_status, attempts=$attempts want=$want_attempts, erases=$erases want=$want_erases)"
  sed 's/^/        /' "$dir/out.txt" | tail -4
  [ "${KEEP:-}" = 1 ] || rm -rf "$dir"
}

run_case "startup race before any test runs is retried once and recovers" race 0 "startup race" 2 1
run_case "a real test failure is not retried and reaches the Result block" testfail 1 "" 1 0 "stays red."
run_case "a race on attempt 2 gives up after one retry" race2 1 "" 2 1 "stays red."
run_case "signature after real test progress is not retried" progress-then-signature 1 "" 1 0 "stays red."
run_case "the bare phrase in a test's output is not retried" phrase-in-test-output 1 "" 1 0 "stays red."

run_strict_case "the strict plan's startup race is retried once despite the leftover bundle" 0 2 1

echo "----"
# The fixture must leave nothing under the real HOME: the stub device and its
# TCC database belong to the case's sandbox only.
if [ -e "${HOME_REAL:-$HOME}/Library/Developer/CoreSimulator/Devices/stub-sim" ]; then
  echo "FAIL  the fixture left stub-sim under the real HOME"
  FAIL=$((FAIL+1))
else
  echo "PASS  no stub-sim under the real HOME"
fi

echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
