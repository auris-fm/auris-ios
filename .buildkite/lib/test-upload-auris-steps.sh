#!/bin/bash
# shellcheck disable=SC2016,SC2154,SC2181  # stub env must not expand at assembly; out_* assigned via eval in run_upload
# Self-test for commands/upload-auris-steps.sh: proves which pipeline is
# uploaded on each decision path, that the uploaded YAML is well-formed and
# matches the real steps file, and that the skip annotation says why.
set -u
CMD="$(cd "$(dirname "$0")/../commands" && pwd)/upload-auris-steps.sh"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
PASS=0; FAIL=0
report() { if [ "$1" -eq 0 ]; then echo "PASS  $2"; PASS=$((PASS+1)); else echo "FAIL  $2"; FAIL=$((FAIL+1)); fi; }

# run_upload <branch> <skip?> <uploaded-file-out-var> <annotations-out-var>
# The generator's environment is stubbed: buildkite-agent records what it was
# asked to upload; the decision function is replaced by a stub so this test
# exercises the upload wiring, not the decision logic (that is
# test-main-suite-skip.sh's subject).
run_upload() {
  local branch="$1" skip="$2" out_up="$3" out_ann="$4"
  local dir="$TMP_DIR/run"
  rm -rf "$dir"; mkdir -p "$dir"
  cat > "$dir/buildkite-agent" <<STUB
#!/bin/bash
if [ "\$1" = "pipeline" ] && [ "\$2" = "upload" ]; then
  echo "\$3" >> "$dir/uploaded"
  exit 0
fi
if [ "\$1" = "annotate" ]; then
  shift; echo "\$*" >> "$dir/annotate"
  exit 0
fi
exit 0
STUB
  chmod +x "$dir/buildkite-agent"
  {
    printf 'PATH=%q:$PATH\n' "$dir"
    printf 'BUILDKITE_BRANCH=%q\n' "$branch"
    printf 'BUILDKITE_COMMIT=%q\n' 1111111111111111111111111111111111111111
    printf 'main_suite_skip_should_skip() { return %s; }\n' "$skip"
    printf 'AURIS_MAIN_SKIP_REASON="stub reason"\n'
  } > "$dir/env"
  bash -c "source '$dir/env'; source '$CMD'" > "$dir/log" 2>&1
  eval "$out_up=\$(cat '$dir/uploaded' 2>/dev/null)"
  eval "$out_ann=\$(cat '$dir/annotate' 2>/dev/null)"
}

# --- skip path: only the beta step is uploaded ---

run_upload main 0 out_skip_up out_skip_ann
grep -q "auris-steps-main-skip.yml" <<< "$out_skip_up"
report $? "skip decision uploads the main-skip steps file (got: $out_skip_up)"
[ "$(grep -c "auris-steps" <<< "$out_skip_up")" = "1" ] && grep -q "auris-steps-main-skip.yml" <<< "$out_skip_up"
report $? "skip decision uploads ONLY the main-skip file, not the full steps (got: $out_skip_up)"
grep -qi "skip" <<< "$out_skip_ann"
report $? "skip path annotates that the suite was skipped (got: $out_skip_ann)"
grep -q "stub reason" <<< "$out_skip_ann"
report $? "the annotation carries the guard's reason (got: $out_skip_ann)"

# --- run path: the full steps file is uploaded ---

run_upload main 1 out_run_up out_run_ann
grep -q "auris-steps.yml" <<< "$out_run_up"
report $? "run decision uploads the full steps file (got: $out_run_up)"
! grep -q "auris-steps-main-skip.yml" <<< "$out_run_up"
report $? "run decision never uploads the main-skip file (got: $out_run_up)"
grep -qi "run" <<< "$out_run_ann"
report $? "run path annotates that the suite runs (got: $out_run_ann)"

# --- the run path works without a pre-set reason (the 1133 regression) ---

# In the first 1133 run, a non-main branch short-circuited past the guard, the
# run annotation read AURIS_MAIN_SKIP_REASON unset, and set -u killed the
# upload (exit 1). The env here deliberately does NOT preset that variable:
# the generator must supply the reason itself.
#
# The no-preset-reason case runs the REAL guard (lib/main-suite-skip.sh), not
# a stub: a non-main branch makes no API call, so this is deterministic, and
# the guard must supply the reason itself — the 1133 failure was exactly a
# non-main run with no reason set, dying on set -u.
run_upload_no_reason() {
  local branch="$1" real_lib="$2"
  local dir="$TMP_DIR/noreason"
  rm -rf "$dir"; mkdir -p "$dir/bin"
  cat > "$dir/bin/buildkite-agent" <<'STUB'
#!/bin/bash
echo "BKCALL: $*" >> "${BK_LOG:?}"
exit 0
STUB
  chmod +x "$dir/bin/buildkite-agent"
  {
    printf 'PATH=%q:$PATH\n' "$dir/bin"
    printf 'BK_LOG=%q\nexport BK_LOG\n' "$dir/bk.log"
    printf 'BUILDKITE_BRANCH=%q\n' "$branch"
    printf 'BUILDKITE_COMMIT=%q\n' 1111111111111111111111111111111111111111
    if [ "$real_lib" = "real" ]; then
      # no decision stub at all: the generator sources the real guard
      true
    else
      printf 'main_suite_skip_should_skip() { return %s; }\n' "$skip"
    fi
    # no AURIS_MAIN_SKIP_REASON here
  } > "$dir/env"
  bash -c "source '$dir/env'; source '$CMD'" > "$dir/log" 2>&1
}

run_upload_no_reason "ios/feature" real
[ $? -eq 0 ] && ! grep -qi "unbound variable" "$TMP_DIR/noreason/log"
report $? "non-main run through the real guard does not die on set -u (the 1133 regression)"
grep -q "auris-steps.yml" "$TMP_DIR/noreason/bk.log" && ! grep -q "main-skip.yml" "$TMP_DIR/noreason/bk.log"
report $? "the non-main run uploads the full steps"
grep -qi "not main" "$TMP_DIR/noreason/log"
report $? "the annotation carries the guard's not-main reason (got: $(tail -1 "$TMP_DIR/noreason/log"))"


# --- PR build: no decision branch can ever pick the main-skip file ---

run_upload "ios/feature" 0 out_pr_up out_pr_ann
grep -q "auris-steps-main-skip.yml" <<< "$out_pr_up"
[ $? -ne 0 ]
report $? "a non-main branch with a skip-returning stub still uploads the full steps (got: $out_pr_up)"

# --- the main-skip file stays in step with the real beta step ---

# Everything in the main-skip beta step must match the full steps file's beta
# upload step except depends_on (dropped because the tests did not run) and
# its allow_dependency_failure (meaningless without a dependency). A drift
# here would upload a beta step different from the reviewed one.
python3 - "$ROOT/.buildkite/auris-steps.yml" "$ROOT/.buildkite/auris-steps-main-skip.yml" <<'PYEOF'
import re, sys
def beta_steps(path):
    text = open(path).read()
    blocks = text.split("- label:")
    beta = [b for b in blocks if "key: beta-upload" in b]
    return beta[0]
full, skip = beta_steps(sys.argv[1]), beta_steps(sys.argv[2])
norm = lambda s: [l.strip() for l in s.split("\n")
                  if l.strip() and not l.strip().startswith("#")
                  and "depends_on" not in l
                  and "allow_dependency_failure" not in l]
sys.exit(0 if norm(full) == norm(skip) else 1)
PYEOF
report $? "main-skip beta step matches the full steps file's beta step except depends_on"

# --- the full steps file keeps both suite keys and their draft conditions ---

grep -q "^    key: lint$" "$ROOT/.buildkite/auris-steps.yml"
report $? "full steps file names the lint key (per-step status contexts derive from it)"
grep -q "^    key: build-and-test$" "$ROOT/.buildkite/auris-steps.yml"
report $? "full steps file names the build-and-test key (per-step status contexts derive from it)"

# --- the lib self-test runs before any upload: a red guard stops the upload ---

dir="$TMP_DIR/redlib"; mkdir -p "$dir/bin"
cat > "$dir/bin/buildkite-agent" <<STUB
#!/bin/bash
echo "$@" >> "$dir/calls"
exit 0
STUB
chmod +x "$dir/bin/buildkite-agent"
{
  printf 'PATH=%q:$PATH\n' "$dir/bin"
  printf 'BUILDKITE_BRANCH=main\n'
  printf 'main_suite_skip_should_skip() { return 0; }\n'
  printf 'AURIS_MAIN_SKIP_REASON="stub"\n'
  printf 'bash() { return 3; }\n'
} > "$dir/env"
bash -c "source '$dir/env'; source '$CMD'" >/dev/null 2>&1; rc=$?
[ $rc -ne 0 ]
report $? "a red decision self-test stops the generator (rc=$rc)"
[ -f "$dir/calls" ] && grep -q "pipeline" "$dir/calls"
[ $? -ne 0 ]
report $? "a red decision self-test uploads nothing"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
