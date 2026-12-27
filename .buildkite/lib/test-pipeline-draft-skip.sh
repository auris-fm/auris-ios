#!/bin/bash
# Draft PRs are not ready for review: their builds answer a question no one
# asked yet. Every step that runs on PR builds carries the draft condition and
# skips a draft; main and merge-queue builds have no draft state and always
# pass it. The beta-upload step is deliberately different — it is main-only by
# its own condition, so a draft can never publish regardless.
# Run: bash .buildkite/lib/test-pipeline-draft-skip.sh
set -u
PIPELINE="$(cd "$(dirname "$0")/.." && pwd)/auris-pipeline.yml"
PASS=0; FAIL=0
report() { if [ "$1" -eq 0 ]; then echo "PASS  $2"; PASS=$((PASS+1)); else echo "FAIL  $2"; FAIL=$((FAIL+1)); fi; }

# One block per step: from its "- label:" line to the next "- label:" (or EOF).
blocks=$(awk '/^  - label:/{if (n++) print "\n---"; printf "%s", $0; next} n{print "\n" $0}' "$PIPELINE" | awk 'BEGIN{RS="\n---"} NF')

echo "$blocks" | awk -F'\n' '/key:/{print}' | grep -q "key: lint" && echo "$blocks" | grep -q "key: build-and-test" && echo "$blocks" | grep -q "key: beta-upload"
report $? "the pipeline still defines lint, build-and-test and beta-upload"

# Every PR-running step carries the draft condition.
for key in lint build-and-test; do
  block=$(echo "$blocks" | awk -v key="key: $key" '
    $0 ~ key {f=1} f{print} f && /^  - label:/ && !/key: '"$key"'/ {exit}' | head -20)
  echo "$block" | grep -q 'if: "!build.pull_request.draft"'
  report $? "$key carries the draft condition"
done

# The beta-upload step stays main-only: that is what keeps a draft from
# publishing, not the draft condition.
beta=$(echo "$blocks" | awk '/key: beta-upload/{f=1} f{print} f && /^  - label:/ && !/key: beta-upload/ {exit}')
echo "$beta" | grep -q 'if: build.branch == "main"'
report $? "beta-upload remains main-only"
echo "$beta" | grep -q "draft" || true
if echo "$beta" | grep -q "draft"; then report 1 "beta-upload needs no draft term (its main-only condition already excludes drafts)"; else report 0 "beta-upload carries no redundant draft term"; fi

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
