#!/bin/bash
# Build the app and run the whole test plan on the `auris-ios` Mac agent.
#
# Every requirement below is here because its absence produces a run that looks
# like a pass. They are stated at the point of use rather than assumed.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
REPO_ROOT="$PWD"

# The agent's launchd service PATH is Homebrew plus system directories only, so
# rbenv's shims are not on it and `ruby` would resolve to macOS's 3.2 while the
# repo pins another version. Put the shims first and let rbenv select from
# .ruby-version, so the toolchain is the repo's pin rather than the service's.
export PATH="$HOME/.rbenv/shims:$PATH"

# Absolute lib dir, captured before anything extracts these functions elsewhere:
# run_test_phase sources the shared guards by this path, so an extracted copy
# (the retry self-test) loads the same file without depending on $0.
AURIS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
LOG_DIR="$REPO_ROOT/artifacts"
mkdir -p "$LOG_DIR"

# One derived-data root per checkout, kept outside the workspace: the agent runs
# `git clean` between builds, and a cache inside the checkout would be deleted
# with it. Keyed on the pipeline so concurrent pipelines cannot share objects.
DERIVED="${BUILDKITE_AURIS_DERIVED:-$HOME/Library/Developer/Xcode/DerivedData/auris-ci-${BUILDKITE_PIPELINE_SLUG:-local}}"
mkdir -p "$DERIVED"

echo "--- :xcode: Asserting the pinned toolchain"
# The version output is captured before it is matched. Piping `xcodebuild
# -version` straight into `grep -q` fails under `pipefail`: grep exits at the
# first match, xcodebuild then dies on SIGPIPE, and the pipeline reports 141 —
# so a correct toolchain reads as a mismatch.
WANT_XCODE="$(sed -E 's/^~> ?//' .xcode-version)"
XCODE_VERSION_OUTPUT="$(xcodebuild -version)"
echo "$XCODE_VERSION_OUTPUT"
grep -q "Xcode $WANT_XCODE" <<< "$XCODE_VERSION_OUTPUT" || {
  echo "expected Xcode $WANT_XCODE (from .xcode-version); a run under another toolchain does not vouch for this one"
  exit 1
}
WANT_RUBY="$(cat .ruby-version)"
RUBY_VERSION_OUTPUT="$(ruby --version)"
echo "$RUBY_VERSION_OUTPUT"
grep -q "$WANT_RUBY" <<< "$RUBY_VERSION_OUTPUT" || {
  echo "expected Ruby $WANT_RUBY (from .ruby-version), got: $RUBY_VERSION_OUTPUT"
  exit 1
}

echo "--- :iphone: Choosing a simulator"
# A concrete destination, never `generic/platform=iOS Simulator`: a generic
# destination has no active arch, so ONLY_ACTIVE_ARCH cannot narrow ARCHS and the
# x86_64 slice is built too — which then fails to link against the arm64-only
# prebuilt llama/lfm archives. ARCHS=arm64 below states the same constraint for
# the build settings, so neither path depends on the other holding.
# A dedicated CI device, created once and reused. Two reasons it is not any
# available iPhone: tests must not run on a device a person is using, and a fresh
# device per run would lose the installed app's state between builds. The name is
# fixed so the same device is found on every run.
CI_SIMULATOR_NAME="${BUILDKITE_AURIS_SIMULATOR:-auris-ci}"
# The name alone is not enough: a device left over from an uninstalled runtime
# keeps its name and cannot boot, so matching on it would pick a device every run
# then fails on. Only a device on an available iOS runtime is usable.
SIMULATOR_ID="$(xcrun simctl list devices runtimes --json | python3 -c '
import json, re, sys
wanted = sys.argv[1]
data = json.load(sys.stdin)
available = {
    r["identifier"] for r in data["runtimes"]
    if r.get("platform") == "iOS" and r.get("isAvailable")
}
def version_key(text):
    return tuple(int(part) for part in re.findall(r"[0-9]+", text))
matches = []
for runtime, group in data["devices"].items():
    if runtime not in available:
        continue
    for device in group:
        if device["name"] == wanted and device.get("isAvailable", True):
            matches.append((version_key(runtime), device["udid"]))
if matches:
    # Newest runtime wins when the name exists on more than one.
    matches.sort(reverse=True)
    print(matches[0][1])
    sys.exit(0)
sys.exit(1)
' "$CI_SIMULATOR_NAME" || true)"

if [ -z "$SIMULATOR_ID" ]; then
  # Pick the newest iOS runtime and an iPhone device type from it, so the CI
  # device matches the toolchain rather than whatever was created last by hand.
  # Newest available iOS runtime, and the newest standard iPhone it supports.
  # Version numbers are compared numerically: sorting the names as text puts
  # "iPhone 11" above "iPhone 17".
  read -r RUNTIME_ID DEVICE_TYPE_ID < <(xcrun simctl list runtimes devicetypes --json | python3 -c "
import json, re, sys
data = json.load(sys.stdin)
ios = [r for r in data['runtimes'] if r.get('platform') == 'iOS' and r.get('isAvailable')]
if not ios:
    sys.exit('no available iOS runtime; install it for the pinned Xcode')
def version_key(text):
    return tuple(int(part) for part in re.findall(r'[0-9]+', text))
ios.sort(key=lambda r: version_key(r['version']), reverse=True)
runtime = ios[0]
supported = {s['identifier'] for s in runtime.get('supportedDeviceTypes', [])}
iphones = [t for t in data['devicetypes']
           if t['name'].startswith('iPhone') and t['identifier'] in supported]
if not iphones:
    sys.exit('no iPhone device type supported by the newest iOS runtime')
def device_key(t):
    # Highest-numbered current iPhone, Pro included: that is the device class the
    # app is developed against. SE and Air sort below by their own names.
    return version_key(t['name'])
iphones.sort(key=device_key, reverse=True)
print(runtime['identifier'], iphones[0]['identifier'])
")
  echo "Creating CI simulator '$CI_SIMULATOR_NAME' on $RUNTIME_ID ($DEVICE_TYPE_ID)"
  SIMULATOR_ID="$(xcrun simctl create "$CI_SIMULATOR_NAME" "$DEVICE_TYPE_ID" "$RUNTIME_ID")"
fi
echo "Using simulator $CI_SIMULATOR_NAME ($SIMULATOR_ID)"
# The device is reused between runs, but it must not outlive the job: a booted
# simulator holds a device slot and CPU, and the next job on this machine would
# start with it already running. Shut down on every exit path, not only success.
shutdown_simulator() {
  xcrun simctl shutdown "$SIMULATOR_ID" 2>/dev/null || true
}

# Interface Builder compiles storyboards through helper processes that detach
# from the build's tree: `ibtoold` reparents to launchd and its `IBAgent-iOS`
# helpers are its children. On a shared Mac they cannot be found by name, and
# `ibtoold` ignores TMPDIR (it uses confstr's per-user temp directory, measured),
# so what identifies them is the tree while it is still intact. Every few seconds
# while the build runs, every Interface Builder process reachable from this script
# is recorded with its start time; the cleanup stops exactly that record, leaves
# anything never tied to this job alive, and names it in the report.
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ib-processes.sh"
IB_RECORD="$LOG_DIR/ib-processes.tsv"
: > "$IB_RECORD"
IB_CLEANUP_STATUS=0

# On any exit path: stop the recorded Interface Builder processes (the simulator
# first, since a wedged helper is released by the runtime going away), then shut
# the simulator down. Processes never tied to this job are named, never killed.
cleanup_everything() {
  # The untied-process report is written first: the cleanup below waits out a
  # grace period, and the report must survive even when the cleanup is cut
  # short by a second signal or the job ending.
  ib_unrecorded "$IB_RECORD" | sed 's/^/untied Interface Builder process left running: /' \
    >> "$LOG_DIR/ib-leftovers.txt" 2>/dev/null || true
  ib_cleanup "$IB_RECORD" "$SIMULATOR_ID" 10 >/dev/null 2>&1 || true
  shutdown_simulator
}

# on_exit guards itself: the TERM trap runs it and then exits, which would
# fire the EXIT trap again. Cleanup is idempotent in effect but its report
# must not be written twice.
on_exit() {
  [ "${CLEANUP_DONE:-}" = 1 ] && return 0
  CLEANUP_DONE=1
  cleanup_everything
}
# The trap install lives in a function so the cancel self-test can run the
# pipeline's own trap line and handler, not a re-typed copy that could drift.
# The TERM/INT traps matter as much as the EXIT one: a bash trap does not run
# while a foreground command executes, so a cancelled job — SIGTERMed
# mid-command, SIGKILLed after the agent's grace period — would otherwise die
# without any cleanup. Every long step below runs as `cmd & wait $!`, and a
# signal interrupts wait immediately, so the TERM trap runs at once and the
# EXIT trap is skipped by the guard.
install_exit_trap() {
  trap on_exit EXIT
  trap 'on_exit; exit 143' TERM INT
}
install_exit_trap

# Long steps run in the background under wait so a cancelling signal
# interrupts wait and the trap runs at once; this includes the self-tests,
# some of which sleep for tens of seconds. The caller keeps its own
# status capture ("& wait" inherits nothing — wait returns the step's
# status, and the surrounding set +e/-e pair records it as before).
run_bg() { "$@" & wait $!; }

echo "--- :memo: Checking the test plans resolve"
# Cheapest possible tripwire: every skip and selection in the two plans must
# name a real class/method in the sources, and the device-only set must be
# skipped in the simulator plan and selected in the device plan. A rename makes
# an entry match nothing, which turns into real hardware in the simulator
# runner; this fails the build instead (see check-test-coverage.py).
run_bg python3 .buildkite/lib/check-test-coverage.py --check-plans

echo "--- :llama: Building the pinned llama.cpp archives"
# The whole pipeline runs in the background so a cancelling SIGTERM
# interrupts wait and runs the trap at once; in the foreground the trap would
# be deferred until the step ended, past Buildkite's kill grace.
{ ./scripts/build-llama-ios.sh 2>&1 | tee "$LOG_DIR/llama.log"; } & wait $!

echo "--- :swift: Resolving packages"
# Resolution is a separate step so a network or pin failure is reported as
# itself. The test invocation below disables automatic resolution: re-resolving
# on every invocation costs minutes and can change versions mid-run.
{ xcodebuild -scmProvider system -resolvePackageDependencies \
  -project podcasts.xcodeproj \
  -scheme pocketcasts \
  -derivedDataPath "$DERIVED" \
  -clonedSourcePackagesDirPath "$DERIVED/SourcePackages" \
  2>&1 | tee "$LOG_DIR/resolve.log"; } & wait $!

echo "--- :closed_lock_with_key: Generating the credentials stub"
# The app's credential build phase requires either shared secrets (which this
# repository does not have) or this stub. Without it the build fails at that
# phase, which reads as a code failure rather than a missing input.
make external_contributor

# Build BEFORE erasing and booting the simulator. Storyboards are compiled by
# helpers launched inside the simulator runtime, and a runtime that was just
# erased may not be ready to launch them: a run hung for nine minutes with every
# Interface Builder helper wedged in dyld's cache mapping before its own main()
# ran, invisible to any log reader and unkillable by any signal — the helpers
# only cleared when the simulator was shut down. Building against the runtime as
# it stands keeps Interface Builder off a runtime that cannot run its helpers
# yet; the erase and a bounded readiness wait follow the build, before testing.
# The runtime must be able to launch processes before Interface Builder asks it
# to. Checked before the build as well as after the erase: a device left in a bad
# state by an earlier run would otherwise hang the build's storyboard compiles.
# Each bootstatus call is itself bounded — the call can block without limit, and
# one stuck call would stop the retry loop from ever repeating.
wait_simulator_ready() {
  local tries="$1" per_call="$2" i pid waited status
  # errexit off: a killed or failing bootstatus returns non-zero from `wait`,
  # which under `set -e` would end the script instead of retrying.
  set +e
  for i in $(seq 1 "$tries"); do
    xcrun simctl bootstatus "$SIMULATOR_ID" -b >/dev/null 2>&1 &
    pid=$!
    waited=0
    while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt "$per_call" ]; do
      sleep 1
      waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
    else
      wait "$pid" 2>/dev/null
      status=$?
      # A zero exit alone has lied: bootstatus reported success while the
      # device stayed Shutdown. Success requires the device to actually be
      # Booted.
      if [ "$status" -eq 0 ]; then
        if xcrun simctl list devices 2>/dev/null | grep -q "$SIMULATOR_ID.*Booted"; then
          set -e
          return 0
        fi
        status=1
      fi
    fi
    sleep 5
  done
  set -e
  return 1
}

echo "--- :iphone: Checking the simulator runtime is ready before building"
if ! wait_simulator_ready 12 30; then
  echo "simulator runtime did not become ready within 6 minutes before the build"
  exit 1
fi

echo "--- :hammer: Building for testing"
# The build is watched too. A run has hung in Interface Builder for nine minutes
# with the log frozen and every process idle — the test watchdog below never
# started, because testing never started. While the build runs, a watchdog subshell
# watches the log for growth and records which Interface Builder processes appear
# in this job's tree; the same no-progress rule as the test watchdog applies, with
# a window well above any single slow compile, and a whole-build cap because the
# per-test allowances do not cover this phase at all.
BUILD_PROGRESS_DEADLINE="${BUILDKITE_AURIS_BUILD_PROGRESS_DEADLINE:-300}"
BUILD_TOTAL_DEADLINE="${BUILDKITE_AURIS_BUILD_TOTAL_DEADLINE:-2700}"

# `|| BUILD_STATUS=$?` rather than reading $? on the next line: errexit is in force
# here, so a failing build would end the script at this line and none of the report
# below would print. The failure path is the one that most needs to say something.
# The whole build step is a function so a self-test can run exactly this code
# with a stub xcodebuild earlier in PATH — a test of the extracted watchdog body
# alone cannot catch how the step starts it or how errexit treats its waits.
run_build_step() {
BUILD_STATUS=0
# A verdict from an earlier attempt must never be mistaken for this one's.
rm -f "$LOG_DIR/build-watchdog-verdict"
xcodebuild build-for-testing -scmProvider system \
  -project podcasts.xcodeproj \
  -scheme pocketcasts \
  -testPlan UnitTests \
  -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath "$DERIVED" \
  -clonedSourcePackagesDirPath "$DERIVED/SourcePackages" \
  -disableAutomaticPackageResolution \
  ARCHS=arm64 \
  CODE_SIGN_STYLE=Automatic \
  CODE_SIGN_IDENTITY="-" \
  SKIP_LINT=1 \
  > "$LOG_DIR/build.log" 2>&1 &
BUILD_PID=$!

# Watch the build: kill it on no progress or total time, record Interface Builder
# processes while the tree is intact either way. The watchdog is a subshell so its
# verdict can be waited on without confusing it with xcodebuild's exit status.
(
  # errexit and pipefail off: a process vanishing between the listing and its
  # status read must shorten the record, not kill the watchdog — a dead
  # watchdog means the build runs unwatched.
  # Every loop statement below is written to be safe without errexit.
  set +e
  waited=0
  last_size=0
  stalled=0
  while kill -0 "$BUILD_PID" 2>/dev/null; do
    # Interface Builder daemons detach from the tree as soon as they are spawned,
    # so the record must be taken while the build is running, repeatedly.
    ib_record_snapshot "$IB_RECORD" "$$"
    size=$(wc -c < "$LOG_DIR/build.log" 2>/dev/null || echo 0)
    if [ "$size" -gt "$last_size" ]; then
      last_size=$size
      stalled=0
    else
      stalled=$((stalled + 10))
      if [ "$stalled" -ge "$BUILD_PROGRESS_DEADLINE" ]; then
        echo "no build output for ${BUILD_PROGRESS_DEADLINE}s: the build stopped making progress." >&2
        echo "Last build line: $(tail -1 "$LOG_DIR/build.log" 2>/dev/null)" >&2
        # The verdict is written before the kill: the parent can then tell the
        # watchdog's decision apart from its own cleanup kill, even when the
        # parent reaches the watchdog between the kill and the exit and the
        # status comes back an ambiguous 143.
        printf '%s\n' 4 > "$LOG_DIR/build-watchdog-verdict" 2>/dev/null
        kill "$BUILD_PID" 2>/dev/null
        exit 4
      fi
    fi
    if [ "$waited" -ge "$BUILD_TOTAL_DEADLINE" ]; then
      echo "building exceeded ${BUILD_TOTAL_DEADLINE}s in total." >&2
      printf '%s\n' 5 > "$LOG_DIR/build-watchdog-verdict" 2>/dev/null
      kill "$BUILD_PID" 2>/dev/null
      exit 5
    fi
    sleep 10
    waited=$((waited + 10))
  done
) &
BUILD_WATCHDOG_PID=$!
# errexit is off around the waits and kills: `wait` on a killed process returns
# 143 and `kill`/`pkill` return non-zero when the target has already exited, and
# under `set -e` each of those would end the script before the report — the very
# report that says what happened. Statuses are captured, not allowed to exit.
set +e
wait "$BUILD_PID"
BUILD_STATUS=$?
# A recorded verdict outranks every exit status: the watchdog writes it before
# killing the build, so it exists exactly when the watchdog made the decision,
# even if the parent's cleanup kill of the watchdog lands between the kill and
# the exit and the status comes back an ambiguous 143.
WATCHDOG_VERDICT=""
# Default: no kill of ours. The verdict branch never reaches the kill.
WE_KILLED_THE_WATCHDOG=0
[ -f "$LOG_DIR/build-watchdog-verdict" ] \
  && WATCHDOG_VERDICT="$(cat "$LOG_DIR/build-watchdog-verdict" 2>/dev/null || true)"
case "$WATCHDOG_VERDICT" in
  4|5) BUILD_WATCHDOG_STATUS="$WATCHDOG_VERDICT" ;;
  *)
    # 143 only means "our kill, not a verdict" if we did the killing: the
    # watchdog must still be alive right now. A watchdog that died on its own
    # leaves the build unwatched and reports nothing — that silence is the
    # failure, so a non-verdict status with no kill of ours is fatal below.
    if kill -0 "$BUILD_WATCHDOG_PID" 2>/dev/null; then
      WE_KILLED_THE_WATCHDOG=1
      pkill -P "$BUILD_WATCHDOG_PID" 2>/dev/null
      kill "$BUILD_WATCHDOG_PID" 2>/dev/null
      wait "$BUILD_WATCHDOG_PID" 2>/dev/null
    else
      WE_KILLED_THE_WATCHDOG=0
      wait "$BUILD_WATCHDOG_PID" 2>/dev/null
    fi
    BUILD_WATCHDOG_STATUS=$?
    ;;
esac
# errexit stays OFF through the end of this function: a non-zero `return` while
# errexit is on ends the whole script with that status instead of coming back to
# the call site, which re-enables errexit after capturing the status.
# A watchdog we killed after the build finished on its own reports 143; that is
# our kill, not a verdict. Only its own exits (4, 5) count as verdicts, and only
# when the death was ours: a watchdog that died on its own never normalises.
if [ "$WE_KILLED_THE_WATCHDOG" -eq 1 ]; then
  [ "$BUILD_WATCHDOG_STATUS" = 143 ] && BUILD_WATCHDOG_STATUS=0
  case "$BUILD_WATCHDOG_STATUS" in
    0|4|5) ;;
    *) BUILD_WATCHDOG_STATUS=0 ;;
  esac
fi
# The live log gets the tail, not the whole build: this agent streams its log in
# chunks over a link that drops them, and a run has been lost to upload retries
# alone. The file keeps everything, so a failure's detail is never only in the
# stream. On success the tail is the summary; on failure it is where to look.
tail -n 60 "$LOG_DIR/build.log"
if [ "$WE_KILLED_THE_WATCHDOG" -eq 0 ]; then
  case "$BUILD_WATCHDOG_STATUS" in
    0|4|5) ;;
    *)
      echo "--- :warning: The build watchdog died with status $BUILD_WATCHDOG_STATUS"
      echo "The build ran with no watchdog from that point on. Failing the run:"
      echo "a watchdog that dies quietly is how a hang goes unreported."
      return 1
      ;;
  esac
fi
case "$BUILD_WATCHDOG_STATUS" in
  0) ;;
  4)
    echo "--- :warning: Build stopped making progress"
    echo "No build output for ${BUILD_PROGRESS_DEADLINE}s. Interface Builder helpers from"
    echo "this build are stopped; any process it started that could not be tied to this"
    echo "job is left running and named below."
    ;;
  5)
    echo "--- :warning: Building took too long overall"
    echo "Building was stopped after ${BUILD_TOTAL_DEADLINE}s."
    ;;
  *)
    echo "--- :warning: Build watchdog ended with status $BUILD_WATCHDOG_STATUS"
    ;;
esac
echo "xcodebuild exited $BUILD_STATUS"
# The watchdog's verdict comes first: a build it killed has no success marker,
# and reporting that as "building failed" would hide the reason it was stopped.
[ "$BUILD_WATCHDOG_STATUS" -eq 0 ] || return "$BUILD_WATCHDOG_STATUS"
grep -q "BUILD SUCCEEDED\|BUILD FOR TESTING SUCCEEDED" "$LOG_DIR/build.log" || {
  echo "building for testing failed; see $LOG_DIR/build.log"
  return 1
}
return 0
}

# errexit off around the call: the function returns the watchdog's verdict or a
# build failure as its status, and that status is reported by the gates below,
# not allowed to end the script silently.
set +e
run_build_step
BUILD_STEP_STATUS=$?
set -e
[ "$BUILD_STEP_STATUS" -eq 0 ] || exit "$BUILD_STEP_STATUS"

echo "--- :iphone: Erasing the simulator for a clean test container"
# State left by an earlier run — a database, a keychain item, a file in the app's
# documents — is one way a test passes or fails depending on what ran before it,
# and the runner has hung after connecting on several runs. Erasing keeps the
# device (same name and identifier, so nothing else has to change) while removing
# everything the last run left behind. This happens after the build (see the
# comment above the build step), but before anything runs on the device.
echo "Erasing $CI_SIMULATOR_NAME so no state carries over from the previous run"
xcrun simctl shutdown "$SIMULATOR_ID" 2>/dev/null || true
xcrun simctl erase "$SIMULATOR_ID"

# Bootstatus alone does not prove helpers can launch: a previous run hung with
# every Interface Builder helper wedged in the runtime's dyld cache mapping on a
# freshly erased device. This wait is bounded so a runtime that never becomes
# ready fails the job with a reason instead of hanging it.
if ! wait_simulator_ready 60 30; then
  echo "simulator did not become bootable within 10 minutes of erasing"
  exit 1
fi

# An erased device has no privacy permissions, so the first microphone or speech
# access waits on a prompt nobody answers. Measured on this device: one speech
# test took 54.8s without the grant and 2.6s with it. That wait sits just under
# the per-test execution allowance, and in a full run it crosses it — the test is
# then killed and the runner relaunched, which is what a run dying partway through
# looks like from outside. Granting them makes the run measure the code.
# The two services take different paths, because they behave differently here:
# a microphone grant issued immediately after a fresh erase and boot fails with
# EPERM until the privacy service is ready, then succeeds — so it is retried on
# a bound instead of tripping errexit on the first try. Speech-recognition is
# not in simctl's list at all on this Xcode, so no retry can ever grant it:
# it goes straight to the device's TCC database.
tcc_service_name() {
  case "$1" in
    microphone) echo kTCCServiceMicrophone ;;
    speech-recognition) echo kTCCServiceSpeechRecognition ;;
    *) return 1 ;;
  esac
}

tcc_grant() {
  local service="$1" bundle="$2" db tcc_service
  tcc_service=$(tcc_service_name "$service") || { echo "no TCC name known for $service"; return 1; }
  db="$HOME/Library/Developer/CoreSimulator/Devices/$SIMULATOR_ID/data/Library/TCC/TCC.db"
  [ -f "$db" ] || { echo "no TCC database at $db"; return 1; }
  sqlite3 "$db" "INSERT OR REPLACE INTO access (service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier,flags,last_modified) VALUES ('$tcc_service','$bundle',0,2,4,1,'UNUSED',0,CAST(strftime('%s','now') AS INTEGER));" || return 1
  [ "$(sqlite3 "$db" "SELECT auth_value FROM access WHERE service='$tcc_service' AND client='$bundle';")" = 2 ] \
    || { echo "TCC row for $tcc_service did not verify"; return 1; }
  return 0
}

# Microphone goes through simctl, retried: it is in simctl's list and lands,
# usually on the first try. Speech-recognition does not — this Xcode's simctl
# does not offer it at all — so asking simctl for it is two minutes of known
# pointless retries; it goes straight to the TCC database.
grant_via_simctl() {
  local service="$1" host_bundle="$2" tries="$3" per_try="$4" i
  for i in $(seq 1 "$tries"); do
    if xcrun simctl privacy "$SIMULATOR_ID" grant "$service" "$host_bundle"; then
      echo "$service granted on try $i"
      return 0
    fi
    echo "$service grant failed (try $i/$tries), retrying in ${per_try}s"
    sleep "$per_try"
  done
  echo "$service was not granted by simctl within $((tries * per_try))s; falling back to the TCC database"
  if tcc_grant "$service" "$host_bundle"; then
    echo "$service granted via the TCC database"
    return 0
  fi
  echo "$service could not be granted at all"
  return 1
}

grant_via_tcc() {
  local service="$1" host_bundle="$2"
  if tcc_grant "$service" "$host_bundle"; then
    echo "$service granted via the TCC database"
    return 0
  fi
  echo "$service could not be granted via the TCC database"
  return 1
}

grant_test_permissions() {
  local host_bundle="$1" tries="$2" per_try="$3"
  grant_via_simctl microphone "$host_bundle" "$tries" "$per_try" || return 1
  grant_via_tcc speech-recognition "$host_bundle" || return 1
  return 0
}

echo "--- :lock: Granting the permissions the tests need"
# The grants are a function so the startup-race retry below can re-run them: a
# fresh erase wipes the device's TCC database with the permissions in it.
grant_permissions() {
TEST_HOST="$DERIVED/Build/Products/Debug-iphonesimulator/podcasts.app"
HOST_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TEST_HOST/Info.plist")"
echo "Test host: $HOST_BUNDLE_ID"
if ! grant_test_permissions "$HOST_BUNDLE_ID" 12 10; then
  echo "the grants did not land — see the per-service reasons above"
  return 1
fi
return 0
}
grant_permissions || exit 1

echo "--- :test_tube: Running the full test plan"

# `-testPlan UnitTests` names the plan explicitly. Marking a plan `default = YES`
# in the scheme is not enough on the command line: without this flag xcodebuild
# runs the scheme's Testables list, which holds only PocketCastsTests, and the
# plan's other targets never execute while the run still reports success.
#
# No `-only-testing:` — that flag overrides the plan's target list and is how a
# run ends up covering one group while reporting success.
#
# Parallel testing is off explicitly rather than left at its default: clones of
# the simulator would each run part of the plan, and a runner that dies in one
# clone leaves the others reporting success.
#
# The build's output goes to a file and only its tail reaches the live log. This
# agent uploads that log chunk by chunk over a link that drops them — a run was
# lost to 107 failed chunks and the retries that followed. Filtering xcodebuild's
# output instead would shorten the file as well, and the file is what a failure is
# read from afterwards.
#
# SKIP_LINT: the two SwiftLint build phases shell out to `make lint`, which needs
# the BuildTools package built; linting is not this job's subject.
# Ad-hoc signing (`CODE_SIGN_IDENTITY=-`) needs no account or certificate, and the
# signature is what carries entitlements: an unsigned build's keychain and
# app-group calls fail with -34018, which reads as a product failure.
# A runner that never connects leaves xcodebuild sitting indefinitely: the build
# is finished, the simulator is booted, and nothing reports a problem. Watch the
# log for the first sign of testing and stop the run if it never appears, so the
# step says what happened instead of consuming the job's whole timeout.
TEST_START_DEADLINE="${BUILDKITE_AURIS_TEST_START_DEADLINE:-900}"
# A test that reaches its execution time allowance is killed and the runner is
# relaunched. One hanging test can therefore cost many minutes: a run has been
# seen making fourteen launches, most of which executed one test before dying
# again. Watching only for the first sign
# of testing leaves that loop unwatched, so progress is watched too — and the
# whole testing phase is bounded, because the per-test allowance is per launch
# and does not limit how many launches there are.
TEST_PROGRESS_DEADLINE="${BUILDKITE_AURIS_TEST_PROGRESS_DEADLINE:-300}"
TEST_TOTAL_DEADLINE="${BUILDKITE_AURIS_TEST_TOTAL_DEADLINE:-3600}"

# The whole test phase is a function so the startup-race retry below can run
# it a second time against a freshly reset simulator: the function owns one
# xcodebuild invocation, its watchdog, and the verdict reporting, and returns
# xcodebuild's status. Bodies here stay unindented on purpose: the watchdog
# self-tests extract the `( … ) &` subshells by lines that are exactly `(` and
# `) &`, and indentation would break that extraction.
run_test_phase() {
# A per-attempt result bundle: xcodebuild refuses an existing bundle path, and
# the retry below runs this function a second time.
RESULT_BUNDLE="$LOG_DIR/auris-${BUILDKITE_BUILD_NUMBER:-local}-${BUILDKITE_JOB_ID:-job}.xcresult"
rm -rf "$RESULT_BUNDLE"
set +e
xcodebuild test-without-building -scmProvider system \
  -project podcasts.xcodeproj \
  -scheme pocketcasts \
  -testPlan UnitTests \
  -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath "$DERIVED" \
  -clonedSourcePackagesDirPath "$DERIVED/SourcePackages" \
  -disableAutomaticPackageResolution \
  -resultBundlePath "$RESULT_BUNDLE" \
  -parallel-testing-enabled NO \
  -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -maximum-test-execution-time-allowance 120 \
  ARCHS=arm64 \
  CODE_SIGN_STYLE=Automatic \
  CODE_SIGN_IDENTITY="-" \
  SKIP_LINT=1 \
  > "$LOG_DIR/test.log" 2>&1 &
XCODEBUILD_PID=$!

# Test watchdog + stall sampler live in lib/progress-guards.sh so the replay
# stub runs the same code (see lib/test-silent-trigger-replay.sh).
# shellcheck source=../lib/progress-guards.sh
source "$AURIS_LIB_DIR/progress-guards.sh"

progress_watchdog_loop & WATCHDOG_PID=$!

stall_sampler_loop & SAMPLER_PID=$!


# The live log gets test results, not the whole run. Two thousand tests each print
# a start line and a result line, and this agent streams its log in chunks over a
# link that drops them; a run has been lost to upload retries alone. Filtering here
# rather than at xcodebuild keeps every line in test.log, which is what the watchdog
# and the failure reader read, and what a failure is diagnosed from afterwards.
# In a subshell so $! is the pid of something that can be killed as a whole. After
# a pipeline, $! is the last command in it — grep — and killing that leaves tail -f
# running against a file that will never grow again, so it never gets a SIGPIPE.
(
  tail -f "$LOG_DIR/test.log" \
    | grep --line-buffered -E "^--- |Test Suite .* (started|passed|failed)|Executed [0-9]+ test|error:|exceeded execution time allowance|Restarting after unexpected exit|Testing started|TEST (SUCCEEDED|FAILED)|◇ Suite|✘ Test |✔ Suite"
) &
TAIL_PID=$!

wait "$XCODEBUILD_PID"
TEST_STATUS=$?
# The subshell and everything it started: killing only the subshell would leave
# tail and grep behind.
pkill -P "$TAIL_PID" 2>/dev/null
kill "$TAIL_PID" 2>/dev/null
# The watchdog exits on its own once xcodebuild is gone. Waiting for it here
# rather than killing it is what makes its verdict readable: killing it first
# would report the kill as the watchdog's status and hide a real timeout.
wait "$WATCHDOG_PID" 2>/dev/null
WATCHDOG_STATUS=$?
# errexit stays OFF through the return: the caller captures this status as the
# retry gate's input, and a set -e here would make the non-zero return end the
# script before that gate runs (verified: set -e inside a function called with
# errexit off re-enables it globally).

case "$WATCHDOG_STATUS" in
  0) ;;
  1)
    echo "--- :warning: Runner never connected"
    echo "Testing did not start within ${TEST_START_DEADLINE}s."
    echo "This is a test-runner failure, not a test failure: no tests ran to completion."
    ;;
  2)
    echo "--- :warning: Testing took too long overall"
    echo "Testing was stopped after ${TEST_TOTAL_DEADLINE}s. A test killed at its"
    echo "execution time allowance relaunches the runner, and the allowance applies"
    echo "per launch, so repeated relaunches are not bounded by it."
    ;;
  3)
    echo "--- :warning: Runner stopped making progress"
    echo "No test output for ${TEST_PROGRESS_DEADLINE}s after testing had begun."
    echo "A relaunch that cannot reconnect looks like this: the run is alive and"
    echo "nothing is running."
    ;;
  *)
    echo "--- :warning: Watchdog ended with status $WATCHDOG_STATUS"
    ;;
esac
return $TEST_STATUS
}

# Backstop retry for the test-runner startup race
# ("The test runner hung before establishing connection"). Root-caused as a
# testmanagerd readiness-notification race: the app's XCTest bootstrap checks
# daemon availability via a darwin notify and waits for a notify_post that
# never arrives, so the session never pairs while the host app runs normally.
# Shutting down, erasing and booting restarts testmanagerd, which is what
# clears it. Fired only on exactly that signature, and only once: a second
# strike fails the run, and any other failure is never retried. The first
# attempt's log is kept beside the retried one so the retry is always visible
# in the artifacts.
# One copy serves every phase that can hit the race (the main test phase and
# the strict voice-resolution plan), so they cannot drift apart: $1 is the
# phase's log file, $2 the name of its status variable, $3 the phase function
# to rerun.
# The backstop fires only on the runner's own diagnostic, and only before any
# test case has started: the diagnostic names the runner process
# ("podcasts (pid) encountered an error (…)"). The bare phrase inside a
# failing test's output, or the signature after real test progress, is a test
# or product failure to report, not a reason to erase and rerun — that would
# mask the first failure.
# The runner's own diagnostic is anchored: a process name followed by its pid,
# then the exact message. A test's output never has that shape unless the test
# deliberately prints it, which the prefix requirement alone rules out.
# xcodebuild indents the diagnostic line; every recorded capture
# (hr8/hr12/hr13/hr15-1) has a leading tab before the process name.
startup_race_backstop() {
  local __log="$1" __status_var="$2" __rerun="$3"
  [ "$(eval "echo \${$__status_var:-0}")" -eq 0 ] && return 0
  if grep -qE "Test Case '-\[|◇ Test " "$__log" 2>/dev/null; then
    return 0
  fi
  HANG_DIAGNOSTIC='^[[:space:]]*[A-Za-z][A-Za-z0-9._-]* \([0-9]+\) encountered an error \(The test runner hung before establishing connection\.\)$'
  grep -qE "$HANG_DIAGNOSTIC" "$__log" 2>/dev/null || return 0
  BACKSTOP_FIRED=1
  echo "--- :warning: Test-runner startup race; resetting the simulator and retrying once"
  # The retry overwrites the log; the first attempt is the only full record of
  # the hang, and the live log drops chunks.
  cp "$__log" "${__log%.log}-attempt1.log"
  # The summary names the phase that fired via its kept log; whichever phase
  # hit the race, the list holds only logs that exist.
  BACKSTOP_ATTEMPT1_LOGS="$BACKSTOP_ATTEMPT1_LOGS ${__log%.log}-attempt1.log"
  xcrun simctl shutdown "$SIMULATOR_ID" 2>/dev/null || true
  xcrun simctl erase "$SIMULATOR_ID"
  if ! wait_simulator_ready 60 30; then
    echo "simulator did not become bootable within 10 minutes of the race reset"
    exit 1
  fi
  grant_permissions || exit 1
  # errexit off around the retry run, same as the first.
  set +e
  "$__rerun"
  eval "$__status_var=\$?"
  set -e
}
BACKSTOP_FIRED=0
BACKSTOP_ATTEMPT1_LOGS=""
# errexit off around the phase call: a non-zero phase status is the retry
# gate's input, not a reason to end the script before the gate runs.
set +e
run_test_phase
TEST_STATUS=$?
set -e
startup_race_backstop "$LOG_DIR/test.log" TEST_STATUS run_test_phase
# End of the startup-race backstop.

echo "--- :mag: Checking the build step itself"
# The whole build step — backgrounded xcodebuild, watchdog verdicts, the
# errexit path around the call — against a stub xcodebuild. This is the test
# that caught the build running unwatched and the verdict lost to the kill.
set +e
run_bg bash .buildkite/lib/test-build-step.sh
BUILD_STEP_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the build watchdog itself"
# A build that stops logging must be killed with a verdict naming why; a healthy
# one must be left alone. Uses the watchdog body from this script, like the test
# watchdog self-test below.
set +e
run_bg bash .buildkite/lib/test-build-watchdog.sh
BUILD_WATCHDOG_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking that a cancel still cleans up"
# Buildkite's job-wide timeout cancels by signalling the job. The exit cleanup
# must run on that path too, not only on a normal exit.
set +e
run_bg bash .buildkite/lib/test-cancel-cleanup.sh
CANCEL_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the Interface Builder cleanup itself"
# A recorded process must be stopped, an unrecorded same-named process must
# survive, a reused pid must not be killed, and survivors must fail the run.
set +e
run_bg bash .buildkite/lib/test-ib-processes.sh
IB_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the grants step itself"
# A microphone grant issued right after an erase fails with EPERM until the
# privacy service is ready, so it is retried on a bound; speech-recognition
# is not offered by simctl at all and goes straight to the TCC database. These
# cases run the real grant functions against a stub xcrun and a real TCC
# database: a recovering service must be granted, one that never lands must
# fall back, and a fallback that cannot write must give up with a reason.
set +e
run_bg bash .buildkite/lib/test-grants.sh
GRANTS_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the watchdog itself"
# Each way the watchdog can stop a run is proved against a stub, using the
# watchdog body from lib/progress-guards.sh (sourced above) rather than a copy.
set +e
run_bg bash .buildkite/lib/test-watchdog.sh
WATCHDOG_SELFTEST_STATUS=$?
# The replay is the only test of the moved watchdog+sampler code on 563's
# silent-log timing; it runs the same loops and adds ~50 s in sequence
# (run_bg is "$@" & wait $!).
run_bg bash .buildkite/lib/test-silent-trigger-replay.sh
REPLAY_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking what reaches the live log"
# The live log is filtered so a dropped chunk cannot cost a whole run. That filter
# is only safe if it keeps every line a verdict or a diagnosis is read from, which
# these cases assert against the expression this script actually uses.
set +e
run_bg bash .buildkite/lib/test-live-log-filter.sh
FILTER_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the step's verdict itself"
# The step must trust the coverage guard over xcodebuild's raw status, or a run
# whose only failures are the listed known ones could never be green. These
# cases drive the same decision the result block below calls.
set +e
run_bg bash .buildkite/lib/test-step-verdict.sh
VERDICT_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the beta-upload step itself"
# The beta-upload command must refuse to run when the agent lacks the
# App Store Connect key env vars or the device llama build, naming which;
# and the pipeline must run it only on main, only after a passed test
# step.
set +e
run_bg bash .buildkite/lib/test-auris-beta-upload.sh
BETA_UPLOAD_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the release-artifact gate itself"
# The archive gate is only worth trusting if it rejects what it must: a
# staging-leak bundle id (a substring of the release id), a wrong app group,
# the debug-log route or staging host in the binary, an unsigned bundle and
# a missing archive; and passes a faithful one.
set +e
run_bg bash .buildkite/lib/test-release-artifact-check.sh
RELEASE_ARTIFACT_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the startup-race retry itself"
# The backstop gate against a stub xcodebuild/xcrun: the race is retried once
# on the runner's own indented diagnostic and never on a real failure, and
# every reset re-grants permissions the erase wiped.
set +e
run_bg bash .buildkite/lib/test-runner-retry.sh
RETRY_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking that the strict voice plan runs only when it must"
# The plan costs ~6 of the 31-minute build, so a PR whose diff touches no voice
# or CI file skips it. These cases drive the real
# gate against the real paths list: main always runs, an unrelated diff skips,
# voice/CI changes run, and every uncertain situation (missing or empty paths
# file, unresolvable diff) runs — a skip must only ever be a proven-unrelated
# change, never an accident.
set +e
run_bg bash .buildkite/lib/test-strict-voice-gate.sh
STRICT_VOICE_GATE_SELFTEST_STATUS=$?
# The main-suite skip guard and the pipeline-upload generator that consults
# it: both are shell TDD suites with no simulator or build dependency, so they
# run here on every PR build. On main the suite steps are left out of the
# uploaded pipeline entirely, so these are PR-only — which is what the
# launch-coverage guard above requires of every lib self-test.
run_bg bash .buildkite/lib/test-main-suite-skip.sh
MAIN_SUITE_SKIP_SELFTEST_STATUS=$?
run_bg bash .buildkite/lib/test-upload-auris-steps.sh
MAIN_SUITE_UPLOAD_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking the draft-PR skip itself"
# The pipeline file's own control: every step that runs on PR builds carries
# the draft condition, and the main-only beta step stays main-only.
set +e
run_bg bash .buildkite/lib/test-pipeline-draft-skip.sh
DRAFT_SKIP_SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking every lib self-test is launched"
# A test file that nothing runs is a control that silently stopped existing.
# Compare the lib's test scripts with every launcher under .buildkite (this
# step plus the upload command, which re-runs its own before deciding), so a
# test launched only from another command is not flagged as unlaunched; the
# python coverage test is launched separately and excluded here.
UNLAUNCHED=$(comm -23 \
  <(ls .buildkite/lib/test-*.sh | sort) \
  <(grep -rhoE '^[[:space:]]*(run_bg )?bash [^ ]*\.buildkite/lib/test-[a-z0-9-]+\.sh' .buildkite/commands/ | grep -oE '\.buildkite/lib/test-[a-z0-9-]+\.sh' | sort -u))
SELFTEST_LAUNCH_COVERAGE_STATUS=0
if [ -n "$UNLAUNCHED" ]; then
  echo "test files never launched by this step:"
  echo "$UNLAUNCHED" | sed 's/^/  /'
  SELFTEST_LAUNCH_COVERAGE_STATUS=1
fi

echo "--- :mag: Checking the coverage guard itself"
# The guard is only worth trusting if it can fail. These cases remove coverage
# and assert it notices, against the result bundle this run just produced.
# Its status is recorded rather than allowed to end the step: a broken self-test
# would otherwise hide the coverage verdict and the artifacts, which are what say
# what the run actually did.
set +e
run_bg python3 .buildkite/lib/test_check_test_coverage.py "$RESULT_BUNDLE" "$LOG_DIR/test.log"
SELFTEST_STATUS=$?
set -e

echo "--- :mag: Checking that the whole plan ran"
# Runs even when tests failed: "which targets ran" is the question that tells a
# real failure apart from a run that never tested the failing area. Its own exit
# status is reported separately so a coverage gap is not hidden by a test failure
# and a test failure is not excused by coverage being complete.
set +e
run_bg python3 .buildkite/lib/check-test-coverage.py "$RESULT_BUNDLE" --log "$LOG_DIR/test.log"
COVERAGE_STATUS=$?
set -e

# Whether the strict voice-resolution plan must run on THIS build: always on
# main; on a PR, only when the diff touches a voice or CI file (the plan costs
# ~6 of the 31-minute build). The paths list lives
# in ONE file, lib/strict-voice-paths.txt; the branch arrives as $2 and the
# changed file names on stdin (`git diff --name-only` output). Pure and
# side-effect free, so lib/test-strict-voice-gate.sh drives it directly.
# Every uncertain situation defaults to RUNNING: an empty or unresolvable
# diff, a missing or empty paths file, a patterns grep that errors for any
# reason — a skip must only ever be a
# proven-unrelated change, never an accident.
strict_voice_plan_should_run() {
  local paths_file="$1" branch="$2" changed patterns rc
  # Drain stdin first, before any branch check: the call site pipes into this
  # under `set -euo pipefail`, and a gate that returned before reading would
  # let the printf take SIGPIPE (141) — on main, the one build the plan must
  # never skip.
  changed=$(cat)
  if [ "$branch" = "main" ]; then
    return 0
  fi
  if [ -z "$changed" ]; then
    return 0
  fi
  if [ ! -s "$paths_file" ]; then
    return 0
  fi
  patterns=$(grep -vE '^[[:space:]]*(#|$)' "$paths_file") || return 0
  [ -n "$patterns" ] || return 0
  printf '%s\n' "$changed" | grep -Eq -f <(printf '%s\n' "$patterns")
  rc=$?
  # grep exits 2+ when the patterns themselves are broken (an unbalanced
  # regex, an unreadable file), not when nothing matches — and "nothing
  # matches" is the only thing a skip may rest on. Anything else runs.
  if [ "$rc" -ge 2 ]; then
    return 0
  fi
  return "$rc"
}

# The changed file names the strict-voice gate decides on: everything that
# differs from the merge-base with main, committed work only (--diff-filter is
# deliberately not used — deletions count too), with renames expanded so a file
# moved OUT of a watched directory still lists its old, watched path (rename
# detection alone would report only the new, unwatched path and wrongly skip).
# Empty on any git failure — which the gate reads as "run", the safe default.
strict_voice_changed_files() {
  local base
  base=$(git merge-base origin/main HEAD 2>/dev/null) || return 0
  git diff --no-renames --name-only "$base" HEAD 2>/dev/null || true
}

echo "--- :speech_balloon: Voice resolution must leave the cooperative pool (strict plan)"
# UnitTests skips the end-to-end starvation repro by design: the local pool grows
# past its nominal width under blocking, so the repro needs
# LIBDISPATCH_COOPERATIVE_POOL_STRICT=1, which is set only in
# VoiceResolveStarvationStrict.xctestplan and would starve every other test in
# the plan. This step runs that plan against the products already built above, so
# the starvation test does run in CI rather than only on a developer machine.
# Synchronous: the plan holds one test with a 10 s deadline; a regression fails
# by its own assertion, not by the runner being killed.
run_strict_voice_resolution_phase() {
  # xcodebuild refuses a result bundle path that already exists (same reason
  # run_test_phase rm -rf's its bundle per attempt).
  rm -rf "$LOG_DIR/auris-strict-voice-resolution.xcresult"
  xcodebuild test-without-building -scmProvider system \
    -project podcasts.xcodeproj \
    -scheme pocketcasts \
    -testPlan VoiceResolveStarvationStrict \
    -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$DERIVED" \
    -clonedSourcePackagesDirPath "$DERIVED/SourcePackages" \
    -disableAutomaticPackageResolution \
    -resultBundlePath "$LOG_DIR/auris-strict-voice-resolution.xcresult" \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 60 \
    -maximum-test-execution-time-allowance 120 \
    ARCHS=arm64 \
    CODE_SIGN_STYLE=Automatic \
    CODE_SIGN_IDENTITY="-" \
    SKIP_LINT=1 \
    > "$LOG_DIR/strict-voice-resolution.log" 2>&1
}
# Strict plan: start of the phase's verbatim call site (retry self-test)
set +e
# On main the plan always runs (BUILDKITE_BRANCH=main). On a PR it runs only
# when the diff touches a voice or CI file; the paths list is
# lib/strict-voice-paths.txt, and an unresolvable diff runs the plan — the
# safe default. A skipped run is announced in the log, so a reader sees why
# there is no strict-plan section rather than assuming it never happened.
CHANGED_FILES=$(strict_voice_changed_files)
if printf '%s\n' "$CHANGED_FILES" | strict_voice_plan_should_run \
     "$AURIS_LIB_DIR/strict-voice-paths.txt" "${BUILDKITE_BRANCH:-}"; then
  run_strict_voice_resolution_phase
  STRICT_VOICE_RESOLUTION_STATUS=$?
  # The same startup race can strike the strict plan; the shared backstop resets
  # and retries it exactly like the main phase.
  startup_race_backstop "$LOG_DIR/strict-voice-resolution.log" STRICT_VOICE_RESOLUTION_STATUS run_strict_voice_resolution_phase
else
  echo "strict voice-resolution plan skipped: no voice or CI file changed on this branch (${BUILDKITE_BRANCH:-})"
  STRICT_VOICE_RESOLUTION_STATUS=0
  STRICT_VOICE_RESOLUTION_SKIPPED=1
fi
set -e
# Distinguish a real test failure from a runner that never started a test: the
# latter says nothing about voice resolution, so the verdict below must not
# claim it does.
STRICT_VOICE_RESOLUTION_RUNNER_STARTED=1
if ! grep -qE "Test Case '-\[|◇ Test " "$LOG_DIR/strict-voice-resolution.log" 2>/dev/null; then
  STRICT_VOICE_RESOLUTION_RUNNER_STARTED=0
fi
# Strict plan: end of the phase's verbatim call site
if [ "$STRICT_VOICE_RESOLUTION_STATUS" -ne 0 ]; then
  echo "strict voice-resolution plan failed; tail of its log:"
  tail -40 "$LOG_DIR/strict-voice-resolution.log"
fi

# The result bundle uploads ONLY on failure (spec, 2026-12-14): a green run's
# bundle is ~70 MB nobody opens, and it rode Merlin's connection every run. The
# .log files upload unconditionally either way. The gate IS the final verdict —
# tests_verdict, the same function step_result exits with — so a red run cannot
# miss its bundle and a green run (including a known-failures run the verdict
# takes as green) cannot ship one. The strict voice-resolution bundle follows
# its own plan's status the same way: zipped when the plan is red, removed when
# it is green, never left on the agent. The tested gate lives in
# step-verdict.sh next to the verdict it mirrors.
source "$(dirname "$0")/../lib/step-verdict.sh"
result_bundle_gate \
  "$RESULT_BUNDLE" \
  "$LOG_DIR/auris-strict-voice-resolution.xcresult" \
  "${TEST_STATUS:-1}" "${COVERAGE_STATUS:-1}" "${STRICT_VOICE_RESOLUTION_STATUS:-1}"
# The live log is streamed over a link that has dropped chunks, so a failure's
# detail can be missing from what Buildkite shows. These files under artifacts are
# then the only complete record, which is why they are listed here as well as in
# the pipeline's artifact_paths: this says what should be there, and a missing one
# is visible in the step's own output rather than noticed later by whoever needs it.
echo "--- :package: Artifacts"
for f in "$LOG_DIR"/*.log "$LOG_DIR"/*.xcresult.zip; do
  [ -e "$f" ] && echo "  $(basename "$f")  $(wc -c < "$f" | tr -d ' ') bytes"
done

echo "--- :package: Shutting the simulator down"
# Run here as well as on exit so the step reports it rather than only doing it.
shutdown_simulator
echo "Simulator $CI_SIMULATOR_NAME shut down"

echo "--- :broom: Stopping this build's Interface Builder processes"
# The record was taken while the build ran. Only recorded processes are stopped,
# and only if their start time still matches: a reused pid is a different process.
# The simulator is shut down inside the cleanup first, since a helper wedged in
# an uninterruptible wait is released by the runtime going away and would
# otherwise be reported as a survivor that was about to clear on its own.
if ib_cleanup "$IB_RECORD" "$SIMULATOR_ID" 10; then
  echo "all recorded Interface Builder processes stopped"
else
  echo "some recorded Interface Builder processes survived; see the list above"
  IB_CLEANUP_STATUS=1
fi
# Processes never tied to this job are named, never killed.
LEFTOVERS="$(ib_unrecorded "$IB_RECORD")"
if [ -n "$LEFTOVERS" ]; then
  echo "Interface Builder processes not tied to this job, left running:"
  echo "$LEFTOVERS" | sed 's/^/  /'
fi

echo "--- :information: Startup-race backstop"
# Spec asked the evidence to say whether the reset alone was enough, so the
# summary states it either way rather than leaving a fired retry to be found
# in the artifacts.
if [ "$BACKSTOP_FIRED" -eq 1 ]; then
  # Absolute paths as recorded: exactly the files that exist.
  for __fired_log in $BACKSTOP_ATTEMPT1_LOGS; do
    echo "The startup-race backstop FIRED: that phase ran twice; attempt 1's log is $__fired_log."
  done
else
  echo "The startup-race backstop did not fire."
fi

echo "--- :result: Result"
# The whole Result block — the echoes, the gates and the step's exit — lives in
# step_result, shared with the verdict self-test, so the tested code is the
# code that runs and no ordering mistake can slip in between. The library is
# already sourced above (the result-bundle gate uses tests_verdict).
step_result
