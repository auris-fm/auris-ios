#!/bin/bash
# Self-test for .buildkite/commands/auris-beta-upload.sh and the pipeline
# wiring. Runs without credentials or fastlane: each preflight case
# satisfies every other condition (a stub fastlane, the repo layout
# recreated) so the assertion lands on the one thing being tested, and
# the message itself is asserted. Also asserts the pipeline gates the
# upload step on a green build-and-test and a main branch.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../.."
CMD="$ROOT/.buildkite/commands/auris-beta-upload.sh"
# The beta-upload step lives in the steps file the upload command ships, not
# in auris-pipeline.yml (one upload step since the main-suite-skip change).
PIPE="$ROOT/.buildkite/auris-steps.yml"

fail() { echo "FAIL: $*" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# A stub fastlane: present on PATH, does nothing. A stub `security` too: the
# early --check cases have no keychain of their own, and the keychain guard
# must not depend on the runner's real default. Same contract as the $TMP/up
# stub in make_upload_repo.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/fastlane"
cat > "$TMP/bin/security" <<'SEC'
#!/bin/sh
LOGIN="$HOME/Library/Keychains/login.keychain-db"
if [ "$1$2" = "default-keychain-s" ]; then
  [ -n "${FAKE_SET_FAILS:-}" ] && exit 1
  printf '%s\n' "$3" > "$FAKE_DEFAULT_FILE"; exit 0
fi
if [ "$1" = "default-keychain" ]; then
  # The real command prints the path indented and quoted; emit that shape so
  # the script's extraction is exercised against it.
  if [ -n "${FAKE_DEFAULT_FILE:-}" ] && [ -s "$FAKE_DEFAULT_FILE" ]; then printf '    "%s"\n' "$(cat "$FAKE_DEFAULT_FILE")"; else printf '    "%s"\n' "$LOGIN"; fi
  exit 0
fi
if [ "$1" = "delete-keychain" ]; then
  rm -f "$2" "$2-db"; exit 0
fi
exit 0
SEC
chmod +x "$TMP/bin/fastlane" "$TMP/bin/security"

# Every preflight fixture must genuinely be ON MAIN, or the provenance refusal
# fires first and the case stops testing the condition it names. This makes a
# real repo with a real origin at the given path and leaves HEAD on main.
make_on_main_repo() { # $1 = repo dir
  local d="$1"
  rm -rf "$d" "$d.origin.git"
  git init --quiet --bare "$d.origin.git"
  git init --quiet "$d"
  (
    cd "$d"
    git config user.email t@t; git config user.name t
    git config commit.gpgsign false
    mkdir -p .buildkite/commands .buildkite/lib config
    cp "$CMD" .buildkite/commands/
    cp "$ROOT/.buildkite/lib/release-artifact-check.sh" "$ROOT/.buildkite/lib/write-faithful-archive.sh" .buildkite/lib/
    cp "$ROOT/config/PocketCasts.base.xcconfig" config/
    git add -A >/dev/null 2>&1
    git commit --quiet -m base
    git branch -M main
    git remote add origin "$d.origin.git"
    git push --quiet origin main
  ) >/dev/null 2>&1
}

run_case() { # $1 = expected message; $2.. = env assignments applied over the base set
  local expected="$1"; shift
  make_on_main_repo "$TMP/repo"
  mkdir -p "$TMP/repo/ThirdParty/llama-cpp-build/ios-device/lfm"
  local out
  out=$(env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" APP_STORE_CONNECT_API_KEY_KEY_ID=k APP_STORE_CONNECT_API_KEY_ISSUER_ID=i APP_STORE_CONNECT_API_KEY_KEY=secret "$@" bash -c "cd '$TMP/repo/.buildkite/commands' && ./auris-beta-upload.sh --check" 2>&1)
  if [[ "$out" == *"$expected"* ]]; then
    echo "ok: preflight reports '$expected'"
  else
    fail "preflight did not report '$expected' (got: $out)"
  fi
}

run_case "missing env: APP_STORE_CONNECT_API_KEY_KEY_ID" APP_STORE_CONNECT_API_KEY_KEY_ID=
run_case "missing env: APP_STORE_CONNECT_API_KEY_ISSUER_ID" APP_STORE_CONNECT_API_KEY_ISSUER_ID=
run_case "missing env: APP_STORE_CONNECT_API_KEY_KEY" APP_STORE_CONNECT_API_KEY_KEY=

# The llama check, with the env satisfied: point the script's cd at a
# layout whose ThirdParty is empty.
make_on_main_repo "$TMP/repo"
mkdir -p "$TMP/repo/ThirdParty"
out=$(env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" APP_STORE_CONNECT_API_KEY_KEY_ID=k APP_STORE_CONNECT_API_KEY_ISSUER_ID=i APP_STORE_CONNECT_API_KEY_KEY=secret bash -c "cd '$TMP/repo/.buildkite/commands' && ./auris-beta-upload.sh --check" 2>&1)
if [[ "$out" == *"device llama build missing"* ]]; then
  echo "ok: preflight reports 'device llama build missing'"
else
  fail "preflight did not report 'device llama build missing' (got: $out)"
fi

# Happy path passes when everything is in place.
make_on_main_repo "$TMP/repo"
mkdir -p "$TMP/repo/ThirdParty/llama-cpp-build/ios-device/lfm"
if env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" APP_STORE_CONNECT_API_KEY_KEY_ID=k APP_STORE_CONNECT_API_KEY_ISSUER_ID=i APP_STORE_CONNECT_API_KEY_KEY=secret bash -c "cd '$TMP/repo/.buildkite/commands' && ./auris-beta-upload.sh --check" >/dev/null 2>&1; then
  echo "ok: preflight passes with everything in place"
else
  fail "preflight failed with all conditions satisfied"
fi

# ---------------------------------------------------------------------------
# Provenance: a branch NAME is a label, not proof of where a commit came from,
# and this repo is public. The step must refuse a checkout that is not on main
# BEFORE it reads the App Store Connect key. Each case builds a REAL git repo
# with a real `origin`, so the assertion is about ancestry rather than a string.
# ---------------------------------------------------------------------------
provenance_case() { # $1 = on-main|off-main ; $2 = expect-pass|expect-refuse
  local mode="$1" expect="$2"
  rm -rf "$TMP/prov" "$TMP/origin.git"
  git init --quiet --bare "$TMP/origin.git"
  git init --quiet "$TMP/prov"
  (
    cd "$TMP/prov"
    git config user.email t@t; git config user.name t
    git config commit.gpgsign false
    mkdir -p .buildkite/commands .buildkite/lib config ThirdParty/llama-cpp-build/ios-device/lfm
    cp "$CMD" .buildkite/commands/
    cp "$ROOT/.buildkite/lib/release-artifact-check.sh" "$ROOT/.buildkite/lib/write-faithful-archive.sh" .buildkite/lib/
    cp "$ROOT/config/PocketCasts.base.xcconfig" config/
    git add -A >/dev/null 2>&1
    git commit --quiet -m base
    git branch -M main
    git remote add origin "$TMP/origin.git"
    git push --quiet origin main
    if [[ "$mode" == off-main ]]; then
      # A commit that exists in the checkout but was never on main. This is the
      # shape a pull-request build has, whatever its branch happens to be called.
      git checkout --quiet -b main   # SAME LABEL, different history
      echo unreviewed > extra.txt
      git add -A >/dev/null 2>&1
      git commit --quiet -m "not on main"
    fi
  ) >/dev/null 2>&1
  local out rc
  out=$(env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" \
        APP_STORE_CONNECT_API_KEY_KEY_ID=k APP_STORE_CONNECT_API_KEY_ISSUER_ID=i \
        APP_STORE_CONNECT_API_KEY_KEY=secret BUILDKITE_BRANCH=main \
        bash -c "cd '$TMP/prov/.buildkite/commands' && ./auris-beta-upload.sh --check" 2>&1) && rc=0 || rc=$?
  if [[ "$expect" == expect-refuse ]]; then
    if [[ "$rc" -ne 0 && "$out" == *"not on main"* ]]; then
      echo "ok: a checkout that is not on main is refused before the key is read"
    else
      fail "an off-main checkout was NOT refused (rc=$rc, got: $out)"
    fi
  else
    if [[ "$rc" -eq 0 ]]; then
      echo "ok: a checkout genuinely on main passes the provenance check"
    else
      fail "an on-main checkout was refused (rc=$rc, got: $out)"
    fi
  fi
}

# A remote that cannot be reached must REFUSE, not pass: "could not verify" is
# not "verified". Same repo shape, origin pointed at a path that does not exist.
provenance_unreachable() {
  make_on_main_repo "$TMP/prov"
  ( cd "$TMP/prov" && git remote set-url origin "$TMP/does-not-exist.git" ) >/dev/null 2>&1
  # The retry path pauses between attempts; stub the pause so a refusal costs
  # no wall clock (the pattern itself is asserted in the stub-git cases).
  printf '#!/bin/sh\necho "$*" >> "%s/unreach_sleep_calls"\n' "$TMP" > "$TMP/bin/sleep"
  chmod +x "$TMP/bin/sleep"
  local out rc
  out=$(env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" \
        APP_STORE_CONNECT_API_KEY_KEY_ID=k APP_STORE_CONNECT_API_KEY_ISSUER_ID=i \
        APP_STORE_CONNECT_API_KEY_KEY=secret BUILDKITE_BRANCH=main \
        bash -c "cd '$TMP/prov/.buildkite/commands' && ./auris-beta-upload.sh --check" 2>&1) && rc=0 || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"cannot fetch origin/main"* ]]; then
    echo "ok: an unreachable origin refuses rather than assuming provenance"
  else
    fail "an unverifiable checkout was NOT refused (rc=$rc, got: $out)"
  fi
  [[ "$(cat "$TMP/unreach_sleep_calls")" == "5
5" ]] || fail "unreachable-origin retry paused the wrong number of times"
  rm -f "$TMP/bin/sleep" "$TMP/unreach_sleep_calls"
}

provenance_case off-main expect-refuse
provenance_case on-main  expect-pass
provenance_unreachable
echo "3/3 provenance cases passed (counted separately from the gate/env tally below)"

# ---------------------------------------------------------------------------
# The upload gate. Archiving and signing happen on every main run; uploading
# is a separate, deliberate act. Each case below runs the REAL script (not
# --check) against a stub `bundle` that records which lanes were invoked, so
# the assertion is about what the step actually does.
# ---------------------------------------------------------------------------
cases=0
report() { echo "ok: $*"; cases=$((cases + 1)); }

# A repo whose `bundle` records its arguments instead of running fastlane.
make_upload_repo() {
  # ON MAIN, like a real upload job: otherwise the provenance refusal fires
  # first and every gate case below would pass for the wrong reason.
  make_on_main_repo "$TMP/up"
  mkdir -p "$TMP/up/ThirdParty/llama-cpp-build/ios-device/lfm" "$TMP/up/bin" "$TMP/up/podcasts/Credentials" "$TMP/up/config"
  cp "$ROOT/.ruby-version" "$ROOT/.xcode-version" "$TMP/up/"
  cp "$ROOT/config/PocketCasts.base.xcconfig" "$TMP/up/config/"
  mkdir -p "$TMP/up/fastlane/lib"
  cp "$ROOT/fastlane/Fastfile" "$TMP/up/fastlane/Fastfile"
  cp "$ROOT/fastlane/lib/helpers.rb" "$TMP/up/fastlane/lib/helpers.rb"
  cp "$ROOT/podcasts/Credentials/ApiCredentials.tpl" "$TMP/up/podcasts/Credentials/ApiCredentials.tpl"
  sed 's/%{[^}]*}/real-value/g' "$ROOT/podcasts/Credentials/ApiCredentials.tpl" > "$TMP/up/podcasts/Credentials/LocalApiCredentials.swift"
  # The stub also records the secrets-dir env the script derived, so a case can
  # assert the run resolved the same directory the preflight vetted.
  # The archive lane writes a faithful xcarchive: the release gate the step runs
  # checks it for real, exactly as on a production run.
  cat > "$TMP/up/bin/bundle" <<'BUNDLE'
#!/bin/sh
UPTMP=__UPTMP__
echo "$@" >> "$UPTMP/lanes.txt"
echo "${BETA_SECRETS_DIR:-unset}" > "$UPTMP/secrets_dir.txt"
echo "${BUNDLE_APP_CONFIG:-unset}" > "$UPTMP/bundle_app_config.txt"
echo "${BUNDLE_PATH:-unset}" > "$UPTMP/bundle_path.txt"
case " $* " in
  *" auris_beta_build "*)
    bash "$UPTMP/.buildkite/lib/write-faithful-archive.sh" "$UPTMP/artifacts" "${FAKE_APP_GROUP:-}"
    ;;
esac
exit 0
BUNDLE
  sed -i '' "s|__UPTMP__|$TMP/up|" "$TMP/up/bin/bundle"

  # A stub `security`: the default keychain it reports lives in
  # $FAKE_DEFAULT_FILE (a sensible login default when unset), and
  # `security default-keychain -s` rewrites that file, so a case can observe
  # the step restoring the default and can change the default mid-run.
  cat > "$TMP/up/bin/security" <<'SEC'
#!/bin/sh
LOGIN="$HOME/Library/Keychains/login.keychain-db"
if [ "$1$2" = "default-keychain-s" ]; then
  [ -n "${FAKE_SET_FAILS:-}" ] && exit 1
  printf '%s\n' "$3" > "$FAKE_DEFAULT_FILE"; exit 0
fi
if [ "$1" = "default-keychain" ]; then
  # The real command prints the path indented and quoted; emit that shape so
  # the script's extraction is exercised against it.
  if [ -n "${FAKE_DEFAULT_FILE:-}" ] && [ -s "$FAKE_DEFAULT_FILE" ]; then printf '    "%s"\n' "$(cat "$FAKE_DEFAULT_FILE")"; else printf '    "%s"\n' "$LOGIN"; fi
  exit 0
fi
if [ "$1" = "delete-keychain" ]; then
  rm -f "$2" "$2-db"; exit 0
fi
exit 0
SEC
  printf '#!/bin/sh\nif [ "$1" = "-version" ]; then echo "Xcode %s"; exit 0; fi\nexit 0\n' "$(sed -E 's/^~> ?//' "$ROOT/.xcode-version")" > "$TMP/up/bin/xcodebuild"
  printf '#!/bin/sh\necho "ruby %s"\n' "$(cat "$ROOT/.ruby-version")" > "$TMP/up/bin/ruby"
  chmod +x "$TMP/up/bin/"*
}

run_upload() { # $1.. = extra env assignments; echoes output, sets $status
  out=$(env -i PATH="$TMP/up/bin:/usr/bin:/bin" HOME="$TMP" \
    BUILDKITE_BUILD_NUMBER=4242 \
    APP_STORE_CONNECT_API_KEY_KEY_ID=k \
    APP_STORE_CONNECT_API_KEY_ISSUER_ID=i \
    APP_STORE_CONNECT_API_KEY_KEY=secret \
    "$@" bash -c "cd '$TMP/up/.buildkite/commands' && ./auris-beta-upload.sh" 2>&1)
  status=$?
}

lanes_run() { cat "$TMP/up/lanes.txt" 2>/dev/null || true; }

# 1. A plain run archives and uploads: every green main build reaches
#    TestFlight, with no flag to forget. Both lanes run, in order, with the
#    build number.
make_upload_repo
rm -f "$TMP/up/lanes.txt"
run_upload
[[ "$status" == 0 ]] || fail "plain run failed (got: $out)"
[[ "$(lanes_run)" == *"auris_beta_build build_number:4242"* ]] || fail "archive missing build number (lanes: $(lanes_run))"
[[ "$(lanes_run)" == *"auris_beta_upload"* ]] || fail "plain run did not upload (lanes: $(lanes_run))"
report "a plain run archives then uploads; no flag gates the upload"

# The gate must STOP a bad bundle before anything is uploaded: the step exits
# non-zero, names the gate's finding, and the upload lane never runs.
make_upload_repo
rm -f "$TMP/up/lanes.txt"
run_upload FAKE_APP_GROUP=group.fm.auris.debug
[[ "$status" != 0 ]] || fail "a bad app group in the archive was NOT rejected (got: $out)"
[[ "$out" == *"release artifact check FAILED"* ]] || fail "the step stopped for another reason than the gate (got: $out)"
[[ "$(lanes_run)" == *"auris_beta_build"* ]] || fail "the bad bundle was never archived (lanes: $(lanes_run))"
[[ "$(lanes_run)" != *"auris_beta_upload"* ]] || fail "the upload lane ran despite the rejected archive (lanes: $(lanes_run))"
report "a bad bundle stops the run before upload"

# 2. A missing key: fail closed BEFORE archiving. An upload that cannot
#    authenticate must not burn a device archive first.
make_upload_repo
run_upload APP_STORE_CONNECT_API_KEY_KEY=
[[ "$status" != 0 ]] || fail "run with no key succeeded"
[[ "$out" == *"missing env: APP_STORE_CONNECT_API_KEY_KEY"* ]] || fail "no key error not reported (got: $out)"
[[ "$(lanes_run)" != *"auris_beta_build"* ]] || fail "archived despite a missing key (lanes: $(lanes_run))"
report "a missing key fails closed before archiving"

# 9. The Release secrets directory, resolved the way the build resolves it:
#    the script derives it from the base xcconfig's SECRETS_DIR line against
#    THIS run's HOME — Release has no override (Debug's secrets-debug never
#    reaches this script) — and the preflight shape-checks the JSON at exactly
#    that path (no local Swift credentials here, so the JSON route is the one
#    exercised). A temporary HOME proves the chain follows $(HOME), not a
#    hard-coded path.
make_upload_repo
rm "$TMP/up/podcasts/Credentials/LocalApiCredentials.swift"
mkdir -p "$TMP/auris-home/.configure/pocketcasts-ios/secrets"
python3 - "$TMP/auris-home/.configure/pocketcasts-ios/secrets/pocket_casts_credentials.json" "$ROOT/podcasts/Credentials/ApiCredentials.tpl" <<'PYJSON'
import json, re, sys
keys = sorted(re.findall(r'%\{([A-Za-z0-9_]+)\}', open(sys.argv[2]).read()))
json.dump({k: 'real-value' for k in keys}, open(sys.argv[1], 'w'))
PYJSON
echo '{"fake": "plist"}' > "$TMP/auris-home/.configure/pocketcasts-ios/secrets/GoogleService-Info.plist"
rm -f "$TMP/up/lanes.txt"
out=$(env -i PATH="$TMP/up/bin:/usr/bin:/bin" HOME="$TMP/auris-home" \
  BUILDKITE_BUILD_NUMBER=4242 \
  APP_STORE_CONNECT_API_KEY_KEY_ID=k \
  APP_STORE_CONNECT_API_KEY_ISSUER_ID=i \
  APP_STORE_CONNECT_API_KEY_KEY=secret \
  bash -c "cd '$TMP/up/.buildkite/commands' && ./auris-beta-upload.sh" 2>&1)
status=$?
[[ "$status" == 0 ]] || fail "run with a custom HOME failed (got: $out)"
[[ "$(lanes_run)" == *"auris_beta_build"* ]] || fail "archive did not run (lanes: $(lanes_run))"
[[ "$(cat "$TMP/up/secrets_dir.txt")" == "$TMP/auris-home/.configure/pocketcasts-ios/secrets" ]] || fail "the run did not resolve the secrets dir from the xcconfig against HOME (got: $(cat "$TMP/up/secrets_dir.txt"))"
report "the preflight and the archive read the same secrets dir, resolved from the xcconfig against HOME"

# 10. The same resolution is what the preflight refuses on: with the resolved
#     directory EMPTY (no JSON, no local credentials) the refusal must name
#     THAT path — a preflight reading a different file than the build is how
#     the beta would break at archive time instead.
make_upload_repo
rm "$TMP/up/podcasts/Credentials/LocalApiCredentials.swift"
mkdir -p "$TMP/empty-home/.configure/pocketcasts-ios/secrets"
out=$(env -i PATH="$TMP/up/bin:/usr/bin:/bin" HOME="$TMP/empty-home" \
  BUILDKITE_BUILD_NUMBER=4242 \
  APP_STORE_CONNECT_API_KEY_KEY_ID=k \
  APP_STORE_CONNECT_API_KEY_ISSUER_ID=i \
  APP_STORE_CONNECT_API_KEY_KEY=secret \
  bash -c "cd '$TMP/up/.buildkite/commands' && ./auris-beta-upload.sh" 2>&1)
status=$?
[[ "$status" != 0 ]] || fail "a run with an empty secrets dir succeeded"
[[ "$out" == *"$TMP/empty-home/.configure/pocketcasts-ios/secrets/pocket_casts_credentials.json"* ]] || fail "the refusal did not name the secrets dir the build reads (got: $out)"
[[ "$(lanes_run)" != *"auris_beta_build"* ]] || fail "archived despite unvettable credentials (lanes: $(lanes_run))"
report "the preflight refuses at the same path the archive would read"

# 10b. A SECRETS_DIR line the script cannot parse stops the run with a message
#      naming the xcconfig, instead of quietly resolving against bare $HOME.
make_upload_repo
sed -i '' 's|^SECRETS_DIR = .*|SECRETS_DIR = something-else|' "$TMP/up/config/PocketCasts.base.xcconfig"
run_upload
[[ "$status" != 0 ]] || fail "an unparseable SECRETS_DIR line succeeded"
[[ "$out" == *"SECRETS_DIR in config/PocketCasts.base.xcconfig"* ]] || fail "the unparseable-line refusal did not name the xcconfig (got: $out)"
[[ "$(lanes_run)" != *"auris_beta_build"* ]] || fail "archived despite an unparseable secrets line (lanes: $(lanes_run))"
report "an unparseable SECRETS_DIR line stops the run and names the xcconfig"

# ---------------------------------------------------------------------------
# Environment parity with the sibling build-and-test step. Each case removes
# ONE thing the archive needs and asserts the step supplies it, so a fresh
# checkout cannot go red on an input the other step creates for itself.
# ---------------------------------------------------------------------------

# A repo with a stub toolchain that records what ran, plus the real support
# files the script reads (.ruby-version, .xcode-version, Makefile, template).
make_env_repo() {
  # ON MAIN, so these cases test the environment rather than provenance.
  make_on_main_repo "$TMP/env"
  mkdir -p "$TMP/env/bin" "$TMP/env/podcasts/Credentials" "$TMP/env/config"
  cp "$ROOT/.ruby-version" "$ROOT/.xcode-version" "$TMP/env/"
  cp "$ROOT/config/PocketCasts.base.xcconfig" "$TMP/env/config/"
  cp "$ROOT/podcasts/Credentials/ApiCredentials.tpl" "$TMP/env/podcasts/Credentials/"
  sed 's/%{[^}]*}/real-value/g' "$ROOT/podcasts/Credentials/ApiCredentials.tpl" > "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
  # A faithful xcarchive, because the step now runs the release gate on the
  # archive before upload: these environment cases must pass it for real.
  bash "$ROOT/.buildkite/lib/write-faithful-archive.sh" "$TMP/env/artifacts"
  # bundle: records the invocation, and `bundle check` reports missing gems.
  cat > "$TMP/env/bin/bundle" <<STUB
#!/bin/sh
echo "bundle \$@ BUNDLE_PATH=\$BUNDLE_PATH BUNDLE_APP_CONFIG=\${BUNDLE_APP_CONFIG:-unset}" >> "$TMP/env/calls.txt"
echo "\${LC_ALL:-\${LANG:-unset}}" > "$TMP/env/locale.txt"
if [ "\$1" = "check" ]; then exit \${BUNDLE_CHECK_EXIT:-1}; fi
exit 0
STUB
  # make: records the target instead of running the real recipe.
  cat > "$TMP/env/bin/make" <<STUB
#!/bin/sh
echo "make \$@" >> "$TMP/env/calls.txt"
[ "\$1" = "external_contributor" ] && cp "$TMP/env/podcasts/Credentials/ApiCredentials.tpl" "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
exit 0
STUB
  # llama builder: records the call and creates the device slice.
  cat > "$TMP/env/bin/llama-build" <<STUB
#!/bin/sh
echo "llama-build" >> "$TMP/env/calls.txt"
mkdir -p "$TMP/env/ThirdParty/llama-cpp-build/ios-device/lfm"
exit 0
STUB
  # ruby/xcodebuild report the pinned versions unless a case overrides them.
  cat > "$TMP/env/bin/ruby" <<STUB
#!/bin/sh
echo "ruby \${FAKE_RUBY:-$(cat "$ROOT/.ruby-version")}"
STUB
  cat > "$TMP/env/bin/xcodebuild" <<STUB
#!/bin/sh
if [ "\$1" = "-version" ]; then echo "Xcode \${FAKE_XCODE:-$(sed -E 's/^~> ?//' "$ROOT/.xcode-version")}"; exit 0; fi
exit 0
STUB
  chmod +x "$TMP/env/bin/"*
  cp "$TMP/up/bin/security" "$TMP/env/bin/security"
}

run_env() { # $1.. = extra env assignments
  out=$(env -i PATH="$TMP/env/bin:/usr/bin:/bin" HOME="$TMP" \
    BUILDKITE_BUILD_NUMBER=4242 \
    APP_STORE_CONNECT_API_KEY_KEY_ID=k \
    APP_STORE_CONNECT_API_KEY_ISSUER_ID=i \
    APP_STORE_CONNECT_API_KEY_KEY=secret \
    LLAMA_BUILD_SCRIPT="$TMP/env/bin/llama-build" \
    "$@" bash -c "cd '$TMP/env/.buildkite/commands' && ./auris-beta-upload.sh" 2>&1)
  status=$?
}

env_calls() { cat "$TMP/env/calls.txt" 2>/dev/null || true; }

# Writes an internal secrets JSON covering every %{key} the template needs.
# $1 = value for each key (default real-value); $2 = optional key to omit.
write_secrets() {
  mkdir -p "$TMP/.configure/pocketcasts-ios/secrets"
  python3 - "$TMP/.configure/pocketcasts-ios/secrets/pocket_casts_credentials.json" \
    "$TMP/env/podcasts/Credentials/ApiCredentials.tpl" "${1-real-value}" "${2:-}" <<'PYJSON'
import json,re,sys
out,tpl,value,omit=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]
keys=set(re.findall(r'%\{([^}]*)\}', open(tpl).read()))-{'timestamp'}
if omit: keys.discard(omit); open(out+'.missing','w').write(omit)
json.dump({k:value for k in keys}, open(out,'w'))
PYJSON
}

# 7. Gems are checked, not assumed: no vendor/bundle means `bundle install`
#    runs before any fastlane lane. The old preflight demanded a global
#    `fastlane` binary this pipeline never installs.
make_env_repo
run_env BUNDLE_CHECK_EXIT=1
[[ "$status" == 0 ]] || fail "fresh-checkout run failed (got: $out)"
[[ "$(env_calls)" == *"bundle install"* ]] || fail "gems not installed on a fresh checkout (calls: $(env_calls))"
[[ "$out" != *"no fastlane on PATH"* ]] || fail "still demands a global fastlane (got: $out)"
report "installs gems when they are absent; does not require a global fastlane"

# 7b. The check must be about the GEMS, not about a directory that happens to
#     exist: a vendor/bundle left by an older bundle with missing gems must
#     still be repaired. Mutant: `[[ -d vendor/bundle ]] || bundle install`.
make_env_repo
mkdir -p "$TMP/env/vendor/bundle"
run_env BUNDLE_CHECK_EXIT=1
[[ "$(env_calls)" == *"bundle install"* ]] || fail "missing gems not repaired because vendor/bundle exists (calls: $(env_calls))"
report "repairs missing gems even when vendor/bundle already exists"

# 7b. The install is not --quiet: a beta step once lost an hour inside a
#     suppressed `bundle install --quiet` (vendor/bundle is wiped by the
#     clean checkout, so it ran on every build). Without --quiet a slow
#     install is visible in the step log. Mutant: re-adding --quiet.
make_env_repo
run_env
[[ "$(env_calls)" == *"bundle install BUNDLE_PATH"* ]] || fail "install call not recorded with bundle path (calls: $(env_calls))"
[[ "$(env_calls)" != *"--quiet"* ]] || fail "install is still quiet (calls: $(env_calls))"
report "bundle install shows its progress (no --quiet)"

# 7c. The bundle path is persistent on the agent: AURIS_BUNDLE_PATH overrides
#     the repo-local default, so the clean checkout reuses the gems instead of
#     re-fetching them on every build; the default keeps local runs in-repo.
make_env_repo
run_env AURIS_BUNDLE_PATH=/opt/homebrew/var/buildkite-agent/cache/gems
[[ "$(env_calls)" == *"BUNDLE_APP_CONFIG=/opt/homebrew/var/buildkite-agent/cache/gems-config"* ]] || fail "AURIS_BUNDLE_PATH not honoured via BUNDLE_APP_CONFIG (calls: $(env_calls))"
make_env_repo
run_env
[[ "$(env_calls)" == *"BUNDLE_PATH=vendor/bundle"* ]] || fail "default bundle path not repo-local (calls: $(env_calls))"
report "AURIS_BUNDLE_PATH overrides; default stays vendor/bundle"

# 7d. The persistent path WINS over the repo's `.bundle/config`. That file
#     ships a `BUNDLE_PATH: "vendor/bundle"` line, and a repo-local config
#     beats the `BUNDLE_APP_CONFIG`-less env var — so on main the step
#     installed into the checkout and wiped it every build. Red first: with
#     the repo's real `.bundle/config` present and AURIS_BUNDLE_PATH set,
#     REAL `bundle config get path` must resolve to the persistent
#     directory. On main's script (env var only) it still resolves to
#     vendor/bundle and this case fails.
make_upload_repo
mkdir -p "$TMP/up/.bundle"
cp "$ROOT/.bundle/config" "$TMP/up/.bundle/config"
run_upload AURIS_BUNDLE_PATH="$TMP/persist"
[[ "$status" == 0 ]] || fail "run with AURIS_BUNDLE_PATH failed (got: $out)"
[[ "$(cat "$TMP/up/bundle_app_config.txt")" == "$TMP/persist-config" ]] || fail "the step did not point BUNDLE_APP_CONFIG at the persistent config dir (got: $(cat "$TMP/up/bundle_app_config.txt"))"
[[ -f "$TMP/persist-config/config" ]] || fail "the persistent config dir holds no config file"
grep -q "BUNDLE_PATH: \"$TMP/persist\"" "$TMP/persist-config/config" || fail "the persistent config does not set the persistent path"
# Every setting the repo's file carries except BUNDLE_PATH must carry over
# UNCHANGED: CI runs what developers run, not a hand-maintained copy. A new
# or changed line in .bundle/config that fails to carry over fails here.
while IFS= read -r line; do
  [[ "$line" =~ ^BUNDLE_PATH: ]] && continue
  [[ -z "$line" ]] && continue
  grep -Fqx -e "$line" "$TMP/persist-config/config" || fail "the persistent config dropped or altered the repo setting: $line"
done < "$TMP/up/.bundle/config"
# The precedence proof, with real Bundler in the SAME repo and env the step
# produced: the top 'path' value must be the persistent directory, not the
# repo-local vendor/bundle. (The red premise — without BUNDLE_APP_CONFIG the
# repo file wins — is what main's script ships; running this case against
# main fails right here.)
bac="$(cat "$TMP/up/bundle_app_config.txt")"
resolved="$(cd "$TMP/up" && PATH="/opt/homebrew/bin:/usr/bin:/bin" BUNDLE_APP_CONFIG="$bac" HOME="$TMP" bundle config get path 2>/dev/null | sed -n 's/^Set for your local app[^:]*: //p' | head -1 | tr -d '"')"
[[ "$resolved" == "$TMP/persist" ]] || fail "real bundle config path did not resolve to the persistent dir (got: '$resolved')"
report "the persistent bundle path beats the repo's .bundle/config (real bundle config path)"


# 8. Gems already present: no reinstall. Pins that the check is a check, not
#    an unconditional install that would cost minutes on every main push.
make_env_repo
run_env BUNDLE_CHECK_EXIT=0
[[ "$status" == 0 ]] || fail "warm-checkout run failed (got: $out)"
[[ "$(env_calls)" != *"bundle install"* ]] || fail "reinstalled gems that were present (calls: $(env_calls))"
report "does not reinstall gems that are already present"

# 9. A release archive needs A credentials file to shape-check: an absent one
#    refuses before any archive, and this step never generates one.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
run_env
[[ "$status" != 0 ]] || fail "archived without real credentials"
[[ "$out" == *"LocalApiCredentials.swift"* ]] || fail "missing credentials not named (got: $out)"
[[ "$(env_calls)" != *"auris_beta_build"* ]] || fail "archived despite missing credentials (calls: $(env_calls))"
[[ "$(env_calls)" != *"external_contributor"* ]] || fail "generated a stub for a release archive (calls: $(env_calls))"
report "refuses to archive without real credentials, and never stubs them"

# 9b. A file that EXISTS but is the stub must also be refused: the placeholder
#     values are what makes it a stub, not its absence. Mutant: checking only
#     for the file's existence.
make_env_repo
cp "$TMP/env/podcasts/Credentials/ApiCredentials.tpl" "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
run_env
[[ "$status" != 0 ]] || fail "archived from the placeholder template"
[[ "$(env_calls)" != *"auris_beta_build"* ]] || fail "archived from the template (calls: $(env_calls))"
report "refuses a credentials file that still holds template placeholders"

# 9c. An EMPTY-valued credentials file ARCHIVES: `make external_contributor`
#     strips the placeholders to empty strings, and every credential is
#     optional — the app hides or degrades the feature when a value is blank.
#     The local file follows the same shape rule as the JSON source; only an
#     unreplaced %{…} placeholder refuses (pinned by 9b). Mutant: restoring
#     the empty-also-refuses pattern (this row goes red).
make_env_repo
sed 's/%{[^}]*}//g' "$TMP/env/podcasts/Credentials/ApiCredentials.tpl" > "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
run_env
[[ "$status" == 0 ]] || fail "refused the empty-valued credentials file (got: $out)"
[[ "$(env_calls)" == *"auris_beta_build"* ]] || fail "did not archive the empty-valued credentials file (calls: $(env_calls))"
report "archives the empty-valued file make external_contributor produces"

# 9c-3. The whitespace rule reaches the LOCAL file too: one value of " " in an
#       otherwise-blank LocalApiCredentials.swift refuses — the same broken-
#       button case the JSON row pins, through the source that wins in the
#       build. Red against a head whose local branch greps placeholders only.
make_env_repo
sed 's/%{[^}]*}//g' "$TMP/env/podcasts/Credentials/ApiCredentials.tpl" \
  | awk '{if (!done && /""/) {sub(/""/, "\" \"", $0); done=1}; print}' \
  > "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
run_env
[[ "$status" != 0 ]] || fail "archived with a whitespace-only value in the local credentials file"
[[ "$(env_calls)" != *"auris_beta_build"* ]] || fail "archived with a local whitespace-only credential (calls: $(env_calls))"
report "refuses a whitespace-only value in the local credentials file"


# 9d. Real credentials present: the archive proceeds. Pins that the refusal is
#     about the values, not a blanket ban on the file.
make_env_repo
sed 's/%{[^}]*}/real-value/g' "$TMP/env/podcasts/Credentials/ApiCredentials.tpl" > "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
run_env
[[ "$status" == 0 ]] || fail "refused real credentials (got: $out)"
[[ "$(env_calls)" == *"auris_beta_build"* ]] || fail "did not archive with real credentials (calls: $(env_calls))"
report "archives when the credentials file holds real values"

# 10. The device llama slice is built when absent, rather than failing the
#     preflight on an artifact the sibling job builds into its own checkout.
make_env_repo
run_env
[[ "$(env_calls)" == *"llama-build"* ]] || fail "device llama not built when missing (calls: $(env_calls))"
[[ -d "$TMP/env/ThirdParty/llama-cpp-build/ios-device/lfm" ]] || fail "device slice still missing after the build"
report "builds the device llama slice when the checkout lacks it"

# 11. Toolchain pins are asserted, not inherited: a wrong Ruby must fail
#     before an archive, naming the pin.
make_env_repo
run_env FAKE_RUBY=3.2.0
[[ "$status" != 0 ]] || fail "wrong Ruby accepted"
[[ "$out" == *"expected Ruby"* ]] || fail "wrong Ruby not reported (got: $out)"
[[ "$(env_calls)" != *"auris_beta_build"* ]] || fail "archived under the wrong Ruby (calls: $(env_calls))"
report "refuses a Ruby other than the repo pin, before archiving"

# 12. Same for Xcode: an archive produced by another toolchain does not
#     vouch for the pinned one.
make_env_repo
run_env FAKE_XCODE=15.0
[[ "$status" != 0 ]] || fail "wrong Xcode accepted"
[[ "$out" == *"expected Xcode"* ]] || fail "wrong Xcode not reported (got: $out)"
[[ "$(env_calls)" != *"auris_beta_build"* ]] || fail "archived under the wrong Xcode (calls: $(env_calls))"
report "refuses an Xcode other than the repo pin, before archiving"

# 13. A missing signing key must fail in seconds, not after a full llama.cpp
#     build and gem install. The header promises this; the order must deliver it.
#     Mutant: `prepare_inputs` before the env-var check.
make_env_repo
run_env APP_STORE_CONNECT_API_KEY_KEY=
[[ "$status" != 0 ]] || fail "missing key accepted"
[[ "$(env_calls)" != *"llama-build"* ]] || fail "built llama before checking the signing key (calls: $(env_calls))"
[[ "$(env_calls)" != *"bundle install"* ]] || fail "installed gems before checking the signing key (calls: $(env_calls))"
report "checks the signing key before any heavy input preparation"

# 14. The repo's documented INTERNAL credential source must be accepted: the
#     build phase generates ApiCredentials.swift from CREDENTIALS_JSON_PATH when
#     LocalApiCredentials.swift is absent (scripts/build-phases/generate-credentials.sh).
#     Refusing that agent would refuse a build that gets real values.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
write_secrets
run_env
[[ "$status" == 0 ]] || fail "refused the internal secrets source (got: $out)"
[[ "$(env_calls)" == *"auris_beta_build"* ]] || fail "did not archive with internal secrets (calls: $(env_calls))"
report "accepts the repo's internal secrets JSON as a credentials source"

# 14b. An EMPTY internal secrets file is no better than the stub: it would
#      generate blank values. Mutant: accepting the path on existence alone.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
mkdir -p "$TMP/.configure/pocketcasts-ios/secrets"
echo '{}' > "$TMP/.configure/pocketcasts-ios/secrets/pocket_casts_credentials.json"
run_env
[[ "$status" != 0 ]] || fail "archived from an empty internal secrets file"
[[ "$(env_calls)" != *"auris_beta_build"* ]] || fail "archived from empty internal secrets (calls: $(env_calls))"
report "refuses an internal secrets file with no values"

# 14d. Keys present but EMPTY now ARCHIVE: the beta-feature audit of the
#      template found every credential optional — the app hides or degrades
#      the feature cleanly when a value is blank, so a credentials-less beta
#      runs. Only the shape is guarded: presence and string-ness. Mutant:
#      restoring the non-empty requirement (this row goes red).
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
write_secrets ""
run_env
[[ "$status" == 0 ]] || fail "refused all-empty internal secrets (got: $out)"
[[ "$(env_calls)" == *"auris_beta_build"* ]] || fail "did not archive all-empty internal secrets (calls: $(env_calls))"
report "archives internal secrets whose keys hold empty values"

# 14e. A MISSING key is worse than an empty one: `line % secrets` raises KeyError,
#      so the archive would fail deep inside the build phase. Refuse up front and
#      name the key. Mutant: checking only the keys that happen to be present.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
write_secrets real-value sentry_dsn
run_env
[[ "$status" != 0 ]] || fail "accepted internal secrets missing a template key"
[[ "$out" == *"$(cat "$TMP/.configure/pocketcasts-ios/secrets/pocket_casts_credentials.json.missing")"* ]] \
  || fail "missing key not named (got: $out)"
report "refuses internal secrets missing a template key, naming it"

# 14f. Every template key present with a real value: archives. Pins that the
#      check is about presence and type, not a blanket refusal.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
write_secrets
run_env
[[ "$status" == 0 ]] || fail "refused complete internal secrets (got: $out)"
[[ "$(env_calls)" == *"auris_beta_build"* ]] || fail "did not archive with complete internal secrets (calls: $(env_calls))"
report "archives when every template key has a real value"

# 14g. A JSON null or false is not a credential. `str(None)` is "None" and
#      Ruby interpolates "" for nil / "false" for false, so a mistyped value
#      would land in the build as a bogus literal. Empty strings stay legal;
#      the wrong TYPE does not. Mutant: `isinstance(secrets[k], str)` dropped.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
write_secrets
python3 - "$TMP/.configure/pocketcasts-ios/secrets/pocket_casts_credentials.json" <<'PYJSON'
import json,sys
d=json.load(open(sys.argv[1])); d["sharing_server_secret"]=None; d["sentry_dsn"]=False
json.dump(d, open(sys.argv[1],'w'))
PYJSON
run_env
[[ "$status" != 0 ]] || fail "archived with null/false credentials"
[[ "$(env_calls)" != *"auris_beta_build"* ]] || fail "archived with null/false credentials (calls: $(env_calls))"
report "refuses non-string credential values (null, false)"
# 14d-2. The whitespace refusal is targeted, not a blanket: real values with
#        exactly one key holding " " refuse and name that key; "" everywhere
#        (14d) still archives. Mutant: refusing "" too (14d goes red), or no
#        whitespace check at all (this row goes red).
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
write_secrets
python3 - "$TMP/.configure/pocketcasts-ios/secrets/pocket_casts_credentials.json" <<'PYJSON'
import json,sys
d=json.load(open(sys.argv[1])); d['sharing_server_secret']=' '
json.dump(d, open(sys.argv[1],'w'))
PYJSON
run_env
[[ "$status" != 0 ]] || fail "archived with a whitespace-only credential among real ones"
[[ "$out" == *"whitespace-only credentials: sharing_server_secret"* ]] || fail "whitespace-only value not named (got: $out)"
report "refuses one whitespace-only credential among real values, naming it"

# 14h. The required keys come from the TEMPLATE, so the pattern must match any
#      placeholder Ruby would substitute, not just lowercase-and-underscore.
#      A future key with a digit or capital would otherwise escape the guard.
#      Mutant: `%\{([a-z_]+)\}` in either the guard or this derivation.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
printf 'let extra = "%%{api_key_v2}"\n' >> "$TMP/env/podcasts/Credentials/ApiCredentials.tpl"
# Write the secrets WITHOUT the new key: the guard must notice it is required.
write_secrets real-value api_key_v2
run_env
[[ "$status" != 0 ]] || fail "a template key with a digit escaped the check"
[[ "$out" == *"api_key_v2"* ]] || fail "the escaped key was not named (got: $out)"
report "covers template keys containing digits or capitals"

# 14c. Neither source present: still refuses, and names both so the reader knows
#      either route works. Pins that adding the second source did not remove the refusal.
make_env_repo
rm -f "$TMP/env/podcasts/Credentials/LocalApiCredentials.swift"
rm -rf "$TMP/.configure"
run_env
[[ "$status" != 0 ]] || fail "archived with no credentials source at all"
[[ "$out" == *"pocket_casts_credentials.json"* ]] || fail "internal source not named as an alternative (got: $out)"
report "refuses when neither credentials source is present, naming both"

# 15. fastlane needs a UTF-8 locale and a Buildkite job has no login shell to
#     provide one: with LANG/LC_ALL unset, `locale charmap` is US-ASCII and
#     fastlane prints its "requires your locale to be set to UTF-8" error on
#     every run. The step must set it itself rather than depend on the agent's
#     hook happening to do so. Mutant: dropping the export.
make_env_repo
run_env
[[ "$status" == 0 ]] || fail "run failed (got: $out)"
grep -q 'UTF-8' "$TMP/env/locale.txt" 2>/dev/null || fail "no UTF-8 locale exported to the lanes (got: $(cat "$TMP/env/locale.txt" 2>/dev/null))"
report "exports a UTF-8 locale for fastlane"

# 15b. An inherited NON-UTF-8 locale must be overridden, not merely defaulted:
#      `${LC_ALL:-...}` keeps a `C` that the agent exported, reintroducing exactly
#      the US-ASCII locale this line exists to remove. Mutant: the `:-` form.
make_env_repo
run_env LC_ALL=C LANG=C
[[ "$status" == 0 ]] || fail "run failed (got: $out)"
grep -q 'UTF-8' "$TMP/env/locale.txt" 2>/dev/null || fail "inherited non-UTF-8 locale survived (got: $(cat "$TMP/env/locale.txt" 2>/dev/null))"
report "overrides an inherited non-UTF-8 locale"

# 16. The archive arguments carry no `match` provisioning specifier: upstream's
#     release xcconfig hard-wires `PROVISIONING_PROFILE_SPECIFIER = match AppStore
#     ...`, which conflicts with automatic signing on every target (BK archive
#     refused to build). The signing flags must clear it. Drives the real
#     `with_signing_key` from the Fastfile with the real helpers loaded.
#     Mutant: dropping the empty PROVISIONING_PROFILE_SPECIFIER from the flags.
make_upload_repo
signing_flags=$(env -i PATH="/usr/bin:/bin:/opt/homebrew/bin" \
  APP_STORE_CONNECT_API_KEY_KEY=test-key APP_STORE_CONNECT_API_KEY_KEY_ID=TESTKEYID \
  APP_STORE_CONNECT_API_KEY_ISSUER_ID=11111111-2222-3333-4444-555555555555 \
  "$(command -v ruby)" -Eutf-8 -e '
    module Dotenv; def self.load(*) = nil; end
    USER_ENV_FILE_PATH = "/dev/null"
    ASC_API_KEY_ENV_VARS = %w[APP_STORE_CONNECT_API_KEY_KEY APP_STORE_CONNECT_API_KEY_KEY_ID APP_STORE_CONNECT_API_KEY_ISSUER_ID]
    require "tmpdir"; require "fileutils"
    class String; def shellescape = Shellwords.escape(self); end
    require "shellwords"
    load ARGV[1]
    code = File.read(ARGV[0])[/^  def with_signing_key.*?^  end/m]
    eval(code)
    dir, flags = with_signing_key
    puts flags
  ' "$TMP/up/fastlane/Fastfile" "$TMP/up/fastlane/lib/helpers.rb") || fail "with_signing_key eval failed (out: $signing_flags)"
[[ "$signing_flags" == *"PROVISIONING_PROFILE_SPECIFIER="* ]] || fail "archive arguments do not clear the inherited profile specifier (flags: $signing_flags)"
[[ "$signing_flags" != *"-allowProvisioningUpdatesPROVISIONING"* ]] || fail "specifier flag mangled (flags: $signing_flags)"
[[ "$signing_flags" != *"match AppStore"* ]] || fail "archive arguments carry a match specifier (flags: $signing_flags)"
report "archive arguments clear the inherited profile specifier; no match specifier"

# 17. beta-reports-active, CarPlay audio and playable-content do not reach the
#     archive: App Store Connect injects the first into TestFlight profiles
#     automatically, and the team's App ID lacks the other two capabilities
#     (the beta ships without CarPlay), so their keys fail profile generation.
#     The Fastfile strips them from the archive's entitlements before
#     build_app and restores the file afterwards. Drives the real strip helper
#     from the Fastfile against a fixture shaped like the app's.
#     Mutant: removing the strip call, stripping other keys too, or leaving
#     any of the three in.
make_upload_repo
# The REAL entitlements file from the checkout, copied so the strip helper can
# mutate the copy: if the file's layout ever stops matching the helper's
# pattern, this row must go red instead of the archive failing on main.
FIX="$TMP/up/podcasts.entitlements"
cp "$ROOT/podcasts/podcasts.entitlements" "$FIX"
for key in beta-reports-active com.apple.developer.carplay-audio com.apple.developer.playable-content; do
  grep -q "$key" "$FIX" || fail "checkout lost real key $key — update this row"
done
stripped=$("$(command -v ruby)" -Eutf-8 -e '
  code = File.read(ARGV[0])[/^  def strip_entitlement_keys!.*?^  end/m]
  eval(code)
  original = strip_entitlement_keys!(ARGV[1], ["beta-reports-active", "com.apple.developer.carplay-audio", "com.apple.developer.playable-content"])
  puts File.read(ARGV[1])
  puts "ORIGINAL-HAS-KEY: #{original.include?("beta-reports-active")}"
' "$TMP/up/fastlane/Fastfile" "$FIX") || fail "strip helper eval failed (out: $stripped)"
for key in beta-reports-active com.apple.developer.carplay-audio com.apple.developer.playable-content; do
  [[ "$stripped" != *"$key"* ]] || fail "$key survived the strip"
done
[[ "$stripped" == *"aps-environment"* && "$stripped" == *"com.apple.developer.applesignin"* ]] || fail "strip removed neighbouring keys (out: $stripped)"
[[ "$stripped" == *"</plist>"* ]] || fail "strip broke the plist structure (out: $stripped)"
[[ "$stripped" == *"ORIGINAL-HAS-KEY: true"* ]] || fail "original content not returned for restore"
report "beta-reports-active, CarPlay and playable-content stripped; neighbours intact; original returned"

# 17b. The row above drives the helper directly; it cannot see whether the lane
#      actually CALLS it. Pin the lane body: auris_beta_build must strip exactly
#      the three keys before build_app and restore the file in its ensure.
#      Mutant: deleting the call from the lane, or dropping a key from the list.
make_upload_repo
lane_body=$(awk '/^  lane :auris_beta_build/,/^  end/' "$TMP/up/fastlane/Fastfile")
for key in beta-reports-active com.apple.developer.carplay-audio com.apple.developer.playable-content; do
  [[ "$lane_body" == *"$key"* ]] || fail "auris_beta_build no longer strips $key"
done
[[ "$lane_body" == *"strip_entitlement_keys!"* ]] || fail "auris_beta_build no longer calls the strip"
[[ "$lane_body" == *"File.write(entitlements_path, original_entitlements) if original_entitlements"* ]] || fail "auris_beta_build no longer restores the entitlements"
[[ "$lane_body" == *'CODE_SIGN_IDENTITY=\"Apple Development\" DEVELOPMENT_TEAM=6LL2R2A55F'* ]] || fail "auris_beta_build archive arguments no longer override the signing identity and team"
[[ "$lane_body" == *"teamID: '6LL2R2A55F'"* ]] || fail "auris_beta_build export options no longer pin the team"
[[ "$lane_body" == *"export_xcargs: 'PROVISIONING_PROFILE_SPECIFIER='"* ]] || fail "auris_beta_build export arguments no longer clear the profile specifier"
[[ "$lane_body" != *"export_xcargs: key_flags"* ]] || fail "auris_beta_build repeats the authentication flags on the export; xcodebuild rejects a repeated option"
[[ "$lane_body" == *"include_symbols: false"* ]] || fail "auris_beta_build no longer skips the symbols copy (gym maps it to uploadSymbols: false)"
[[ "$lane_body" == *"method: 'app-store'"* ]] || fail "auris_beta_build export no longer uses a gym-supported export method"
[[ "$lane_body" != *"uploadSymbols"* ]] || fail "auris_beta_build sets uploadSymbols directly; gym owns that key via include_symbols"
report "auris_beta_build strips inside begin, restores conditionally, overrides the archive identity, and exports without symbols"

echo "$cases/$cases upload-gate and environment cases passed"

# Pipeline: the upload step exists, runs only on main, and waits for the
# tests.
grep -q "key: beta-upload" "$PIPE" || fail "no beta-upload step in the pipeline"
grep -q 'build.branch == "main"' "$PIPE" || fail "beta-upload step not restricted to main"
grep -q "depends_on: build-and-test" "$PIPE" || fail "beta-upload step does not depend on build-and-test"
# The signed archive from a gate-off run must be kept, or the dry run produces
# nothing anyone can inspect or install.
awk '/key: beta-upload/,/^  - label:|^$/' "$PIPE" | grep -q 'artifacts/\*.ipa' \
  || fail "beta-upload step keeps no archive artifact"
# Every declared glob must match something the lane actually writes, or the
# claim "the archive is kept" is only partly true. `build_app` alone writes the
# ipa and the dSYM zip; the .xcarchive.zip needs an explicit `zip` call.
FASTFILE="$ROOT/fastlane/Fastfile"
awk '/^  lane :auris_beta_build/,/^  end/' "$FASTFILE" | grep -q 'zip(path: AURIS_XCARCHIVE_PATH' \
  || fail "pipeline declares artifacts/*.xcarchive.zip but the lane never zips the archive"
awk '/key: beta-upload/,/^  - label:|^$/' "$PIPE" | grep -q 'artifacts/\*.app.dSYM.zip' \
  || fail "dSYMs are written beside the ipa but not declared as artifacts"
# The log glob is only honest if the lane writes a log there. gym's default
# buildlog_path is ~/Library/Logs/gym, outside the checkout, so nothing would
# be collected. Mutant: dropping buildlog_path from build_app.
awk '/^  lane :auris_beta_build/,/^  end/' "$FASTFILE" | grep -q 'buildlog_path: ARTIFACTS_FOLDER' \
  || fail "pipeline declares artifacts/*.log but the lane writes its build log elsewhere"
echo "ok: pipeline gates the upload step correctly and keeps the archive"


# ---------------------------------------------------------------------------
# App identity: the TestFlight upload must look the app up by the bundle id
# the project actually builds (config/PocketCasts.base.xcconfig). A stale
# upstream id in the Fastfile constant or the Appfile makes pilot resolve a
# different app than the one just archived, and every upload fails. This
# checks the WORKING TREE only (never a git ref, so it stays meaningful after
# the fix lands). The argument must appear inside the `upload_to_testflight`
# CALL's argument block within the `auris_beta_upload` lane — not merely
# somewhere in the lane — and comment lines don't count. The red run against
# the pre-fix tree is recorded in the PR description.
# ---------------------------------------------------------------------------
app_identity_check() {
  local root id lane_body call_block
  root=$(sed -ne 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER_ROOT[[:space:]]*=[[:space:]]*//p' \
    "$ROOT/config/PocketCasts.base.xcconfig" | head -1)
  [ -n "$root" ] || { echo "FAIL: no PRODUCT_BUNDLE_IDENTIFIER_ROOT in config/PocketCasts.base.xcconfig"; return 1; }

  id=$(sed -ne "s/^[[:space:]]*AURIS_APP_BUNDLE_IDENTIFIER[[:space:]]*=[[:space:]]*'\([^']*\)'.*/\1/p" \
    "$ROOT/fastlane/Fastfile" | head -1)
  [ "$id" = "$root" ] || { echo "FAIL: Fastfile AURIS_APP_BUNDLE_IDENTIFIER ('$id') != xcconfig root ('$root')"; return 1; }

  # The lane body: from `lane :auris_beta_upload do` to the next indented `end`.
  lane_body=$(awk '/^[[:space:]]*lane :auris_beta_upload do/{f=1} f{print} f&&/^[[:space:]]*end[[:space:]]*$/{exit}' \
    "$ROOT/fastlane/Fastfile")
  [ -n "$lane_body" ] || { echo "FAIL: no auris_beta_upload lane in the Fastfile"; return 1; }

  # The upload call's argument block: from the `upload_to_testflight(` line
  # to its closing parenthesis line.
  call_block=$(echo "$lane_body" | awk '/upload_to_testflight[[:space:]]*\(/{f=1} f{print} f&&/^[[:space:]]*\)[[:space:]]*$/{exit}')
  echo "$call_block" | grep -q 'upload_to_testflight[[:space:]]*(' || { echo "FAIL: auris_beta_upload does not call upload_to_testflight"; return 1; }
  echo "$call_block" | grep -vE '^[[:space:]]*#' | grep -q 'app_identifier: AURIS_APP_BUNDLE_IDENTIFIER' || {
    echo "FAIL: the upload_to_testflight call does not pass app_identifier: AURIS_APP_BUNDLE_IDENTIFIER"; return 1; }

  id=$(sed -ne "s/^[[:space:]]*app_identifier[[:space:]]*'\([^']*\)'.*/\1/p" "$ROOT/fastlane/Appfile" | head -1)
  [ "$id" = "$root" ] || { echo "FAIL: Appfile app_identifier ('$id') != xcconfig root ('$root')"; return 1; }
  echo "ok: upload app identity agrees with the xcconfig root ($root)"
}

app_identity_check || fail "app identity check failed on the working tree"

# ---------------------------------------------------------------------------
# Keychain guard. fastlane's setup_ci creates a temporary keychain and makes
# it the user's DEFAULT keychain; after_all/error teardown never runs when a
# job is cancelled or killed, so a leaked default outlives the step and
# breaks later signing. The step must refuse a leaked default BEFORE it
# starts, restore the recorded default no matter how the step exits, and
# fail the step when the default changed under it.
# ---------------------------------------------------------------------------

# A leaked default is refused before anything runs.
make_upload_repo
printf '%s\n' "$TMP/Library/Keychains/fastlane_tmp_keychain-db" > "$TMP/fake-default"
mkdir -p "$TMP/Library/Keychains"
: > "$TMP/Library/Keychains/fastlane_tmp_keychain-db"
run_upload FAKE_DEFAULT_FILE="$TMP/fake-default"
[[ "$status" != 0 ]] || fail "the step ran with fastlane's leftover keychain as the default"
[[ "$out" == *"refusing to run: the default keychain is fastlane's leftover temporary keychain"* ]] || fail "refusal did not name the leaked default (got: $out)"
[[ -e "$TMP/Library/Keychains/fastlane_tmp_keychain-db" ]] || fail "the refusal deleted the leaked keychain file and left no default keychain behind"
report "a leaked fastlane temp default keychain is refused before the step starts, leaving the machine as it was"

# A leftover temporary keychain FILE that is not the default (the trap
# restored the default but its delete failed, or the default was reset by
# hand) must not survive the start either: setup_ci would find it, unlock it
# with the wrong password, and fail with exit 51. The step removes it and
# carries on.
make_upload_repo
mkdir -p "$TMP/Library/Keychains"
printf '%s\n' "$TMP/Library/Keychains/login.keychain-db" > "$TMP/fake-default"
: > "$TMP/Library/Keychains/fastlane_tmp_keychain-db"
run_upload FAKE_DEFAULT_FILE="$TMP/fake-default"
[[ "$status" == 0 ]] || fail "a leftover temp keychain file stopped a clean run (got: $out)"
[[ ! -e "$TMP/Library/Keychains/fastlane_tmp_keychain-db" ]] || fail "the leftover temp keychain file survived the run"
[[ "$out" == *"removed fastlane's leftover temporary keychain"* ]] || fail "the removal was not reported (got: $out)"
[[ "$(lanes_run)" == *"auris_beta_upload"* ]] || fail "the cleanup broke the plain run (lanes: $(lanes_run))"
report "a leftover temp keychain file (default intact) is removed at start and the run proceeds"

# A default keychain that changes DURING the step is restored and the step
# fails: silence would let the next step sign against a throwaway keychain.
make_upload_repo
printf '%s\n' "$TMP/Library/Keychains/login.keychain-db" > "$TMP/fake-default"
printf '#!/bin/sh\nif [ "$1 $2" = "exec fastlane" ]; then printf "%%s\\n" "$HOME/Library/Keychains/fastlane_tmp_keychain-db" > "$FAKE_DEFAULT_FILE"\nfi\necho "$@" >> "$FAKE_LANES_FILE"\nexit 0\n' > "$TMP/up/bin/bundle"
chmod +x "$TMP/up/bin/bundle"
FAKE_LANES_FILE="$TMP/up/lanes.txt" run_upload FAKE_DEFAULT_FILE="$TMP/fake-default"
[[ "$status" != 0 ]] || fail "a mid-run default keychain change did not fail the step"
[[ "$out" == *"the default keychain changed during this step"* ]] || fail "the change was not reported (got: $out)"
[[ "$(cat "$TMP/fake-default")" == "$TMP/Library/Keychains/login.keychain-db" ]] || fail "the recorded default was not restored (got: $(cat "$TMP/fake-default"))"
report "a mid-run default keychain change is restored and fails the step"

# An unchanged default leaves the step green and the default untouched.
make_upload_repo
printf '%s\n' "$TMP/Library/Keychains/login.keychain-db" > "$TMP/fake-default"
run_upload FAKE_DEFAULT_FILE="$TMP/fake-default"
[[ "$status" == 0 ]] || fail "a clean run failed under the keychain guard (got: $out)"
[[ "$(cat "$TMP/fake-default")" == "$TMP/Library/Keychains/login.keychain-db" ]] || fail "a clean run touched the default keychain"
[[ "$(lanes_run)" == *"auris_beta_upload"* ]] || fail "the guard broke the plain run (lanes: $(lanes_run))"
report "an unchanged default keychain leaves the run green"
# ---------------------------------------------------------------------------
# Fastfile keychain teardown. fastlane's setup_ci makes its temporary keychain
# the machine's DEFAULT keychain; the Fastfile must undo that on the lane
# exits it controls (after_all, error). The helper is exercised for real:
# loaded standalone with a stubbed Fastlane shell, it must restore the
# recorded default and delete the temporary keychain, must refuse to restore
# a recorded "original" that is itself the leaked temporary keychain, and
# must do nothing when no temporary keychain was set up. Static checks pin
# the Fastfile hooks to the helper.
# ---------------------------------------------------------------------------
fastfile_teardown_check() {
  grep -q 'after_all do' "$ROOT/fastlane/Fastfile" || { echo "FAIL: no after_all hook in the Fastfile"; return 1; }
  grep -q 'error do' "$ROOT/fastlane/Fastfile" || { echo "FAIL: no error hook in the Fastfile"; return 1; }
  grep -q 'teardown_fastlane_keychain!' "$ROOT/fastlane/Fastfile" || { echo "FAIL: Fastfile hooks do not call teardown_fastlane_keychain!"; return 1; }
  HOME="$TMP/teardown-home" ruby - "$ROOT/fastlane/lib/helpers.rb" <<'RUBY'
require 'shellwords'
require 'fileutils'

module Fastlane
  module Actions
    module SharedValues
      ORIGINAL_DEFAULT_KEYCHAIN = :ORIGINAL_DEFAULT_KEYCHAIN
    end
    def self.lane_context
      @lane_context ||= {}
    end
    def self.commands
      @commands ||= []
    end
    def self.sh(*args)
      commands << args.first
      ""
    end
  end
end

home = ENV['HOME']
login = File.join(home, 'Library/Keychains/login.keychain-db')
tmp_db = File.join(home, 'Library/Keychains/fastlane_tmp_keychain-db')
tmp_delete_target = File.join(home, 'Library/Keychains/fastlane_tmp_keychain')
FileUtils.mkdir_p(File.dirname(login))
FileUtils.touch(login)
FileUtils.touch(tmp_db)
load ARGV[0]
restore = "security default-keychain -s #{login.shellescape}"
delete = "security delete-keychain #{tmp_delete_target.shellescape}"

# 1. A clean run: restore the recorded original, then delete the temp keychain.
ENV['MATCH_KEYCHAIN_NAME'] = 'fastlane_tmp_keychain'
Fastlane::Actions.lane_context[Fastlane::Actions::SharedValues::ORIGINAL_DEFAULT_KEYCHAIN] = "    \"#{login}\""
teardown_fastlane_keychain!
raise "expected restore+delete, got #{Fastlane::Actions.commands}" unless Fastlane::Actions.commands == [restore, delete]

# 2. A leaked original: a run that started with the temp keychain already the
#    default must NOT "restore" the leak; it falls back to the login keychain.
Fastlane::Actions.commands.clear
Fastlane::Actions.lane_context[Fastlane::Actions::SharedValues::ORIGINAL_DEFAULT_KEYCHAIN] = "    \"#{tmp_db}\""
teardown_fastlane_keychain!
raise "leaked original was restored: #{Fastlane::Actions.commands}" if Fastlane::Actions.commands.any? { |c| c.include?('fastlane_tmp_keychain-db') }
raise "expected fallback restore, got #{Fastlane::Actions.commands}" unless Fastlane::Actions.commands.first == restore

# 2b. A MATCH_KEYCHAIN_NAME set by something other than setup_ci (for
#     example a Dotenv file on a local run) names a REAL keychain: the
#     helper must not delete or restore it.
ENV['MATCH_KEYCHAIN_NAME'] = 'signing'
Fastlane::Actions.lane_context[Fastlane::Actions::SharedValues::ORIGINAL_DEFAULT_KEYCHAIN] = "    \"#{login}\""
Fastlane::Actions.commands.clear
teardown_fastlane_keychain!
raise "touched a non-setup_ci keychain: #{Fastlane::Actions.commands}" unless Fastlane::Actions.commands.empty?

# 3. No temporary keychain (local run, MATCH_KEYCHAIN_NAME unset): no-op.
Fastlane::Actions.commands.clear
ENV.delete('MATCH_KEYCHAIN_NAME')
teardown_fastlane_keychain!
raise "commands issued without a temp keychain: #{Fastlane::Actions.commands}" unless Fastlane::Actions.commands.empty?

# 4. The keychain file already gone (after_all ran, then something raised and
#    the error handler runs this too): the delete must be skipped, not raise
#    and hide the lane's real failure.
ENV['MATCH_KEYCHAIN_NAME'] = 'fastlane_tmp_keychain'
Fastlane::Actions.lane_context[Fastlane::Actions::SharedValues::ORIGINAL_DEFAULT_KEYCHAIN] = "    \"#{login}\""
File.delete(tmp_db)
Fastlane::Actions.commands.clear
teardown_fastlane_keychain!
raise "delete issued for an absent keychain: #{Fastlane::Actions.commands}" if Fastlane::Actions.commands.any? { |c| c.include?('delete-keychain') }
raise "expected only the restore, got #{Fastlane::Actions.commands}" unless Fastlane::Actions.commands == [restore]
puts 'ruby teardown helper checks passed'
RUBY
}
fastfile_teardown_check || fail "Fastfile keychain teardown check failed"
report "the Fastfile teardown restores the recorded default, refuses a leaked one, and is a no-op without setup_ci"

# A cancelled job: the step is killed with SIGTERM mid-run while fastlane's
# temporary keychain exists and is the default. The EXIT trap must restore
# the recorded default AND remove the leftover temporary keychain, or the
# next run's setup_ci finds it, unlocks it with the wrong password, and
# fails with exit 51 again - the exact leak this fix exists to stop.
make_upload_repo
printf '%s\n' "$TMP/Library/Keychains/login.keychain-db" > "$TMP/fake-default"
mkdir -p "$TMP/Library/Keychains"
: > "$TMP/Library/Keychains/fastlane_tmp_keychain-db"
# The stub archive flips the default to the temp keychain (as setup_ci does)
# and then sleeps, so the step is mid-flight when the TERM arrives.
printf '#!/bin/sh\nif [ "$1" = "check" ]; then exit 0; fi\nprintf "%%s\\n" "$HOME/Library/Keychains/fastlane_tmp_keychain-db" > "$FAKE_DEFAULT_FILE"\nexec sleep 30\n' > "$TMP/up/bin/bundle"
chmod +x "$TMP/up/bin/bundle"
env -i PATH="$TMP/up/bin:/usr/bin:/bin" HOME="$TMP" \
  BUILDKITE_BUILD_NUMBER=4242 \
  APP_STORE_CONNECT_API_KEY_KEY_ID=k APP_STORE_CONNECT_API_KEY_ISSUER_ID=i APP_STORE_CONNECT_API_KEY_KEY=secret \
  FAKE_DEFAULT_FILE="$TMP/fake-default" \
  bash -c "cd '$TMP/up/.buildkite/commands' && exec ./auris-beta-upload.sh" > "$TMP/term-out" 2>&1 &
steppid=$!
# Wait until the stub archive has flipped the default, so the TERM lands on a
# mid-flight step rather than racing the preflight.
flip=''
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if grep -q fastlane_tmp_keychain "$TMP/fake-default" 2>/dev/null; then flip=1; break; fi
  sleep 0.5
done
[[ -n "$flip" ]] || fail "the stub archive never flipped the default; the case tested nothing"
kill -TERM "$steppid" 2>/dev/null
# The stub bundle replaced itself with sleep; waking it lets the script's
# pending EXIT trap run instead of waiting out the sleep.
pkill -TERM -P "$steppid" 2>/dev/null
wait "$steppid"; termstatus=$?
[[ "$termstatus" != 0 ]] || fail "a SIGTERM'd step exited green (got: $(cat "$TMP/term-out"))"
[[ "$(cat "$TMP/fake-default")" == "$TMP/Library/Keychains/login.keychain-db" ]] || fail "the SIGTERM run left the default keychain flipped (got: $(cat "$TMP/fake-default"))"
[[ ! -e "$TMP/Library/Keychains/fastlane_tmp_keychain-db" ]] || fail "the SIGTERM run left the temporary keychain behind"
grep -q "the default keychain changed during this step" "$TMP/term-out" || fail "the SIGTERM run did not report the restore (got: $(cat "$TMP/term-out"))"
report "a cancelled (SIGTERM) run restores the default and removes the leftover temporary keychain"

# A restore that itself fails must be reported as a failure, not logged as a
# success: silence would let the next step sign against whatever this one
# left as the default.
make_upload_repo
mkdir -p "$TMP/Library/Keychains"
printf '%s\n' "$TMP/Library/Keychains/login.keychain-db" > "$TMP/fake-default"
: > "$TMP/Library/Keychains/fastlane_tmp_keychain-db"
printf '#!/bin/sh\nif [ "$1" = "check" ]; then exit 0; fi\nprintf "%%s\\n" "$HOME/Library/Keychains/fastlane_tmp_keychain-db" > "$FAKE_DEFAULT_FILE"\n: > "$HOME/Library/Keychains/fastlane_tmp_keychain-db"\nexit 0\n' > "$TMP/up/bin/bundle"
chmod +x "$TMP/up/bin/bundle"
run_upload FAKE_DEFAULT_FILE="$TMP/fake-default" FAKE_SET_FAILS=1
[[ "$status" != 0 ]] || fail "a failed restore did not fail the step"
[[ "$out" == *"could not restore the default keychain"* ]] || fail "the failed restore was not reported (got: $out)"
[[ "$out" != *"restored "* ]] || fail "the failed restore was logged as a success"
# The temporary keychain is still the default after the failed restore, so
# deleting its file would leave the machine with no default keychain at all.
[[ -e "$TMP/Library/Keychains/fastlane_tmp_keychain-db" ]] || fail "the leftover file was deleted while it was still the default keychain"
[[ "$out" == *"leaving fastlane's temporary keychain in place"* ]] || fail "the kept leftover was not explained (got: $out)"
report "a failed default-keychain restore is reported as a failure, keeps the leftover file, and fails the step"

# ---------------------------------------------------------------------------
# Fetch retry. The provenance check fetches origin/main before reading the
# key, and a fetch failure is a refusal — so one dropped connection wasted a
# whole upload job. The step now retries the fetch up to 3 times before
# refusing, still failing CLOSED. Each case runs the REAL script with a stub
# `git` that fails the fetch a set number of times and records what ran, so
# the assertions are about attempts, logs, and the ancestry check, not strings.
# ---------------------------------------------------------------------------
make_fetch_stub() { # $1 = how many fetches must fail
  rm -rf "$TMP/stubbin"; mkdir -p "$TMP/stubbin"
  rm -f "$TMP/fetch_count" "$TMP/merge_base_calls" "$TMP/sleep_calls"
  cat > "$TMP/stubbin/git" <<STUB
#!/bin/sh
first="\$1"; if [ "\$first" = "-C" ]; then first="\$3"; fi   # the script calls git -C DIR fetch ...
if [ "\$first" = "fetch" ]; then
  n=\$((\$(cat "$TMP/fetch_count" 2>/dev/null || echo 0)+1)); echo "\$n" > "$TMP/fetch_count"
  if [ "\$n" -le "$1" ]; then
    echo "fatal: could not read from remote repository (stub failure \$n)" >&2
    echo "fatal: unable to access 'https://bot:ghp_0123456789abcdef@github.com/org/repo.git/': The requested URL returned error: 403" >&2
    exit 128
  fi
  exec /usr/bin/git "\$@"
fi
if [ "\$first" = "merge-base" ]; then echo called >> "$TMP/merge_base_calls"; fi
exec /usr/bin/git "\$@"
STUB
  # A stub sleep: records its argument, pauses nothing. The real pauses would
  # add ~20 s to every run of this file for no test value.
  printf '#!/bin/sh\necho "$*" >> "%s/sleep_calls"\n' "$TMP" > "$TMP/stubbin/sleep"
  chmod +x "$TMP/stubbin/git" "$TMP/stubbin/sleep"
}

run_fetch_case() { # echoes output; sets $status
  out=$(env -i PATH="$TMP/stubbin:$TMP/bin:/usr/bin:/bin" HOME="$TMP" \
        APP_STORE_CONNECT_API_KEY_KEY_ID=k APP_STORE_CONNECT_API_KEY_ISSUER_ID=i \
        APP_STORE_CONNECT_API_KEY_KEY=secret BUILDKITE_BRANCH=main \
        bash -c "cd '$TMP/prov/.buildkite/commands' && ./auris-beta-upload.sh --check" 2>&1) && status=0 || status=$?
}

# i. Two dropped fetches, then success: the step retries, logs every failure
#    with its attempt number and git's error, and PASSES on the fresh fetch.
make_on_main_repo "$TMP/prov"
make_fetch_stub 2
# The llama build dir satisfies the later toolchain gate so --check reaches
# its exit with the provenance result, not the device-build complaint.
mkdir -p "$TMP/prov/ThirdParty/llama-cpp-build/ios-device/lfm"
run_fetch_case
[[ "$status" == 0 ]] || fail "fetch retry did not pass after 2 failures (got: $out)"
[[ "$(cat "$TMP/fetch_count")" == 3 ]] || fail "expected 3 fetch attempts, got $(cat "$TMP/fetch_count")"
[[ "$out" == *"attempt 1/3 failed"* && "$out" == *"attempt 2/3 failed"* ]] || fail "failed attempts not logged with numbers (got: $out)"
[[ "$out" == *"stub failure 1"* && "$out" == *"stub failure 2"* ]] || fail "git's own error not kept in the log (got: $out)"
[[ "$out" != *"cannot fetch origin/main"* ]] || fail "refused despite an eventually successful fetch"
[[ "$(cat "$TMP/sleep_calls")" == "5
5" ]] || fail "expected pauses between attempts, got: $(cat "$TMP/sleep_calls" | tr '\n' ' ')"
report "a transient fetch failure is retried and logged; success on attempt 3 passes"

# ii. All three fetches fail: the step refuses, logs all 3 numbered failures,
#     and NEVER runs the ancestry check — a stale FETCH_HEAD from an earlier
#     fetch must not be trusted.
make_on_main_repo "$TMP/prov"
make_fetch_stub 3
# No llama-dir fixture here on purpose: the refusal fires at the fetch, before
# any later gate, so --check exits on the provenance result alone.
run_fetch_case
[[ "$status" != 0 ]] || fail "three failed fetches did not refuse"
[[ "$out" == *"cannot fetch origin/main"* ]] || fail "refusal message missing (got: $out)"
[[ "$(cat "$TMP/fetch_count")" == 3 ]] || fail "expected exactly 3 attempts, got $(cat "$TMP/fetch_count")"
[[ "$out" == *"attempt 3/3 failed"* ]] || fail "third failure not logged (got: $out)"
[[ ! -e "$TMP/merge_base_calls" ]] || fail "ancestry check ran without a successful fetch (stale FETCH_HEAD risk)"
[[ "$(cat "$TMP/sleep_calls")" == "5
5" ]] || fail "expected pauses between the 3 failing attempts, got: $(cat "$TMP/sleep_calls" | tr '\n' ' ')"
report "three failed fetches refuse, log every attempt, and never trust a stale FETCH_HEAD"

# ii+1. A failed fetch whose git stderr carries a token URL: the token must
#       never reach the log; the redacted URL shape stays legible.
make_on_main_repo "$TMP/prov"
make_fetch_stub 3
run_fetch_case
[[ "$status" != 0 ]] || fail "fetch failure case did not refuse"
[[ "$out" == *"https://***@github.com/org/repo.git/"* ]] || fail "token URL not redacted in the log (got: $out)"
[[ "$out" != *"ghp_0123456789abcdef"* ]] || fail "token LEAKED into the log"
report "a token URL in git's stderr is redacted before it reaches the log"

# iii. A clean fetch on an off-main checkout: the ancestry check runs exactly
#      once against the fresh FETCH_HEAD, and the refusal still fires before
#      the key is read.
make_on_main_repo "$TMP/prov"
make_fetch_stub 0
mkdir -p "$TMP/prov/ThirdParty/llama-cpp-build/ios-device/lfm"
# A commit that exists only in the checkout: local main has diverged from
# origin/main, which is what a PR build's checkout looks like.
( cd "$TMP/prov" && echo unreviewed > extra.txt && git add -A >/dev/null 2>&1 \
    && git -c commit.gpgsign=false commit --quiet -m "not on main" ) >/dev/null 2>&1
rm -f "$TMP/merge_base_calls"
run_fetch_case
[[ "$status" != 0 ]] || fail "an off-main checkout passed with stubbed fetch (got: $out)"
[[ "$out" == *"this checkout is not on main"* ]] || fail "off-main refusal message missing (got: $out)"
[[ "$(cat "$TMP/merge_base_calls" 2>/dev/null)" == "called" ]] || fail "expected exactly one ancestry check after the clean fetch, got: $(cat "$TMP/merge_base_calls" 2>/dev/null | tr '\n' ' ')"
[[ ! -e "$TMP/sleep_calls" ]] || fail "slept between attempts although every fetch succeeded ($(cat "$TMP/sleep_calls" | tr '\n' ' '))"
report "a clean fetch runs the ancestry check once, and an off-main HEAD is still refused"

# 12. The Release invariant is enforced, not just written down: of every
#     xcconfig the configurations can pick up -- config/*.xcconfig and
#     Config/PocketCastsTV.*.xcconfig -- only the base and the Debug override
#     may set SECRETS_DIR. Target-level bases (PocketCasts.app.xcconfig) can
#     override project-level ones, and files the base includes can set it
#     too, so the check names every file rather than walking one chain; a
#     second Release definition would split the preflight from the archive
#     this PR keeps joined.
secrets_override_files() { # $1 = repo root; echoes each offending file
  # Only the base and the Debug override may set SECRETS_DIR, in any file the
  # configurations can pick up: config/*.xcconfig and the TV app's own
  # Config/PocketCastsTV.*.xcconfig (target-level bases can override project
  # settings, so naming every file beats walking one include chain). Both
  # globs must match at least their known count: a glob that silently matches
  # nothing -- after a folder rename, say -- would check nothing.
  local root="$1" f matches=0
  for f in "$root"/config/*.xcconfig; do
    [ -f "$f" ] || continue
    matches=$((matches + 1))
    case "$(basename "$f")" in
      PocketCasts.base.xcconfig|PocketCasts.debug.xcconfig) continue ;;
    esac
    grep -qE '^[[:space:]]*SECRETS_DIR[[:space:]]*=' "$f" && { echo "$f"; return 0; }
  done
  # 2 = "a glob saw nothing", not "an override was found": this function runs
  # inside $(...), so a fail() here would only exit the subshell and read as a
  # clean tree to the caller.
  [[ "$matches" -ge 5 ]] || return 2
  matches=0
  for f in "$root"/"Pocket Casts TV App"/Config/PocketCastsTV.*.xcconfig; do
    [ -f "$f" ] || continue
    matches=$((matches + 1))
    case "$(basename "$f")" in
      PocketCastsTV.base.xcconfig|PocketCastsTV.debug.xcconfig) continue ;;
    esac
    grep -qE '^[[:space:]]*SECRETS_DIR[[:space:]]*=' "$f" && { echo "$f"; return 0; }
  done
  [[ "$matches" -ge 4 ]] || return 2
  return 1
}

# The real tree must be clean; otherwise a config edit would hide the finding.
out=$(secrets_override_files "$ROOT"); rc=$?
[[ "$rc" == 0 ]] && fail "an xcconfig outside the base and debug sets SECRETS_DIR ($out)"
[[ "$rc" == 1 ]] || fail "the secrets-override check failed for another reason (rc: $rc)"
echo "ok: no SECRETS_DIR override outside the base and debug"

# Red proof: the SAME function against a MUTATED copy of the tree -- a Release
# file that grows its own SECRETS_DIR -- must be caught. One function, two
# trees, so the mutation proves the check that guards the real files.
rm -rf "$TMP/mutrepo"; mkdir -p "$TMP/mutrepo"
cp -R "$ROOT/config" "$TMP/mutrepo/config"
cp -R "$ROOT/Pocket Casts TV App" "$TMP/mutrepo/Pocket Casts TV App"
printf '\nSECRETS_DIR = $(HOME)/sneaky\n' >> "$TMP/mutrepo/config/PocketCasts.release.xcconfig"
out=$(secrets_override_files "$TMP/mutrepo")
[[ -n "$out" ]] || fail "the mutation (a Release SECRETS_DIR override) was NOT caught"
echo "ok red: mutation caught at $out"
report "no SECRETS_DIR override exists outside the base and debug, and a mutated one is caught"

# Red proof 2: a mutated copy with the TV folder MISSING must fail the count
# guard (rc 2), not read as a clean tree.
rm -rf "$TMP/notvrepo"; mkdir -p "$TMP/notvrepo"
cp -R "$ROOT/config" "$TMP/notvrepo/config"
out=$(secrets_override_files "$TMP/notvrepo"); rc=$?
[[ "$rc" == 2 ]] || fail "a missing TV folder read as rc $rc (want 2, the guard), output: $out"
echo "ok red: missing TV folder caught by the count guard (rc 2)"
report "a glob that matches nothing fails the check instead of passing silently"


echo "all auris-beta-upload self-tests passed"
