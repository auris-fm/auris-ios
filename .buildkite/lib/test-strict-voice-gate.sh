#!/bin/bash
# The strict voice-resolution plan costs ~6 of the 31-minute build. On PR
# builds it runs only when the diff touches a voice or CI file; on main it
# always runs. This test proves the gate the
# build step consults: the paths list lives in ONE file (strict-voice-paths.txt
# beside this test), and every uncertain situation defaults to RUNNING — a
# skipped plan must only ever be a proven-unrelated change, never an accident.
set -u
SCRIPT="$(cd "$(dirname "$0")/../commands" && pwd)/auris-build-and-test.sh"
LIBDIR="$(cd "$(dirname "$0")" && pwd)"
PATHS_FILE="$LIBDIR/strict-voice-paths.txt"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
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
gate_at() {
  local paths_file="$1" branch="$2" changed="$3" dir rc
  dir=$(mktemp -d)
  {
    extract_fn strict_voice_plan_should_run
    printf 'strict_voice_plan_should_run %q %q\n' "$paths_file" "$branch"
  } > "$dir/gate.sh"
  bash "$dir/gate.sh" <<< "$changed"
  rc=$?
  rm -rf "$dir"
  return $rc
}

gate() {
  gate_at "$PATHS_FILE" "$1" "$2"
}

# --- the gate decides ---

out=$(gate main "podcasts/Utilities/Foo.swift")
report $? "main always runs the plan (got: $out)"

# The call site pipes into the gate under `set -euo pipefail`. A gate that
# returned on main before draining stdin lets the writer take SIGPIPE (141)
# once the pipe buffer fills, and pipefail turns the whole pipeline non-zero —
# skipping the plan on main. The diff must be bigger than a pipe buffer to
# show it at all.
dir=$(mktemp -d)
extract_fn strict_voice_plan_should_run > "$dir/gate.sh"
printf 'strict_voice_plan_should_run %q %q\n' "$PATHS_FILE" main >> "$dir/gate.sh"
big=$(awk 'BEGIN{s=""; for(i=0;i<20000;i++) s=s "podcasts/Utilities/Foo.swift\n"; print s}')
( set -euo pipefail; printf '%s\n' "$big" | bash "$dir/gate.sh" )
rc=$?
rm -rf "$dir"
[ $rc -eq 0 ]
report $? "a piped main build is not skipped by SIGPIPE under pipefail (got exit $rc)"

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

out=$(gate feature/p1 "podcasts.xcodeproj/project.pbxproj")
report $? "a project-file change runs the plan (got: $out)"

out=$(gate feature/p1 "podcasts.xcodeproj/xcshareddata/xcschemes/pocketcasts.xcscheme")
report $? "a scheme change runs the plan (got: $out)"

out=$(gate feature/p1 "Modules/Package.resolved")
report $? "a package-pin change runs the plan (got: $out)"

out=$(gate feature/p1 "Modules/Package.swift.bak")
rc=$?
[ $rc -eq 1 ]
report $? "a lookalike the \$ anchor excludes skips (got exit $rc)"

out=$(gate feature/p1 "podcasts/NotVoiceControl/X.swift")
rc=$?
[ $rc -ne 0 ]
report $? "a similar-looking but non-voice path skips (got exit $rc)"

# --- every uncertain situation defaults to running ---
# These point the gate at TEMP copies: the tracked strict-voice-paths.txt is
# never moved or rewritten, so a killed run cannot leave the checkout damaged.

out=$(gate_at "$TMP_DIR/does-not-exist.txt" feature/p1 "podcasts/VoiceControl/Sinks/CloudRouteSink.swift")
rc=$?
[ $rc -eq 0 ]
report $? "a missing paths file runs the plan — never a silent skip (got exit $rc)"

printf '# nothing but comments\n' > "$TMP_DIR/allcomments.txt"
out=$(gate_at "$TMP_DIR/allcomments.txt" feature/p1 "podcasts/VoiceControl/Sinks/CloudRouteSink.swift")
rc=$?
[ $rc -eq 0 ]
report $? "an all-comments paths file runs the plan — never a silent skip (got exit $rc)"

printf '^podcasts/VoiceControl/\n(^unbalanced\n' > "$TMP_DIR/broken-regex.txt"
# A file NO pattern matches: a grep that matched before hitting the broken
# regex would exit 0 and pass this case for the wrong reason. Only the grep
# error itself can make this run.
out=$(gate_at "$TMP_DIR/broken-regex.txt" feature/p1 "README.md")
rc=$?
[ $rc -eq 0 ]
report $? "a broken regex in the paths file runs the plan — grep's error is not a skip (got exit $rc)"

# --- the list is the one place, and it is not empty ---

[ -s "$PATHS_FILE" ]
report $? "strict-voice-paths.txt exists and is non-empty"

# The file stores regexes (anchored with ^), so the guard greps for the path
# text inside the regex line, not for an anchored match.
grep -q 'podcasts/VoiceControl/' "$PATHS_FILE" \
  && grep -q 'PocketCastsTests/VoiceControlTests/' "$PATHS_FILE" \
  && grep -q 'PocketCastsTests/VoiceControlIntegrationTests/' "$PATHS_FILE" \
  && grep -q 'VoiceResolveStarvationStrict\\.xctestplan' "$PATHS_FILE" \
  && grep -q '\.buildkite/' "$PATHS_FILE" \
  && grep -qF 'podcasts\.xcodeproj/' "$PATHS_FILE" \
  && grep -qF 'Modules/Package\.(swift|resolved)$' "$PATHS_FILE"
report $? "the list covers the voice dirs, the strict plan, the CI files, and the project and package pins"

# --- the changed-files computation, against a throwaway git repo ---
# The gate is only as good as the diff it decides on: renames out of a watched
# directory must list the OLD path (--no-renames), the comparison must be
# committed work against the merge-base (HEAD, not the working tree), and a
# failure yields an empty list — which the gate reads as "run".

repo="$TMP_DIR/repo"
mkdir -p "$repo/podcasts/VoiceControl/Sinks" "$repo/podcasts/Utilities"
git -C "$repo" init -q
git -C "$repo" config user.email t@t && git -C "$repo" config user.name t
git -C "$repo" config commit.gpgsign false
echo v > "$repo/podcasts/VoiceControl/Sinks/CloudRouteSink.swift"
git -C "$repo" add -A
git -C "$repo" commit -q -m root   # the voice file exists on main, like the real one
# The build always has origin/main; the throwaway repo needs the same anchor.
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" checkout -q -b feature

changed_of() {
  {
    extract_fn strict_voice_changed_files
    echo 'cd "$REPO"'
    echo 'strict_voice_changed_files'
  } > "$TMP_DIR/changed.sh"
  REPO="$repo" bash "$TMP_DIR/changed.sh"
}

# unrelated commit: the diff is non-empty, none of it watched -> skip
echo x > "$repo/podcasts/Utilities/Foo.swift"
git -C "$repo" add -A && git -C "$repo" commit -qm unrelated
changed="$(changed_of)"
[ -n "$changed" ] && ! printf '%s\n' "$changed" | grep -Eq -f <(grep -vE '^[[:space:]]*(#|$)' "$PATHS_FILE")
report $? "an unrelated commit's diff lists no watched path (got: $changed)"

# voice commit: the watched path is listed -> run
echo y > "$repo/podcasts/VoiceControl/Sinks/CloudRouteSink.swift"
git -C "$repo" add -A && git -C "$repo" commit -qm voice
changed="$(changed_of)"
printf '%s\n' "$changed" | grep -q '^podcasts/VoiceControl/Sinks/CloudRouteSink.swift'
report $? "a voice commit lists the watched path (got: $changed)"

# moved-and-edited out of a watched directory: content changed, so git does
# not see a rename — both paths are listed by any diff -> run
mkdir -p "$repo/podcasts/Other"
git -C "$repo" mv podcasts/VoiceControl/Sinks/CloudRouteSink.swift podcasts/Other/Moved.swift
git -C "$repo" commit -qm move
echo edited > "$repo/podcasts/Other/Moved.swift"
git -C "$repo" add -A && git -C "$repo" commit -qm edit
changed="$(changed_of)"
printf '%s\n' "$changed" | grep -q '^podcasts/VoiceControl/Sinks/CloudRouteSink.swift' \
  && printf '%s\n' "$changed" | grep -q '^podcasts/Other/Moved.swift'
report $? "a moved-and-edited voice file lists both paths — the old one still runs the plan (got: $changed)"

# not compared against the working tree: an uncommitted edit adds nothing
changed_before="$(changed_of)"
echo z > "$repo/podcasts/Other/Moved.swift"
changed_after="$(changed_of)"
[ "$changed_before" = "$changed_after" ]
report $? "the diff is committed work (HEAD), not the working tree"

# PURE rename: a fresh branch off the root commit moves the voice file with
# its content untouched. Only rename detection can collapse this to the new
# path — so without --no-renames this case FAILS, which is the point.
git -C "$repo" reset -q --hard          # drop the uncommitted edit above
git -C "$repo" checkout -q -B pure-rename "$(git -C "$repo" rev-list --max-parents=0 HEAD)"
mkdir -p "$repo/podcasts/Other"         # the root branch has no Other/ yet
git -C "$repo" mv podcasts/VoiceControl/Sinks/CloudRouteSink.swift podcasts/Other/Moved.swift
git -C "$repo" commit -qm "pure rename out of the watched dir"
changed="$(changed_of)"
printf '%s\n' "$changed" | grep -q '^podcasts/VoiceControl/Sinks/CloudRouteSink.swift' \
  && printf '%s\n' "$changed" | grep -q '^podcasts/Other/Moved.swift'
report $? "a PURE rename out of a watched dir lists BOTH paths (got: $changed)"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
