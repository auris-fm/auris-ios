#!/usr/bin/env bash
# Proof that the step's verdict trusts the coverage guard over xcodebuild's
# raw exit status, and tolerates a red xcodebuild only when the guard reports
# real, listed failures (guard exit 10, not a bare 0).
#
# A gate that exits on xcodebuild's raw status alone turns a run whose only
# failures are the listed known failures permanently red, which makes the
# known-failures list decoration. But a red xcodebuild beside a guard 0 — no
# test failures at all — is an infrastructure failure the guard cannot see,
# and excusing it would turn the gate into a rubber stamp. The guard's exit
# codes are what make the two distinguishable. One case per row of that
# decision, plus the disagreement row. The guard's own self-test proves exit
# 10 means the recording's failures are all listed; this file proves what the
# step then does with each code.
#
# The final cases run step_result — the exact block CI runs — under the
# pipeline's shell options (set -euo pipefail), because the block must print
# its verdict and its gate messages before exiting even when a gate fails;
# under errexit an unguarded command substitution would end the step silently
# on the first non-zero status.
#
# Run: bash .buildkite/lib/test-step-verdict.sh

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=step-verdict.sh
source "$HERE/step-verdict.sh"

results=0
cases=0

case_verdict() {
  local name="$1" test_status="$2" coverage_status="$3" want="$4" want_say="$5" want_words="${6:-}"
  local out rc
  out="$(tests_verdict "$test_status" "$coverage_status")"
  rc=$?
  cases=$((cases + 1))
  local shape_ok=no
  { [ "$want_say" = no ] && [ -z "$out" ]; } && shape_ok=yes
  { [ "$want_say" = yes ] && [ -n "$out" ]; } && shape_ok=yes
  local words_ok=yes
  if [ "$want_say" = yes ] && [ -n "$want_words" ]; then
    printf '%s' "$out" | grep -q "$want_words" && words_ok=yes || words_ok=no
  fi
  if [ "$rc" -eq "$want" ] && [ "$shape_ok" = yes ] && [ "$words_ok" = yes ]; then
    printf 'PASS  %s\n' "$name"
    results=$((results + 1))
  else
    printf 'FAIL  %s (exit %s, want %s; said: %s)\n' "$name" "$rc" "$want" "${out:-nothing}"
  fi
}

case_verdict "both green exits 0" 0 0 0 no
case_verdict "red xcodebuild beside guard 10 exits 0, with the reason said" 65 10 0 yes "known-failures"
case_verdict "red xcodebuild beside guard 0 stays red" 65 0 65 yes "infrastructure"
case_verdict "green xcodebuild beside guard 10 fails on the disagreement" 0 10 10 yes "disagreement"
case_verdict "an unlisted failure fails the step, with the reason said" 65 1 1 yes "rejected"
case_verdict "missing or partial coverage fails the step even when xcodebuild is green" 0 1 1 yes "rejected"

out="$(tests_verdict 65 10)"
cases=$((cases + 1))
if printf '%s' "$out" | grep -q "exited 65" && printf '%s' "$out" | grep -q "known-failures"; then
  printf 'PASS  the tolerated-red reason states the status and the acceptance\n'
  results=$((results + 1))
else
  printf 'FAIL  the tolerated-red reason is missing or too vague: %s\n' "$out"
fi
out="$(tests_verdict 65 0)"
cases=$((cases + 1))
if printf '%s' "$out" | grep -q "infrastructure"; then
  printf 'PASS  the infrastructure-red reason names it as such\n'
  results=$((results + 1))
else
  printf 'FAIL  the infrastructure-red reason is missing: %s\n' "${out:-nothing}"
fi

# step_result under the pipeline's shell options, in a subshell so its exit can
# be asserted. Arguments: name, want-exit, TEST_STATUS, COVERAGE_STATUS,
# SELFTEST_STATUS, IB_CLEANUP_STATUS, words that must appear in the output.
result_case() {
  local name="$1" want="$2" test_status="$3" coverage_status="$4" selftest_status="$5" ib_status="$6" want_said="${7:-}" retry_status="${8:-0}" strict_status="${9:-0}" strict_runner_started="${10:-1}" release_artifact_status="${11:-0}" strict_skipped="${12:-0}"
  local out rc
  out="$(bash -euo pipefail -c "
    source '$HERE/step-verdict.sh'
    TEST_STATUS=$test_status COVERAGE_STATUS=$coverage_status SELFTEST_STATUS=$selftest_status \
    BUILD_STEP_SELFTEST_STATUS=0 WATCHDOG_SELFTEST_STATUS=0 BUILD_WATCHDOG_SELFTEST_STATUS=0 \
    REPLAY_SELFTEST_STATUS=0 \
    IB_SELFTEST_STATUS=0 CANCEL_SELFTEST_STATUS=0 GRANTS_SELFTEST_STATUS=0 \
    FILTER_SELFTEST_STATUS=0 VERDICT_SELFTEST_STATUS=0 BETA_UPLOAD_SELFTEST_STATUS=0 \
    RETRY_SELFTEST_STATUS=$retry_status IB_CLEANUP_STATUS=$ib_status \
    RELEASE_ARTIFACT_SELFTEST_STATUS=$release_artifact_status \
    STRICT_VOICE_GATE_SELFTEST_STATUS=0 \
    STRICT_VOICE_RESOLUTION_STATUS=$strict_status \
    STRICT_VOICE_RESOLUTION_RUNNER_STARTED=$strict_runner_started \
    STRICT_VOICE_RESOLUTION_SKIPPED=$strict_skipped \
    step_result
  " 2>&1)"
  rc=$?
  cases=$((cases + 1))
  local said_ok=yes
  if [ -n "$want_said" ]; then
    printf '%s' "$out" | grep -q "$want_said" && said_ok=yes || said_ok=no
  fi
  if [ "$rc" -eq "$want" ] && [ "$said_ok" = yes ]; then
    printf 'PASS  %s\n' "$name"
    results=$((results + 1))
  else
    printf 'FAIL  %s (exit %s, want %s; said: %s)\n' "$name" "$rc" "$want" "${out//$'\n'/ | }"
  fi
}

echo
echo "step_result, the block CI actually runs, under the pipeline's shell options:"
result_case "a known-only run exits 0 from the real block" 0 65 10 0 0 "known-failures"
result_case "a red xcodebuild with no failures stays red, with the reason said" 65 65 0 0 0 "infrastructure"
result_case "an unexpected failure exits non-zero from the real block" 1 65 1 0 0 "rejected"
result_case "a failed self-test exits non-zero, with its message" 1 0 0 1 0 "did not prove" 0
result_case "a failed retry self-test exits non-zero, with its message" 1 0 0 0 0 "resets and retries once" 1
result_case "a failed release-artifact self-test exits non-zero, with its message" 3 0 0 0 0 "refuses a bad bundle" 0 0 1 3
result_case "a green release-artifact self-test does not change a green run" 0 0 0 0 0 "Build and full plan passed" 0 0 1 0
result_case "a failed strict voice-resolution plan exits non-zero, with its message" 1 0 0 0 0 "voice lookup still reaches the cooperative pool" 0 1
result_case "a strict plan whose runner never started a test is infrastructure, not the regression" 1 0 0 0 0 "test runner never started a test" 0 1 0
result_case "a strict plan failure with a started runner is still the regression" 1 0 0 0 0 "voice lookup still reaches the cooperative pool" 0 1 1
result_case "a skipped strict plan says so, and the run is still green" 0 0 0 0 0 "skipped (no voice or CI change on this branch)" 0 0 1 0 1
result_case "Interface Builder survivors exit non-zero, with their message" 1 0 0 0 1 "could not all be stopped"
result_case "a fully green run announces itself" 0 0 0 0 0 "Build and full plan passed"

printf '\n%s/%s cases behaved as intended\n' "$results" "$cases"

# The original bug was a status assigned in the pipeline step and missing from
# step_result's check. The list stops a status being printed unchecked; this
# case stops one being assigned and never listed at all.
echo
echo "every self-test status the step assigns is in step_result's list:"
assigned="$(grep -oE '[A-Z_]*SELFTEST_STATUS=' "$HERE/../commands/auris-build-and-test.sh" | sed 's/=$//' | sort -u)"
# The list body: from the opening SELF_TESTS=" to the line that closes the string.
listed="$(sed -n '/^  SELF_TESTS="\\$/,/^.*"$/p' "$HERE/step-verdict.sh" | grep -oE '^[A-Z_]*SELFTEST_STATUS' | sort -u)"
missing="$(comm -23 <(printf '%s\n' "$assigned") <(printf '%s\n' "$listed"))"
cases=$((cases + 1))
if [ -n "$assigned" ] && [ -z "$missing" ]; then
  printf 'PASS  all %s assigned self-test statuses are checked\n' "$(printf '%s\n' "$assigned" | wc -l | tr -d ' ')"
  results=$((results + 1))
else
  printf 'FAIL  assigned but never checked: %s\n' "${missing:-none assigned?}"
fi

# result_bundle_gate, the exact upload decision CI runs: a red VERDICT uploads
# the zip and leaves no directory; a green verdict (including a known-failures
# run the verdict takes as green) keeps nothing; the strict bundle follows its
# own plan's status. Built with real directories so the zip/erase behavior is
# what is asserted.
gate_cases=0
gate_results=0
gate_case() {
  local name="$1" test_status="$2" coverage_status="$3" strict_status="$4" want_main_zip="$5" want_strict_zip="$6"
  local dir="$(mktemp -d)"
  local main="$dir/auris-main.xcresult" strict="$dir/auris-strict-voice-resolution.xcresult"
  mkdir -p "$main" "$strict"
  printf 'x' > "$main/f"; printf 'x' > "$strict/f"; printf 'x' > "$dir/leftover.log"
  local out rc
  out="$(result_bundle_gate "$main" "$strict" "$test_status" "$coverage_status" "$strict_status" 2>&1)"
  rc=$?
  gate_cases=$((gate_cases + 1))
  local ok=yes
  { [ "$want_main_zip" = yes ] && [ ! -f "$main.zip" ] && ok=no; }
  { [ "$want_main_zip" = yes ] && [ -d "$main" ] && ok=no; }
  { [ "$want_main_zip" = no ] && { [ -e "$main" ] || [ -f "$main.zip" ]; } && ok=no; }
  { [ "$want_strict_zip" = yes ] && [ ! -f "$strict.zip" ] && ok=no; }
  { [ "$want_strict_zip" = yes ] && [ -d "$strict" ] && ok=no; }
  { [ "$want_strict_zip" = no ] && { [ -e "$strict" ] || [ -f "$strict.zip" ]; } && ok=no; }
  { [ -f "$dir/leftover.log" ] || ok=no; }
  if [ "$ok" = yes ] && [ "$rc" -eq 0 ]; then
    printf 'PASS  %s\n' "$name"
    gate_results=$((gate_results + 1))
  else
    printf 'FAIL  %s (exit %s; main zip: %s, strict zip: %s; said: %s)\n' "$name" "$rc" \
      "$([ -f "$main.zip" ] && echo yes || echo no)" "$([ -f "$strict.zip" ] && echo yes || echo no)" "${out:-nothing}"
  fi
  rm -rf "$dir"
}

echo
echo "result_bundle_gate, the upload decision CI actually runs:"
gate_case "red verdict uploads the main bundle, dir removed" 65 0 0 yes no
gate_case "known-failures run (guard 10, red xcodebuild) is green: no bundle" 65 10 0 no no
gate_case "fully green run keeps nothing" 0 0 0 no no
gate_case "coverage rejection uploads the bundle" 0 1 0 yes no
gate_case "red strict plan uploads its bundle, dir removed" 0 0 1 no yes
gate_case "green strict plan removes its bundle without upload" 0 0 0 no no

# A zip that writes a partial archive and then fails: no .zip may survive
# (the artifact glob would upload it), the directory is kept, the failure is
# logged, and the gate itself still returns 0 so the verdict is untouched.
echo
echo "result_bundle_gate with a failing zip stub:"
stub_dir="$(mktemp -d)"
cat > "$stub_dir/zip" <<'STUB'
#!/usr/bin/env bash
# mimic a disk-full/killed zip: create the archive, then fail
: > "${@: -1}.zip" 2>/dev/null || : > ./partial.zip
exit 12
STUB
chmod +x "$stub_dir/zip"
fdir="$(mktemp -d)"
fmain="$fdir/auris-main.xcresult"; fstrict="$fdir/auris-strict-voice-resolution.xcresult"
mkdir -p "$fmain" "$fstrict"; printf x > "$fmain/f"; printf x > "$fstrict/f"
gate_cases=$((gate_cases + 1))
out="$(PATH="$stub_dir:$PATH" result_bundle_gate "$fmain" "$fstrict" 65 0 0 2>&1)"
grc=$?
if [ "$grc" -eq 0 ] && [ ! -e "$fmain.zip" ] && [ -d "$fmain" ] \
   && [ ! -e "$fstrict.zip" ] && [ ! -d "$fstrict" ] \
   && printf '%s' "$out" | grep -q "zip of auris-main.xcresult failed"; then
  printf 'PASS  failing zip: no archive kept, directory kept, logged, exit 0\n'
  gate_results=$((gate_results + 1))
else
  printf 'FAIL  failing zip (exit %s; main zip: %s, dir: %s; strict zip: %s, dir: %s; said: %s)\n' "$grc" \
    "$([ -e "$fmain.zip" ] && echo yes || echo no)" "$([ -d "$fmain" ] && echo yes || echo no)" \
    "$([ -e "$fstrict.zip" ] && echo yes || echo no)" "$([ -d "$fstrict" ] && echo yes || echo no)" "${out:-nothing}"
fi
rm -rf "$stub_dir" "$fdir"

printf '\n%s/%s gate cases behaved as intended\n' "$gate_results" "$gate_cases"
# One combined check as the very last line: the file's exit status is what
# VERDICT_SELFTEST_STATUS captures, so a failing gate case fails it too —
# not just prints FAIL under a last line that happens to be true.
[ "$gate_results" -eq "$gate_cases" ] && [ "$results" -eq "$cases" ]
