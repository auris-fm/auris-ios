#!/bin/bash
# The strict voice-resolution plan costs ~6 of the 31-minute build (guru
# option 2, #core:#208). On PR builds it runs only when the diff touches a
# voice or CI file; on main it always runs. This test proves the gate the
# build step consults: the paths list lives in ONE file (strict-voice-paths.txt
# beside this test), and every uncertain situation defaults to RUNNING — a
# skipped plan must only ever be a proven-unrelated change, never an accident.
set -u
SCRIPT="$(cd "$(dirname "$0")/../commands" && pwd)/auris-build-and-test.sh"
LIBDIR="$(cd "$(dirname "$0")" && pwd)"
PATHS_FILE="$LIBDIR/strict-voice-paths.txt"
PASS=0; FAIL=0
report() { if [ "$1" -eq 0 ]; then echo "PASS  $2"; PASS=$((PASS+1)); else echo "FAIL  $2"; FAIL=$((FAIL+1)); fi; }

# The gate, verbatim: name-anchored extraction, same convention as the grants
# self-test (ends at the first column-0 "}").
extract_fn() {
  awk -v fn="$1" 'index($0, fn "() {") == 1 {f=1} f{print} f && index($0, "}") == 1 {exit}' "$SCRIPT"
}

# Run the gate in a fresh bash: assemble the extracted function plus one call
# (paths file and branch as quoted arguments), changed files on stdin; the
# exit status is the verdict (0 = run the plan).
gate() {
  local branch="$1" changed="$2" dir rc
  dir=$(mktemp -d)
  {
    extract_fn strict_voice_plan_should_run
    printf 'strict_voice_plan_should_run %q %q\n' "$PATHS_FILE" "$branch"
  } > "$dir/gate.sh"
  bash "$dir/gate.sh" <<< "$changed"
  rc=$?
  rm -rf "$dir"
  return $rc
}

# --- the gate decides ---

out=$(gate main "podcasts/Utilities/Foo.swift")
report $? "main always runs the plan (got: $out)"

out=$(gate feature/p1 "")
report $? "an unresolvable or empty diff runs the plan — the safe default (got: $out)"

out=$(gate feature/p1 "podcasts/Utilities/Foo.swift
Modules/Sources/PocketCastsServer/Public/ServerSettings.swift")
rc=$?
[ $rc -eq 1 ] && [ -z "$out" ]
report $? "an unrelated diff skips the plan — silently, the skip line is the run log's (got exit $rc, out: $out)"

out=$(gate feature/p1 "podcasts/VoiceControl/Sinks/CloudRouteSink.swift")
report $? "a VoiceControl source change runs the plan (got: $out)"

out=$(gate feature/p1 "PocketCastsTests/VoiceControlTests/Feedback/AudioFeedbackRendererTests.swift")
report $? "a VoiceControlTests change runs the plan (got: $out)"

out=$(gate feature/p1 "PocketCastsTests/VoiceControlIntegrationTests/InterruptionHandlingTests.swift")
report $? "a VoiceControlIntegrationTests change runs the plan (got: $out)"

out=$(gate feature/p1 "PocketCastsTests/VoiceResolveStarvationStrict.xctestplan/contents.xcshareddata/IDEScheme.xcscheme")
report $? "a change to the strict plan itself runs the plan (got: $out)"

out=$(gate feature/p1 ".buildkite/commands/auris-build-and-test.sh")
report $? "a CI change runs the plan (got: $out)"

out=$(gate feature/p1 "podcasts/NotVoiceControl/X.swift")
rc=$?
[ $rc -ne 0 ]
report $? "a similar-looking but non-voice path skips (got exit $rc)"

# --- every uncertain situation defaults to running ---

out=$(gate feature/p1 "podcasts/VoiceControl/Sinks/CloudRouteSink.swift" ; )
PF_BACKUP="$PATHS_FILE"; mv "$PATHS_FILE" "$PATHS_FILE.hidden" 2>/dev/null
out=$(gate feature/p1 "podcasts/VoiceControl/Sinks/CloudRouteSink.swift")
rc=$?
mv "$PATHS_FILE.hidden" "$PATHS_FILE" 2>/dev/null
[ $rc -eq 0 ]
report $? "a missing paths file runs the plan — never a silent skip (got exit $rc)"

cat > "$PATHS_FILE.allcomments" <<'EOF'
# nothing but comments
EOF
cp "$PATHS_FILE" "$PATHS_FILE.real"; mv "$PATHS_FILE.allcomments" "$PATHS_FILE"
out=$(gate feature/p1 "podcasts/VoiceControl/Sinks/CloudRouteSink.swift")
rc=$?
mv "$PATHS_FILE.real" "$PATHS_FILE"
[ $rc -eq 0 ]
report $? "an all-comments paths file runs the plan — never a silent skip (got exit $rc)"

# --- the list is the one place, and it is not empty ---

[ -s "$PATHS_FILE" ]
report $? "strict-voice-paths.txt exists and is non-empty"

# The file stores regexes (anchored with ^), so the guard greps for the path
# text inside the regex line, not for an anchored match.
grep -q 'podcasts/VoiceControl/' "$PATHS_FILE" \
  && grep -q 'PocketCastsTests/VoiceControlTests/' "$PATHS_FILE" \
  && grep -q 'PocketCastsTests/VoiceControlIntegrationTests/' "$PATHS_FILE" \
  && grep -q 'VoiceResolveStarvationStrict\\.xctestplan' "$PATHS_FILE" \
  && grep -q '\.buildkite/' "$PATHS_FILE"
report $? "the list covers the voice dirs, the strict plan, and CI files"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
