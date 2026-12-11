# Shared by .buildkite/commands/auris-build-and-test.sh (real run) and
# .buildkite/lib/test-silent-trigger-replay.sh (replay of the 563 wedge).
# Required env: LOG_DIR, XCODEBUILD_PID, SIMULATOR_ID.
# Optional env, read ONCE when this file is sourced:
#   BUILDKITE_AURIS_TEST_START_DEADLINE (900), BUILDKITE_AURIS_TEST_PROGRESS_DEADLINE (300),
#   BUILDKITE_AURIS_TEST_TOTAL_DEADLINE (3600) — sourcing OVERWRITES the plain
#   TEST_*_DEADLINE names from these, so a harness that sets plain TEST_* names
#   must export them AFTER sourcing (test-silent-trigger-replay.sh does exactly that);
#   TEST_TICK (10, the watchdog loop's cadence in seconds, shortened by tests);
#   SILENCE_SAMPLE_AFTER (120), SAMPLE_BIN (/usr/bin/sample),
#   HOST_PGREP_PATTERN (CI-sim podcasts host).
# Both loops are silent until they act; each action is echoed to stderr so the
# step log records it.

TEST_START_DEADLINE="${BUILDKITE_AURIS_TEST_START_DEADLINE:-900}"
TEST_PROGRESS_DEADLINE="${BUILDKITE_AURIS_TEST_PROGRESS_DEADLINE:-300}"
TEST_TOTAL_DEADLINE="${BUILDKITE_AURIS_TEST_TOTAL_DEADLINE:-3600}"
TEST_TICK="${TEST_TICK:-10}"
SILENCE_SAMPLE_AFTER="${SILENCE_SAMPLE_AFTER:-120}"
SAMPLE_BIN="${SAMPLE_BIN:-/usr/bin/sample}"
HOST_PGREP_PATTERN="${HOST_PGREP_PATTERN:-CoreSimulator/Devices/$SIMULATOR_ID/.*podcasts\.app/podcasts( |$)}"

sample_host_pid() {
  # $1 = pid, $2 = artifact label
  local pid="$1" label="$2" rc
  if [ -f "$LOG_DIR/stall-sample-${label}.log" ] \
     || [ -f "$LOG_DIR/stall-sample-${label}.failed.log" ]; then
    return 0
  fi
  echo "stall sampler: sampling host pid $pid ($label) via $SAMPLE_BIN" >&2
  "$SAMPLE_BIN" "$pid" 5 -file "$LOG_DIR/stall-sample-${label}.log" > "$LOG_DIR/stall-sample-${label}.failed.log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f "$LOG_DIR/stall-sample-${label}.failed.log"
  else
    # A failed sample must not look like "no stall": keep its stderr
    # AND its exit status as an artifact (the glob uploads *.log).
    echo "sample exit status: $rc" >> "$LOG_DIR/stall-sample-${label}.failed.log"
    echo "stall sampler: sample of pid $pid FAILED (see stall-sample-${label}.failed.log)" >&2
  fi
}

progress_watchdog_loop() {
  # errexit and pipefail off: a process vanishing between the listing and its
  # status read must shorten the record, not kill the watchdog — a dead
  # watchdog means the tests run unwatched.
  set +e
  waited=0
  started=0
  # Progress is measured by the log growing, not by a particular line: XCTest and
  # Swift Testing write different formats, and a relaunch writes neither for as
  # long as it is failing to connect.
  last_size=0
  stalled=0
  while kill -0 "$XCODEBUILD_PID" 2>/dev/null; do
    if [ "$started" -eq 0 ] && grep -q "Testing started\|Test Case '-\[\|◇ Test " "$LOG_DIR/test.log" 2>/dev/null; then
      started=1
    fi
    if [ "$started" -eq 0 ] && [ "$waited" -ge "$TEST_START_DEADLINE" ]; then
      echo "runner never connected: no testing began within ${TEST_START_DEADLINE}s of xcodebuild starting" >&2
      kill "$XCODEBUILD_PID" 2>/dev/null
      exit 1
    fi
    if [ "$waited" -ge "$TEST_TOTAL_DEADLINE" ]; then
      echo "testing exceeded ${TEST_TOTAL_DEADLINE}s in total." >&2
      echo "Last test in flight: $(grep -E "Test Case .* started\.$|◇ Test .* started\.$" "$LOG_DIR/test.log" 2>/dev/null | tail -1)" >&2
      echo "Last test to report a result: $(grep -E "Test Case .*(passed|failed) \(|✔ Test |✘ Test " "$LOG_DIR/test.log" 2>/dev/null | tail -1)" >&2
      kill "$XCODEBUILD_PID" 2>/dev/null
      exit 2
    fi
    if [ "$started" -eq 1 ]; then
      size=$(wc -c < "$LOG_DIR/test.log" 2>/dev/null || echo 0)
      if [ "$size" -gt "$last_size" ]; then
        last_size=$size
        stalled=0
      else
        stalled=$((stalled + TEST_TICK))
        if [ "$stalled" -ge "$TEST_PROGRESS_DEADLINE" ]; then
          echo "no test output for ${TEST_PROGRESS_DEADLINE}s: the runner stopped making progress." >&2
          # The last test to start without finishing is the one it stopped on.
          echo "Last test in flight: $(grep -E "Test Case .* started\.$|◇ Test .* started\.$" "$LOG_DIR/test.log" 2>/dev/null | tail -1)" >&2
          echo "Last test to report a result: $(grep -E "Test Case .*(passed|failed) \(|✔ Test |✘ Test " "$LOG_DIR/test.log" 2>/dev/null | tail -1)" >&2
          kill "$XCODEBUILD_PID" 2>/dev/null
          exit 3
        fi
      fi
    fi
    # Per-tick trace: 563's watchdog never acted on an 18-minute silence, and
    # replay can't rule out environment. This records, every tick, when the
    # file grew ON THE MACHINE THAT RAN IT — so a silent run shows whether the
    # watchdog was alive and iterating, and what the file really did. It sits
    # AFTER the growth/stall update so `stalled` is this tick's value, in step
    # with the `size` beside it.
    echo "$(date +%Y-%m-%dT%H:%M:%S) waited=${waited} started=${started} stalled=${stalled} size=$(wc -c < "$LOG_DIR/test.log" 2>/dev/null || echo 0)" >> "$LOG_DIR/watchdog-alive.log"
    sleep "$TEST_TICK"
    waited=$((waited + TEST_TICK))
  done
}

stall_sampler_loop() {
  # Host-side stall sampler, two triggers. The simulator app is a host
  # process, so `sample(1)` from the agent can take the full thread picture
  # that xcodebuild's own spindumps miss ("No samples"). One sample per
  # pid/label, kept as an artifact.
  #
  # Trigger 1 — kit-reported stalls: the test bundle's own diagnostics
  # (STALL-REPORT, stderr through the test log) name a host pid once a test
  # runs past 30 s.
  #
  # Trigger 2 — silent hosts: 563 showed hosts that freeze in classes with NO
  # kit (no STALL-REPORT ever). test.log's byte size is the progress signal —
  # verified on 563: the wedge window (15:48:46.82 → 16:06:40.43) wrote
  # NOTHING to the log, consecutive file lines. If the size is unchanged for
  # SILENCE_SAMPLE_AFTER seconds, sample the CI-sim host process directly.
  # A healthy run always has test output well inside that window; a
  # legitimately quiet long test costs at most one 5 s sample per host pid.
  set +e
  last_log_size=-1
  silence_started=""
  silent_pid=""
  while kill -0 "$XCODEBUILD_PID" 2>/dev/null; do
    echo "$(date +%Y-%m-%dT%H:%M:%S) sampler size=$(wc -c < "$LOG_DIR/test.log" 2>/dev/null || echo 0) last=${last_log_size}" >> "$LOG_DIR/sampler-alive.log"
    line=$(grep -E "STALL-REPORT elapsed=([3-9][0-9]|[1-9][0-9]{2,})s" "$LOG_DIR/test.log" 2>/dev/null | tail -1)
    if [ -n "$line" ]; then
      pid=$(printf '%s\n' "$line" | sed -E 's/.*pid=([0-9]+).*/\1/')
      if [ -n "$pid" ] && [ "$pid" != "$line" ]; then
        sample_host_pid "$pid" "$pid"
      fi
    fi

    if [ -f "$LOG_DIR/test.log" ]; then
      size=$(wc -c < "$LOG_DIR/test.log" 2>/dev/null | tr -d ' ')
      now=$(date +%s)
      if [ "$size" != "$last_log_size" ]; then
        last_log_size="$size"
        silence_started=""
      elif [ -z "$silence_started" ]; then
        silence_started="$now"
      else
        if [ $((now - silence_started)) -ge "$SILENCE_SAMPLE_AFTER" ]; then
          host_pid=$(pgrep -f "$HOST_PGREP_PATTERN" | head -1)
          if [ -n "$host_pid" ] && [ "$host_pid" != "$silent_pid" ]; then
            echo "stall sampler: test.log silent for $SILENCE_SAMPLE_AFTER s — sampling host pid $host_pid" >&2
            sample_host_pid "$host_pid" "silent-${host_pid}"
            silent_pid="$host_pid"
          fi
        fi
      fi
    fi
    sleep 5
  done
}
