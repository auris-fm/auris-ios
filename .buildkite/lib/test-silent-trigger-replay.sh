#!/bin/bash
# Red-test harness for the wedge family in BK 563: replays the observed log
# timing — a burst of test output, then NOTHING for 17m54s while the host is
# wedged — against the REAL watchdog and sampler loops from
# progress-guards.sh, with deadlines compressed 10x-25x so the whole replay
# finishes in under a minute.
#
#   real timing                      replay timing
#   burst 330 lines in <1 s          burst 330 lines at t=0
#   silence 1074 s                   silence >=  SILENCE_SAMPLE_AFTER (12 s)
#   watchdog progress deadline 300 s TEST_PROGRESS_DEADLINE=60 s
#
# It exports its plain TEST_* deadlines AFTER sourcing progress-guards.sh on
# purpose: the lib bakes its defaults at source time and would overwrite them.
#
# Passes iff, on this timing:
#   1. the watchdog kills the (stub) xcodebuild with the no-progress verdict
#      AND the stub is actually dead afterwards (not merely signalled)
#   2. the sampler samples the host pid before the kill lands
# Exit 0 = both held; nonzero otherwise.
#
# Fault-injection seams, so every check can be seen to fail on purpose:
#   HOST_PGREP_PATTERN (lib env, respected here) — set to an unmatchable
#     pattern and the sampler's "did NOT fire" branch runs;
#   SAMPLE_BIN (lib env) — point at a delayed stub and the order check's
#     "fired only AFTER the kill" branch runs;
#   FAULT_NO_KILL=1 — a stub writer keeps appending through the silence
#     window and the watchdog's "did NOT kill" branch runs;
#   FAULT_STUB_IMMUNE=1 — the stub xcodebuild traps SIGTERM, survives the
#     kill, and the "stub survived the kill" branch runs;
#   FAULT_NO_WATCHDOG=1 — the watchdog loop never starts on a fully silent
#     log: the exact condition suspected on 563. Its "did NOT kill" branch
#     fires, so the check catches a silent run the watchdog never acts on.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
# Per-run device id: pgrep matches argv, so a stub orphaned by a killed or
# cancelled run still matches a hardcoded id in the NEXT run's pattern (the
# gone temp dir is irrelevant). Deriving it from $$ means only this run's
# stub can match.
export SIMULATOR_ID="FAKE-DEVICE-$$"
# The lib sets SAMPLE_BIN at source time ("${SAMPLE_BIN:-/usr/bin/sample}"),
# so after sourcing an external SAMPLE_BIN is indistinguishable from the
# default. Save the caller's value NOW; the stub decision below checks this.
CALLER_SAMPLE_BIN="${SAMPLE_BIN:-}"
# shellcheck source=progress-guards.sh
source "$HERE/progress-guards.sh"

tmp=$(mktemp -d /tmp/silent-replay.XXXXXX)
export LOG_DIR="$tmp"
{
  echo "Test Suite 'All tests' started at 2026-12-10 15:48:20.000"
  echo "Test Case '-[PocketCastsTests.AssemblyModelPairInjectionTests test_buildWithClientFactoryAlone_builds]' started."
  awk 'BEGIN{for(i=0;i<330;i++) printf "2026-12-10 15:48:46 stub line %d\n", i}'
  # ...then nothing, exactly like 563 lines 481 -> 482.
} > "$LOG_DIR/test.log"

# Stub xcodebuild == any long-lived process; the watchdog kills THIS pid.
# FAULT_STUB_IMMUNE=1: the stub traps SIGTERM so the kill is delivered but
# the process survives — proving the alive check catches a failed kill.
if [ "${FAULT_STUB_IMMUNE:-0}" = "1" ]; then
  printf '#!/bin/bash\ntrap "" TERM\nsleep 600\n' > "$tmp/immune-stub.sh"
  chmod +x "$tmp/immune-stub.sh"
  "$tmp/immune-stub.sh" >/dev/null 2>&1 & export XCODEBUILD_PID=$!
else
  sleep 120 >/dev/null 2>&1 & export XCODEBUILD_PID=$!
fi
# Stub test host: argv carries the pgrep pattern the sampler searches for.
# Stub host: a script whose PATH is the process's whole command line, so
# pgrep -f sees exactly what the real host shows.
mkdir -p "$tmp/CoreSimulator/Devices/$SIMULATOR_ID/data/Containers/Bundle/Application/X/podcasts.app"
printf '#!/bin/bash\nsleep 120\n' > "$tmp/CoreSimulator/Devices/$SIMULATOR_ID/data/Containers/Bundle/Application/X/podcasts.app/podcasts"
chmod +x "$tmp/CoreSimulator/Devices/$SIMULATOR_ID/data/Containers/Bundle/Application/X/podcasts.app/podcasts"
"$tmp/CoreSimulator/Devices/$SIMULATOR_ID/data/Containers/Bundle/Application/X/podcasts.app/podcasts" >/dev/null 2>&1 &
HOST_PID=$!

export TEST_PROGRESS_DEADLINE=60 TEST_START_DEADLINE=10 TEST_TOTAL_DEADLINE=180
export SILENCE_SAMPLE_AFTER=12
# FAULT_NO_KILL=1: leave the log silent and make the watchdog's tripwire
# unreachable, so nothing ever acts — the "did NOT kill" branch must catch a
# watchdog that fails on a SILENT run.
[ "${FAULT_NO_KILL:-0}" = "1" ] && export TEST_PROGRESS_DEADLINE=9999

# Stub sample(1): create the artifact and exit 0, like a real sample would.
# An externally provided SAMPLE_BIN (fault injection: a delayed stub) wins —
# same env-precedence rule the lib uses, and for the same reason.
if [ -z "$CALLER_SAMPLE_BIN" ]; then
  mkdir -p "$tmp/fakebin"
  cat > "$tmp/fakebin/sample" <<STUB
#!/bin/bash
file=""
prev=""
for a in "\$@"; do [ "\$prev" = "-file" ] && file="\$a"; prev="\$a"; done
echo "stub sample of \$1" > "\$file"
exit 0
STUB
  chmod +x "$tmp/fakebin/sample"
  export SAMPLE_BIN="$tmp/fakebin/sample"
else
  echo "replay: caller supplied SAMPLE_BIN=$CALLER_SAMPLE_BIN (fault injection)" >&2
fi

# Separate files: plain `>` on a shared file clobbers appended lines (no
# O_APPEND), which would hide exactly the evidence this harness checks.
progress_watchdog_loop > "$tmp/wd.out" 2>&1 &
WD=$!
stall_sampler_loop > "$tmp/sm.out" 2>&1 &
SM=$!

t0=$(date +%s)
rc=0
sample_fired=0; killed=0; fired_before_kill=0; kill_seen=0
while kill -0 $WD 2>/dev/null || kill -0 $SM 2>/dev/null; do
  [ -f "$LOG_DIR/stall-sample-silent-${HOST_PID}.log" ] && sample_fired=1
  if [ "$kill_seen" -eq 0 ] && grep -q "no test output for 60s" "$tmp/wd.out" 2>/dev/null; then
    kill_seen=1
    # Order check: the sample must already exist when the kill lands,
    # or the "(before kill)" claim would be unchecked.
    [ -f "$LOG_DIR/stall-sample-silent-${HOST_PID}.log" ] && fired_before_kill=1
  fi
  now=$(date +%s); [ $((now - t0)) -gt 150 ] && break
  sleep 1
done
# Stop the guards and ONLY wait on them: a bare `wait` also waits on the
# stub host (sleep 120), which silently set the harness's floor at ~120 s.
kill $WD $SM 2>/dev/null
wait $WD $SM 2>/dev/null
# Record aliveness BEFORE the cleanup kill, or the check below could never
# fail (it would inspect already-killed stubs).
stub_dead=1
kill -0 "$XCODEBUILD_PID" 2>/dev/null && stub_dead=0
kill "$HOST_PID" "$XCODEBUILD_PID" 2>/dev/null

grep -q "no test output for 60s" "$tmp/wd.out" && killed=1
[ "$stub_dead" -eq 1 ] || { killed=0; echo "REPLAY: stub xcodebuild SURVIVED the kill: FAIL"; rc=1; }

echo "=== watchdog ==="; cat "$tmp/wd.out"; echo "=== sampler ==="; cat "$tmp/sm.out"
if [ "$sample_fired" -eq 1 ] && [ "$fired_before_kill" -eq 1 ]; then
  echo "REPLAY: sampler fired on silent host pid $HOST_PID (before kill): PASS"
elif [ "$sample_fired" -eq 1 ] && [ "$kill_seen" -eq 1 ]; then
  echo "REPLAY: sampler fired only AFTER the kill landed: FAIL"; rc=1
elif [ "$sample_fired" -eq 1 ]; then
  # The sampler did its job: it fired on a silent log. Without a kill there
  # is nothing to order against, so this is information, not a failure —
  # only the watchdog line below decides the verdict.
  echo "REPLAY: sampler fired on silent host pid $HOST_PID (no kill to order against): correct"
else
  echo "REPLAY: sampler did NOT fire on the silent window: FAIL"; rc=1
fi
if [ "$killed" -eq 1 ]; then
  echo "REPLAY: watchdog killed the wedged run with the no-progress verdict: PASS"
else
  echo "REPLAY: watchdog did NOT kill a run silent for the progress deadline: FAIL"; rc=1
fi
kill "$HOST_PID" "$XCODEBUILD_PID" 2>/dev/null
rm -rf "$tmp"
exit $rc
