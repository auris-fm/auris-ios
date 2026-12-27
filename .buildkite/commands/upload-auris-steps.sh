#!/bin/bash
# Uploads the auris pipeline steps, deciding first whether a main build needs
# the suite at all. See auris-pipeline.yml and lib/main-suite-skip.sh for the
# why; lib/test-main-suite-skip.sh proves the decision, this script's
# self-test proves the upload paths.
set -euo pipefail

AURIS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AURIS_STEPS="$AURIS_ROOT/.buildkite/auris-steps.yml"
AURIS_STEPS_MAIN_SKIP="$AURIS_ROOT/.buildkite/auris-steps-main-skip.yml"
AURIS_LIB="$AURIS_ROOT/.buildkite/lib"

# A caller (or this script's self-test) may pre-define the decision to stub
# it; the real lib is loaded only when the function is not already there.
if ! declare -F main_suite_skip_should_skip >/dev/null 2>&1; then
  # shellcheck disable=SC1091  # loaded at runtime; the self-test proves the wiring
  source "$AURIS_LIB/main-suite-skip.sh"
fi
export AURIS_MAIN_SKIP_STEPS_FILE="$AURIS_STEPS"

annotate() {
  local style="$1" body="$2"
  if command -v buildkite-agent >/dev/null 2>&1; then
    buildkite-agent annotate --style "$style" "$body" 2>/dev/null || true
  fi
  printf '%s\n' "$body"
}

# The decision runs before anything is uploaded: a red self-test stops the
# upload rather than silently deciding with broken logic.
bash "$AURIS_LIB/test-main-suite-skip.sh" >/dev/null

# The branch is checked here as well as inside the decision: the skip file is
# for main builds only, so a misbehaving decision cannot skip a PR's suite.
# A non-main branch never consults the guard (checked above), so the reason
# has no value from it; the annotation still needs one. The skip path's reason
# comes from the guard and must not be overwritten.
# The guard runs first, on every build: it handles a non-main branch itself
# (no API call, reason set), so every path gets its reason from one place. The
# branch check stays as the second condition — a safeguard against a decision
# function that misbehaves, and a statement of intent: only main may skip.
if main_suite_skip_should_skip "${BUILDKITE_BRANCH:-}" "${BUILDKITE_COMMIT:-}" && [ "${BUILDKITE_BRANCH:-}" = "main" ]; then
  annotate "info" "Main suite skipped: $AURIS_MAIN_SKIP_REASON. Only the TestFlight beta upload runs; the suite ran green on the identical PR head tree."
  buildkite-agent pipeline upload "$AURIS_STEPS_MAIN_SKIP"
else
  annotate "info" "Main suite runs: $AURIS_MAIN_SKIP_REASON"
  buildkite-agent pipeline upload "$AURIS_STEPS"
fi
