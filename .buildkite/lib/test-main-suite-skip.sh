#!/bin/bash
# shellcheck disable=SC2016,SC2319  # assembled scripts must not expand at assembly time; `report $?` after a test is the house pattern
# On main, the full suite (lint + build-and-test) costs ~50-70 minutes of the
# single auris-ios agent, and the squash commit is a tree nobody built: the PR
# head's build ran before main moved. This proves the guard the pipeline
# upload consults: the suite steps are left out of the uploaded pipeline ONLY
# when the squash's tree is byte-identical to the merged PR head's tree AND
# that exact head SHA shows a green latest status on both suite-step contexts
# (`buildkite/auris-ios/lint`, `buildkite/auris-ios/build-and-test`). Every
# unclear situation — no associated PR, more than one, a red or missing step
# status, an unreachable API, no credential — defaults to RUNNING. A skipped
# suite must only ever be a proven-built tree, never an accident.
set -u
# SC2016: the assembled scripts must NOT expand at assembly time.
# SC2318/SC2319: `report $?` directly after a test command is the house pattern.
SCRIPT="$(cd "$(dirname "$0")/../lib" && pwd)/main-suite-skip.sh"
STEPS_FILE="$(cd "$(dirname "$0")/.." && pwd)/auris-steps.yml"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
PASS=0; FAIL=0
report() { if [ "$1" -eq 0 ]; then echo "PASS  $2"; PASS=$((PASS+1)); else echo "FAIL  $2"; FAIL=$((FAIL+1)); fi; }

extract_fn() {
  awk -v fn="$1" 'index($0, fn "() {") == 1 {f=1} f{print} f && index($0, "}") == 1 {exit}' "$SCRIPT"
}

# Assemble the decision in a fresh bash: the fetchers are stubbed per case by
# writing fixtures the stubs serve from files.
SQUASH_SHA=1111111111111111111111111111111111111111
HEAD_SHA=2222222222222222222222222222222222222222
OTHER_SHA=3333333333333333333333333333333333333333

one_pr='[{"number": 7, "merged_at": "2026-12-27T10:00:00Z", "head": {"sha": "'$HEAD_SHA'"}}]'
no_pr='[]'
two_prs='[{"number": 7, "merged_at": "2026-12-27T10:00:00Z", "head": {"sha": "'$HEAD_SHA'"}},{"number": 8, "merged_at": "2026-12-27T10:05:00Z", "head": {"sha": "'$OTHER_SHA'"}}]'
# statuses fixture builder: args are context=state pairs, in order (newest first,
# as the statuses endpoint returns them)
mk_statuses() {
  local out="[" sep=""
  for pair in "$@"; do
    local ctx="${pair%%=*}" st="${pair#*=}"
    out="$out$sep{\"context\": \"buildkite/auris-ios/$ctx\", \"state\": \"$st\"}"
    sep=", "
  done
  printf '%s]' "$out"
}

# write fixtures under <dir>/commits/<sha>/<endpoint>, creating parents
fixt() { local path="$1"; mkdir -p "$(dirname "$path")"; cat > "$path"; }

decide() { # decide <fixture-dir> <branch>
  local dir="$1" branch="$2" rc
  {
    printf '%s\n' 'main_skip_gh_api() { local p="${1%%\?*}"; cat "$STUB_DIR/api_$(printf "%s" "${p#/repos/auris-fm/auris-ios/}" | tr "/" "_")"; }'
    printf 'STUB_DIR=%q\n' "$dir"
    printf 'AURIS_MAIN_SKIP_STEPS_FILE=%q\n' "$STEPS_FILE"
    extract_fn main_skip_expected_contexts
    extract_fn main_skip_latest_status
    extract_fn main_suite_skip_should_skip
    printf 'main_suite_skip_should_skip %q %q; rc=$?; echo "reason: $AURIS_MAIN_SKIP_REASON"; exit $rc\n' "$branch" "$SQUASH_SHA"
  } > "$TMP_DIR/case.sh"
  local out
  out=$(bash "$TMP_DIR/case.sh"); rc=$?
  printf '%s\n' "$out"
  return "$rc"
}

# --- skip path: identical trees, both suite contexts green ---

d="$TMP_DIR/skip"; mkdir -p "$d"
printf '%s' "$one_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$SQUASH_SHA" | fixt "$d/api_commits_${SQUASH_SHA}"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$HEAD_SHA" | fixt "$d/api_commits_${HEAD_SHA}"
mk_statuses "lint=success" "build-and-test=success" | fixt "$d/api_commits_${HEAD_SHA}_statuses"
out=$(decide "$d" main); rc=$?
[ $rc -eq 0 ]
report $? "identical tree + green lint and build-and-test statuses on the head -> skip (got: $out)"
echo "$out" | grep -q "skip"
report $? "the skip case names its reason (got: $out)"

# --- run paths: every unclear situation ---

d="$TMP_DIR/tree-mismatch"; mkdir -p "$d"
printf '%s' "$one_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
printf '{"sha": "%s", "tree": {"sha": "treeSquash"}}' "$SQUASH_SHA" | fixt "$d/api_commits_${SQUASH_SHA}"
printf '{"sha": "%s", "tree": {"sha": "treeHead"}}' "$HEAD_SHA" | fixt "$d/api_commits_${HEAD_SHA}"
mk_statuses "lint=success" "build-and-test=success" | fixt "$d/api_commits_${HEAD_SHA}_statuses"
out=$(decide "$d" main); rc=$?
[ $rc -ne 0 ]
report $? "tree differs (main moved after the PR built) -> run (got: $out)"

d="$TMP_DIR/lint-red"; mkdir -p "$d"
printf '%s' "$one_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$SQUASH_SHA" | fixt "$d/api_commits_${SQUASH_SHA}"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$HEAD_SHA" | fixt "$d/api_commits_${HEAD_SHA}"
mk_statuses "lint=failure" "build-and-test=success" | fixt "$d/api_commits_${HEAD_SHA}_statuses"
out=$(decide "$d" main); rc=$?
[ $rc -ne 0 ]
report $? "lint red on the head -> run (got: $out)"

d="$TMP_DIR/pre-setting-head"; mkdir -p "$d"
printf '%s' "$one_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$SQUASH_SHA" | fixt "$d/api_commits_${SQUASH_SHA}"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$HEAD_SHA" | fixt "$d/api_commits_${HEAD_SHA}"
mk_statuses "lint=success" | fixt "$d/api_commits_${HEAD_SHA}_statuses"
out=$(decide "$d" main); rc=$?
[ $rc -ne 0 ]
report $? "a head built before per-step statuses has no build-and-test context -> run (got: $out)"

d="$TMP_DIR/retry-red"; mkdir -p "$d"
printf '%s' "$one_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$SQUASH_SHA" | fixt "$d/api_commits_${SQUASH_SHA}"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$HEAD_SHA" | fixt "$d/api_commits_${HEAD_SHA}"
# oldest first: passed, then failed on retry — the LATEST per context decides
mk_statuses "build-and-test=failure" "lint=success" "build-and-test=success" | fixt "$d/api_commits_${HEAD_SHA}_statuses"
out=$(decide "$d" main); rc=$?
[ $rc -ne 0 ]
report $? "passed then failed on retry: the latest build-and-test status is red -> run (got: $out)"

d="$TMP_DIR/retry-green"; mkdir -p "$d"
printf '%s' "$one_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$SQUASH_SHA" | fixt "$d/api_commits_${SQUASH_SHA}"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$HEAD_SHA" | fixt "$d/api_commits_${HEAD_SHA}"
mk_statuses "build-and-test=success" "lint=success" "lint=failure" | fixt "$d/api_commits_${HEAD_SHA}_statuses"
out=$(decide "$d" main); rc=$?
[ $rc -eq 0 ]
report $? "failed then passed on retry: the latest lint status is green -> skip (got: $out)"

d="$TMP_DIR/draft-green"; mkdir -p "$d"
# A draft-only green creates no per-step statuses (the steps were filtered out),
# so this is the pre-setting fixture by construction: missing build-and-test
# context on an otherwise green head.
printf '%s' "$one_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$SQUASH_SHA" | fixt "$d/api_commits_${SQUASH_SHA}"
printf '{"sha": "%s", "tree": {"sha": "treeA"}}' "$HEAD_SHA" | fixt "$d/api_commits_${HEAD_SHA}"
mk_statuses | fixt "$d/api_commits_${HEAD_SHA}_statuses"
out=$(decide "$d" main); rc=$?
[ $rc -ne 0 ]
report $? "a draft-skip green (no step statuses at all) -> run (got: $out)"

d="$TMP_DIR/no-pr"; mkdir -p "$d"
printf '%s' "$no_pr" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
out=$(decide "$d" main); rc=$?
[ $rc -ne 0 ]
report $? "no associated PR (direct push) -> run (got: $out)"

d="$TMP_DIR/two-prs"; mkdir -p "$d"
printf '%s' "$two_prs" | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
out=$(decide "$d" main); rc=$?
[ $rc -ne 0 ]
report $? "more than one associated PR -> run (got: $out)"

d="$TMP_DIR/api-down"; mkdir -p "$d"
echo 'x' | fixt "$d/api_commits_${SQUASH_SHA}_pulls"
{
  printf 'main_skip_gh_api() { return 7; }\n'
  extract_fn main_skip_expected_contexts
  extract_fn main_skip_latest_status
  extract_fn main_suite_skip_should_skip
  printf 'AURIS_MAIN_SKIP_STEPS_FILE=%q\n' "$STEPS_FILE"
  printf 'main_suite_skip_should_skip main %q; exit $?\n' "$SQUASH_SHA"
} > "$TMP_DIR/api-down.sh"
bash "$TMP_DIR/api-down.sh"; rc=$?
[ $rc -ne 0 ]
report $? "API unreachable -> run (got rc=$rc)"

{
  printf 'main_skip_gh_token() { return 1; }\n'
  extract_fn main_skip_gh_api
  extract_fn main_skip_expected_contexts
  extract_fn main_skip_latest_status
  extract_fn main_suite_skip_should_skip
  printf 'AURIS_MAIN_SKIP_STEPS_FILE=%q\n' "$STEPS_FILE"
  printf 'main_suite_skip_should_skip main %q; exit $?\n' "$SQUASH_SHA"
} > "$TMP_DIR/no-cred.sh"
bash "$TMP_DIR/no-cred.sh"; rc=$?
[ $rc -ne 0 ]
report $? "no credential (git credential fill empty) -> run (got rc=$rc)"

# --- the contexts come from the steps file, not from hardcoded strings ---

assemble_ctx() { # assemble_ctx <steps-file> <out-script>
  {
    extract_fn main_skip_expected_contexts
    printf 'main_skip_expected_contexts %q\n' "$1"
    printf 'echo "rc=$?"\n'
  } > "$2"
}

assemble_ctx "$STEPS_FILE" "$TMP_DIR/ctx-ok.sh"
out=$(bash "$TMP_DIR/ctx-ok.sh")
echo "$out" | grep -qx "buildkite/auris-ios/lint"
report $? "context for lint is derived from the steps file's key (got: $out)"
echo "$out" | grep -qx "buildkite/auris-ios/build-and-test"
report $? "context for build-and-test is derived from the steps file's key (got: $out)"

# a renamed or missing suite key must not silently produce a wrong context:
# if the steps file does not name both suite keys, the guard says so and runs
touch "$TMP_DIR/missing.yml"
assemble_ctx "$TMP_DIR/missing.yml" "$TMP_DIR/ctx-missing.sh"
out=$(bash "$TMP_DIR/ctx-missing.sh" | tail -1)
[ "$out" = "rc=1" ]
report $? "a steps file without both suite keys fails the context derivation (got: $out)"

# --- the token never reaches curl's argv ---

# argv is visible to every account on this machine; the credential must reach
# curl through stdin only. A stub curl records its arguments verbatim and
# fails, so the decision runs (fail-closed) while we assert on what curl saw.
d="$TMP_DIR/argv"; mkdir -p "$d/bin"
cat > "$d/bin/curl" <<'CURLSTUB'
#!/bin/bash
printf '%s\0' "$@" >> "$ARGV_LOG"
exit 7
CURLSTUB
chmod +x "$d/bin/curl"
{
  printf 'PATH=%q:$PATH\n' "$d/bin"
  printf 'ARGV_LOG=%q\nexport ARGV_LOG\n' "$d/argv.log"
  printf 'main_skip_gh_token() { printf "sk-live-TOKENVALUE-abc123\\n"; }\n'
  extract_fn main_skip_gh_api
  printf 'main_skip_gh_api "/repos/auris-fm/auris-ios/commits/x"\n'
} > "$d/run.sh"
# The case is only meaningful if curl really ran and was aimed at the API:
# a broken call would leave no argv.log and this case would pass vacuously.
bash "$d/run.sh" >/dev/null 2>&1
if [ ! -s "$d/argv.log" ] || ! tr '\0' '\n' < "$d/argv.log" | grep -q "api.github.com"; then
  report 1 "curl actually ran against the API (argv log exists and names it)"
else
  report 0 "curl actually ran against the API (argv log exists and names it)"
fi
if grep -q "TOKENVALUE" "$d/argv.log" 2>/dev/null; then
  report 1 "the token never appears in curl's argv"
else
  report 0 "the token never appears in curl's argv"
fi

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
