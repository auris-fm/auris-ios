#!/bin/bash
# The main-suite skip guard: on a main build, decide whether the suite steps
# (lint, build-and-test) can be left out of the uploaded pipeline.
#
# Why: iOS has no merge queue, so a squash merge lands a tree nobody has
# built — the PR head's build ran before main moved. When the squash's tree is
# byte-identical to the merged PR head's tree, the head's green run proves this
# exact tree; running the suite again on main would only repeat it. Buildkite's
# per-step commit statuses (step key in the context) are the proof that the
# head's build really ran both steps: a draft build filters the suite steps out
# and creates no statuses, so a draft-only green fails the check by
# construction.
#
# The decision defaults to RUNNING on every unclear answer — no associated PR,
# more than one, a red or missing step status, an unreachable API, no
# credential — because a skipped suite that should have run is silent, while a
# run that could have been skipped only costs minutes. The reason for whichever
# path is taken is printed and left in AURIS_MAIN_SKIP_REASON for the caller to
# annotate.

# shellcheck disable=SC2034  # read by the callers (the upload generator), not here
# The GitHub token comes from the checkout's own credential helper. It is
# read here and used in memory only: it is never echoed, logged, or placed in
# a URL, and it reaches curl through stdin, not argv (this machine has other
# accounts; argv is visible to them). The guard only runs on main — this
# script adds no new exposure on PR builds, which could reach the same
# credential helper either way but do not execute the guard.
main_skip_gh_token() {
  # GIT_TERMINAL_PROMPT=0: with no stored credential, fill must fail fast
  # (the caller reports "no credential" and the guard runs) instead of
  # waiting on a prompt the job can never answer.
  printf 'protocol=https\nhost=github.com\n\n' | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null \
    | sed -n 's/^password=//p' | head -1
}

# GET <path> against api.github.com with the checkout credential. All headers
# travel through stdin (-H @-) so the token never appears in curl's argv.
main_skip_gh_api() {
  local path="$1" token
  token="$(main_skip_gh_token)"
  [ -n "$token" ] || return 9
  printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n' "$token" \
    | curl -fsS --max-time 30 -H @- "https://api.github.com$path"
}

# The decision below fetches three things with main_skip_gh_api: the PRs the
# squash commit is associated with, each commit's tree, and the head's commit
# statuses. Each fetch fails loudly (non-zero) so the decision falls through
# to running.

# The step contexts are derived from the steps file, not hardcoded: a step key
# rename must be picked up here, not silently missed. Prints one context per
# line for every suite step key; fails when any expected key is missing from
# the file, which makes the caller run the suite.
main_skip_expected_contexts() {
  local steps_file="$1" key
  for key in lint build-and-test; do
    awk -v key="$key" '
      /^[[:space:]]*- label:/ { in_step = 1 }
      in_step && $0 ~ "^[[:space:]]*key: " key "$" { found = 1; exit }
      END { exit !found }
    ' "$steps_file" || return 1
    # The prefix is the pipeline slug's per-step-status setting, confirmed
    # against a real post-setting head: build 1141's statuses are exactly
    # buildkite/auris-ios/{pipeline,pipeline-upload,lint,build-and-test}.
    printf 'buildkite/auris-ios/%s\n' "$key"
  done
}

# The latest status for one context: the statuses endpoint returns newest
# first, so the first entry for that context wins — a retry that passed after a
# failure is green, one that failed after a pass is red.
main_skip_latest_status() {
  local ctx="$1"
  python3 -c '
import json, sys
ctx = sys.argv[1]
try:
    statuses = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for s in statuses:
    if s.get("context") == ctx:
        print(s.get("state", ""))
        sys.exit(0)
sys.exit(1)
' "$ctx"
}

# The decision: exit 0 = skip the suite steps, exit 1 = run them.
# AURIS_MAIN_SKIP_REASON always carries the reason.
main_suite_skip_should_skip() {
  local branch="$1" commit="$2"
  AURIS_MAIN_SKIP_REASON=""

  if [ "$branch" != "main" ]; then
    AURIS_MAIN_SKIP_REASON="run: not main ($branch)"
    return 1
  fi

  local prs
  prs="$(main_skip_gh_api "/repos/auris-fm/auris-ios/commits/$commit/pulls")" || {
    AURIS_MAIN_SKIP_REASON="run: cannot look up the squash commit's PRs (API error or no credential)"
    return 1
  }

  # Exactly one merged PR, and its head is what we compare against.
  local head_sha
  head_sha="$(printf '%s' "$prs" | python3 -c '
import json, sys
try:
    prs = json.load(sys.stdin)
except Exception:
    sys.exit(1)
merged = [p for p in prs if p.get("merged_at")]
if len(merged) != 1:
    sys.exit(1)
print(merged[0]["head"]["sha"])
')" || {
    if [ "$(printf '%s' "$prs" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null)" = "0" ]; then
      AURIS_MAIN_SKIP_REASON="run: no associated PR (direct push, or GitHub has not linked the squash yet)"
    else
      AURIS_MAIN_SKIP_REASON="run: zero or several merged PRs associated with the squash commit"
    fi
    return 1
  }

  # Tree equality is the core of the proof.
  local squash_tree head_tree
  squash_tree="$(main_skip_gh_api "/repos/auris-fm/auris-ios/commits/$commit" | python3 -c 'import json,sys; d=json.load(sys.stdin); t=d.get("tree") or d.get("commit",{}).get("tree"); print(t["sha"] if t else sys.exit(1))')" || {
    AURIS_MAIN_SKIP_REASON="run: cannot read the squash commit's tree"
    return 1
  }
  head_tree="$(main_skip_gh_api "/repos/auris-fm/auris-ios/commits/$head_sha" | python3 -c 'import json,sys; d=json.load(sys.stdin); t=d.get("tree") or d.get("commit",{}).get("tree"); print(t["sha"] if t else sys.exit(1))')" || {
    AURIS_MAIN_SKIP_REASON="run: cannot read the PR head commit's tree"
    return 1
  }
  if [ "$squash_tree" != "$head_tree" ]; then
    AURIS_MAIN_SKIP_REASON="run: main moved after the PR built (squash tree $squash_tree != head tree $head_tree)"
    return 1
  fi

  # Both suite-step contexts must be green, latest status per context.
  local statuses contexts ctx state
  contexts="$(main_skip_expected_contexts "${AURIS_MAIN_SKIP_STEPS_FILE:-/dev/null}")" || {
    AURIS_MAIN_SKIP_REASON="run: the steps file does not name both suite step keys"
    return 1
  }
  statuses="$(main_skip_gh_api "/repos/auris-fm/auris-ios/commits/$head_sha/statuses?per_page=100")" || {
    AURIS_MAIN_SKIP_REASON="run: cannot read the head's commit statuses"
    return 1
  }
  while IFS= read -r ctx; do
    state="$(printf '%s' "$statuses" | main_skip_latest_status "$ctx")" || {
      AURIS_MAIN_SKIP_REASON="run: no $ctx status on the head (built before per-step statuses, or a draft-only green)"
      return 1
    }
    if [ "$state" != "success" ]; then
      AURIS_MAIN_SKIP_REASON="run: latest $ctx status on the head is $state"
      return 1
    fi
  done <<EOF2
$contexts
EOF2

  AURIS_MAIN_SKIP_REASON="skip: squash tree $squash_tree is the PR head's tree, and the head shows green lint and build-and-test step statuses"
  return 0
}
