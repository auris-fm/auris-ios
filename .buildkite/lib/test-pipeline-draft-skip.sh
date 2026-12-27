#!/bin/bash
# Draft PRs are not ready for review: their builds answer a question no one
# asked yet. Every step that runs on PR builds carries the draft condition and
# skips a draft; main and merge-queue builds have no draft state and always
# pass it. The beta-upload step is the exception that proves the rule: it is
# already limited to main by its own condition, which is what keeps a draft
# from publishing, so it carries no draft term.
# Run: bash .buildkite/lib/test-pipeline-draft-skip.sh
set -u
PIPELINE="$(cd "$(dirname "$0")/.." && pwd)/auris-pipeline.yml"
PASS=0; FAIL=0
report() { if [ "$1" -eq 0 ]; then echo "PASS  $2"; PASS=$((PASS+1)); else echo "FAIL  $2"; FAIL=$((FAIL+1)); fi; }

# One record per step: awk splits the file at "\n  - ", the start of each
# step in this pipeline's `steps:` list. Nested list items are indented
# deeper, so they never start a record.
n_steps=$(awk 'BEGIN{RS="\n  - "} END{print NR-1}' "$PIPELINE")
[ "$n_steps" -ge 3 ]
report $? "the pipeline still has its steps ($n_steps found)"

bad=$(awk 'BEGIN{RS="\n  - "} NR>1 && $0 !~ /if: build\.branch == "main"/ && $0 !~ /if: "!build\.pull_request\.draft"/ {n++; print "  missing: " substr($0, index($0, "label:"), 30)} END{print n+0 > "/dev/stderr"; exit (n>0)}' "$PIPELINE" 2>/dev/null)
report $? "every step not limited to main carries the draft condition"

n_mainonly=$(awk 'BEGIN{RS="\n  - "} NR>1 && $0 ~ /if: build\.branch == "main"/ {n++} END{print n+0}' "$PIPELINE")
[ "$n_mainonly" -eq 1 ]
report $? "exactly one step is limited to main (beta-upload)"

mainonly_block=$(awk 'BEGIN{RS="\n  - "} NR>1 && $0 ~ /if: build\.branch == "main"/{print; exit}' "$PIPELINE")
if echo "$mainonly_block" | grep -q "draft"; then
  report 1 "the main-only step carries no redundant draft term"
else
  report 0 "the main-only step carries no redundant draft term"
fi

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
