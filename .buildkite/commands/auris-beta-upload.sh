#!/bin/bash
# Upload the Auris app to TestFlight internal testers after a green
# build-and-test step on main.
#
# Unlike build-and-test, this step never stubs the API credentials: a beta
# archive must carry shape-correct ones or it refuses to build (see the guard
# below: every key present, string values, no placeholders or whitespace-only
# values; blank is fine).
#
# Runs `fastlane auris_beta_build` (device archive with automatic signing
# via the App Store Connect API key) and then `auris_beta_upload` on every
# main run: a green main build reaches TestFlight, with no flag to forget.
# The build number comes from the Buildkite build so successive uploads
# never collide. The preflight runs before the archive, so a misconfigured
# agent fails in seconds instead of burning an archive.

set -euo pipefail
# The repo root resolved from the script's own location, not the cwd: the release
# gate below is invoked by absolute path, so a sandboxed or relocated checkout
# cannot miss it (BK 769: a self-test checkout without .buildkite/lib failed with
# "No such file or directory" after the build succeeded).
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

# Same toolchain reasoning as the sibling build-and-test step: the agent's
# service PATH is Homebrew plus system directories, so `ruby` would resolve to
# macOS's own while the repo pins another version. Shims first, then assert the
# pins — an archive built by another toolchain does not vouch for this one.
export PATH="$HOME/.rbenv/shims:$PATH"

# fastlane requires a UTF-8 locale and a Buildkite job has no login shell to set
# one: with LANG/LC_ALL unset, `locale charmap` reports US-ASCII and fastlane
# errors on every run. Set it here so the step does not depend on the agent's
# environment hook happening to provide it.
# Override by value, not only when unset: an inherited `C` would otherwise
# survive and reintroduce the very locale this removes.
case "${LC_ALL:-${LANG:-}}" in
  *UTF-8|*utf8) ;;
  *) export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 ;;
esac

# Keychain guard. fastlane's `setup_ci` (in the Fastfile's `before_all`)
# creates a temporary keychain and makes it the user's DEFAULT keychain for
# the whole machine. The Fastfile restores that in `after_all` and `error`
# handlers, but neither fires when the job is cancelled, times out or is
# killed — one interrupted run then leaves every later process on this
# machine creating, unlocking and signing against a throwaway keychain,
# whose recorded password no later run knows (a wrong-password unlock is
# `security` exit 51). The shell is the last line of defence: refuse to
# start on a leaked default, and restore the recorded default no matter how
# the step exits, failing the step when the default changed under it.
EXPECTED_DEFAULT_KEYCHAIN=""
if ! EXPECTED_DEFAULT_KEYCHAIN="$(security default-keychain 2>/dev/null | sed -E 's/^[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/')"; then
  echo "cannot read the default keychain ('security default-keychain' failed): refusing to sign against an unverifiable keychain state"
  exit 1
fi
if [[ -z "$EXPECTED_DEFAULT_KEYCHAIN" ]]; then
  echo "no default keychain is set on this machine: refusing to sign against an unverifiable keychain state"
  exit 1
fi
if [[ "$EXPECTED_DEFAULT_KEYCHAIN" == *fastlane_tmp_keychain* ]]; then
  echo "refusing to run: the default keychain is fastlane's leftover temporary keychain ($EXPECTED_DEFAULT_KEYCHAIN); set the real default back with 'security default-keychain -s <login keychain>' and delete the leftover first"
  exit 1
fi
# A leftover temporary keychain FILE that is not the default passes the
# default check (a previous run's trap restored the default but its delete
# failed, or the default was reset by hand); setup_ci would find it, unlock
# it with the wrong password, and fail with exit 51. Remove it here, the
# same way the EXIT trap does, and carry on.
LEFTOVER_KEYCHAIN="$HOME/Library/Keychains/fastlane_tmp_keychain"
if [[ -e "$LEFTOVER_KEYCHAIN" || -e "$LEFTOVER_KEYCHAIN-db" ]]; then
  security delete-keychain "$LEFTOVER_KEYCHAIN" >/dev/null 2>&1 || true
  if [[ -e "$LEFTOVER_KEYCHAIN" || -e "$LEFTOVER_KEYCHAIN-db" ]]; then
    rm -f "$LEFTOVER_KEYCHAIN" "$LEFTOVER_KEYCHAIN-db"
  fi
  echo "removed fastlane's leftover temporary keychain"
fi
restore_default_keychain() {
  local rc=$? current
  current="$(security default-keychain 2>/dev/null | sed -E 's/^[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/')" || current=unreadable
  if [[ "$current" != "$EXPECTED_DEFAULT_KEYCHAIN" ]]; then
    if security default-keychain -s "$EXPECTED_DEFAULT_KEYCHAIN" >/dev/null 2>&1; then
      echo "the default keychain changed during this step ($EXPECTED_DEFAULT_KEYCHAIN -> $current); restored $EXPECTED_DEFAULT_KEYCHAIN"
    else
      echo "could not restore the default keychain to $EXPECTED_DEFAULT_KEYCHAIN (now: $current)"
    fi
    [[ $rc -eq 0 ]] && rc=1
  fi
  # A restore that claims success but did not take is a failure too: the next
  # step would sign against whatever this one left as the default.
  local now
  now="$(security default-keychain 2>/dev/null | sed -E 's/^[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/')" || now=unreadable
  if [[ "$now" != "$EXPECTED_DEFAULT_KEYCHAIN" ]]; then
    echo "the default keychain is still not $EXPECTED_DEFAULT_KEYCHAIN (now: $now)"
    [[ $rc -eq 0 ]] && rc=1
  fi
  # A cancelled or killed run leaves fastlane's temporary keychain behind on
  # disk and in the search list (the Fastfile handlers never ran), and the
  # next run's setup_ci then unlocks that leftover with the wrong password
  # and fails with exit 51. Remove it here so the next run starts clean.
  # Only when the default is genuinely back on the real keychain: if the
  # default IS the temporary keychain (a failed restore), deleting its file
  # leaves the machine with no default keychain at all, and the next run's
  # start guard refuses with a clear message instead.
  local leftover="$HOME/Library/Keychains/fastlane_tmp_keychain"
  if [[ "$now" != "$EXPECTED_DEFAULT_KEYCHAIN" ]]; then
    [[ -e "$leftover" || -e "$leftover-db" ]] && echo "leaving fastlane's temporary keychain in place: it is still the default keychain"
  elif [[ -e "$leftover" || -e "$leftover-db" ]]; then
    security delete-keychain "$leftover" >/dev/null 2>&1 || true
    if [[ -e "$leftover" || -e "$leftover-db" ]]; then
      rm -f "$leftover" "$leftover-db"
      echo "removed fastlane's leftover temporary keychain"
    fi
  fi
  exit "$rc"
}
trap restore_default_keychain EXIT

assert_toolchain() {
  local want_xcode want_ruby out
  want_xcode="$(sed -E 's/^~> ?//' .xcode-version)"
  out="$(xcodebuild -version)"
  grep -q "Xcode $want_xcode" <<< "$out" || {
    echo "expected Xcode $want_xcode (from .xcode-version), got: $out"; return 1; }
  want_ruby="$(cat .ruby-version)"
  out="$(ruby --version)"
  grep -q "$want_ruby" <<< "$out" || {
    echo "expected Ruby $want_ruby (from .ruby-version), got: $out"; return 1; }
}

# Inputs the archive needs that a fresh checkout does not carry. Each is
# created here rather than assumed present: the sibling job builds them into
# its own checkout, and this step runs in a different one.
# A release archive must carry SHAPE-CORRECT credentials; whether each value is
# populated is a provisioning call, not a build gate — the beta-feature audit of
# the template found every credential optional, and the app hides or degrades
# the feature cleanly when a value is blank, so a credentials-less beta runs.
# The guard checks SHAPE only, identically for both sources (a local
# LocalApiCredentials.swift wins in the build phase; otherwise
# scripts/build-phases/generate-credentials.sh generates from
# CREDENTIALS_JSON_PATH — config/PocketCasts.base.xcconfig — on an internal
# contributor's machine): every template key present, every value a string,
# no unreplaced %{placeholder}, no whitespace-only value. Blank (`""`) is fine;
# whitespace-only is refused as a provisioning typo — the app gates on
# `isEmpty`, which a `" "` defeats, so the feature would surface broken.
# `replace_secrets.rb` does `line % secrets`, so a missing key raises KeyError
# deep inside the build phase; a non-string (`null`, `false`) interpolates ""
# or "false", landing in the build as a bogus literal.
# `timestamp` is supplied by the script itself, not by the secrets file.
assert_complete_secrets() {
  local json="$1" tpl=podcasts/Credentials/ApiCredentials.tpl
  python3 - "$json" "$tpl" <<'PYSECRETS'
import json, re, sys
json_path, tpl_path = sys.argv[1], sys.argv[2]
try:
    secrets = json.load(open(json_path))
except Exception as e:
    print(f"{json_path} is not readable JSON: {e}")
    sys.exit(1)
if not isinstance(secrets, dict):
    print(f"{json_path} must be a JSON object of credentials")
    sys.exit(1)
# Match any placeholder Ruby would substitute, not just lowercase names: a key
# with a digit or capital must not escape the check.
keys = set(re.findall(r'%\{([^}]*)\}', open(tpl_path).read())) - {'timestamp'}
missing = sorted(k for k in keys if k not in secrets)
# A credential is a STRING — empty is fine, a wrong type is not. `null`
# interpolates to "" and `false` to "false" in Ruby, and str(None) == "None"
# would pass a truthiness check, so the TYPE is what the check pins.
wrong_type = sorted(k for k in keys
                    if k in secrets and not isinstance(secrets[k], str))
# Exactly "" is the audited blank; " " defeats the app's isEmpty gate, so it
# is a provisioning typo, not a deliberate blank.
whitespace = sorted(k for k in keys
                    if k in secrets and isinstance(secrets[k], str)
                    and secrets[k] != "" and secrets[k].strip() == "")
if missing or wrong_type or whitespace:
    if missing:
        print(f"{json_path} is missing credentials: {', '.join(missing)}")
    if wrong_type:
        print(f"{json_path} has non-string credentials: {', '.join(wrong_type)}")
    if whitespace:
        print(f"{json_path} has whitespace-only credentials: {', '.join(whitespace)}")
    print("refusing to archive a build that would fail or misbehave")
    sys.exit(1)
PYSECRETS
}

assert_real_credentials() {
  local f=podcasts/Credentials/LocalApiCredentials.swift
  local json="$BETA_SECRETS_DIR/pocket_casts_credentials.json"
  if [[ -f "$f" ]]; then
    # One rule with the JSON source: blanks are fine, an unreplaced %{…}
    # placeholder is the stub shape the build phase must never ship, and a
    # whitespace-only value defeats the app's isEmpty gate. The template's
    # only string literals are the credential values, so neither pattern can
    # match anything else in the file.
    if grep -qE '"%\{[^}]*\}"' "$f"; then
      echo "$f holds unreplaced placeholder credentials; refusing to archive a build that would misbehave"
      return 1
    fi
    # Swift escape forms (`"\t"`, `"\u{00A0}"`) read back non-empty at
    # runtime, so the raw-text grep refuses them as whitespace-only too.
    if grep -qE '"[[:space:]]+"' "$f" || grep -qE '"\\(t|r|n|u\{[0-9A-Fa-f]+\})"' "$f"; then
      echo "$f holds whitespace-only credentials; refusing to archive a build that would misbehave"
      return 1
    fi
    return 0
  fi
  if [[ -r "$json" ]]; then
    assert_complete_secrets "$json" || return 1
    return 0
  fi
  echo "missing $f (or $json): a beta archive needs a credentials file to shape-check, not an absent one"
  return 1
}

# Where the beta's secrets live: derived from the ONE definition the builds
# use, the SECRETS_DIR line in PocketCasts.base.xcconfig. No Release override
# exists: the preflight checks the file at exactly the directory the archive
# reads, so a second path cannot drift back in. (Debug has its own SECRETS_DIR
# override in PocketCasts.debug.xcconfig — staging secrets — but the beta
# archives Release and greps the base file only.) The remainder after $(HOME)
# resolves against this run's HOME, exactly as the build resolves it. A line
# the script cannot parse is a stopped pipeline, not a quiet fall-back to bare
# $HOME.
remainder="$(sed -nE 's/^SECRETS_DIR = \$\(HOME\)(.*)$/\1/p' config/PocketCasts.base.xcconfig)"
if [[ -z "$remainder" ]]; then
  echo "cannot read the secrets directory: SECRETS_DIR in config/PocketCasts.base.xcconfig is not the expected 'SECRETS_DIR = \$(HOME)/...' line" >&2
  exit 1
fi
BETA_SECRETS_DIR="$HOME$remainder"
export BETA_SECRETS_DIR

prepare_inputs() {
  if [[ ! -d ThirdParty/llama-cpp-build/ios-device/lfm ]]; then
    "${LLAMA_BUILD_SCRIPT:-./scripts/build-llama-ios.sh}"
  fi
  # Gems live in a bundle path (default vendor/bundle, .bundle/config), so
  # `fastlane` is never on PATH here: check the bundle rather than a global
  # binary, and install only
  # when something is actually missing.
  # A Buildkite checkout is clean, so vendor/bundle is wiped with it and a
  # plain `bundle install` re-fetches every gem on every build — one beta
  # step lost an hour to that with its output suppressed by --quiet. Point
  # the bundle at a persistent directory the agent sets (AURIS_BUNDLE_PATH
  # in the environment hook); the default keeps local runs inside the repo.
  # Without --quiet a slow install shows its progress in the step log.
  # The repo's checked-out `.bundle/config` sets `BUNDLE_PATH` to a folder
  # inside the checkout, and a repo-local config beats the `BUNDLE_PATH` env
  # var — so pointing the env var at a persistent directory alone left
  # Bundler installing into `vendor/bundle` and wiping it with the checkout
  # (exactly what BK 676/688 lost an hour to). When a persistent path is
  # configured, `BUNDLE_APP_CONFIG` repoints Bundler's config at a directory
  # derived FROM the repo's file so CI keeps running exactly what developers
  # run: copy it verbatim and replace only the `BUNDLE_PATH` line. The config
  # dir is a SIBLING of the gem root (`${AURIS_BUNDLE_PATH}-config`), so
  # wiping the gems cannot take the config with it. The repo dev setup (no
  # AURIS_BUNDLE_PATH) is unchanged.
  if [[ -n "${AURIS_BUNDLE_PATH:-}" ]]; then
    local bundle_config_dir="${AURIS_BUNDLE_PATH}-config"
    mkdir -p "$bundle_config_dir"
    if [[ -f .bundle/config ]]; then
      sed "s|^BUNDLE_PATH:.*|BUNDLE_PATH: \"$AURIS_BUNDLE_PATH\"|" .bundle/config > "$bundle_config_dir/config"
    else
      printf -- '---\nBUNDLE_PATH: "%s"\n' "$AURIS_BUNDLE_PATH" > "$bundle_config_dir/config"
    fi
    export BUNDLE_APP_CONFIG="$bundle_config_dir"
  else
    export BUNDLE_PATH="vendor/bundle"
  fi
  bundle check >/dev/null 2>&1 || bundle install
}

# The signing key is checked FIRST, before any input preparation: a cold
# checkout must not spend a full llama.cpp build and gem install discovering
# that the agent has no key.
assert_signing_env() {
  fail=0
  for v in APP_STORE_CONNECT_API_KEY_KEY_ID APP_STORE_CONNECT_API_KEY_ISSUER_ID APP_STORE_CONNECT_API_KEY_KEY; do
    [[ -n "${!v:-}" ]] || { echo "missing env: $v"; fail=1; }
  done
  return "$fail"
}

# PROVENANCE, not a label. `build.branch == "main"` in the pipeline compares a
# NAME, and this repository is public: anyone can push a branch called `main`,
# or open a pull request whose build carries that label. A name is not evidence
# of where a commit came from, so it must not be the only thing standing between
# an unreviewed checkout and the App Store Connect signing key.
#
# The check is ancestry: the checked-out commit must be reachable from the
# server's main. It runs BEFORE any key is read, and fails CLOSED — a fetch that
# cannot complete is a refusal, not a pass, because "could not verify" is not
# "verified".
assert_on_main() {
  local root
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "not a git checkout: refusing to sign a build whose provenance cannot be established"
    return 1
  }
  # A dropped connection used to waste the whole upload: a fetch failure is a
  # refusal (this stays fail-CLOSED below), so the fetch retries up to 3
  # attempts before giving up. git's stderr stays in the log because it says
  # WHY the fetch failed (DNS, timeout, auth), and it is redacted below in
  # code, so the guarantee does not depend on today's origin URL.
  local attempt err fetched="" max_attempts=3
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    if err="$(git -C "$root" fetch origin main 2>&1)"; then
      fetched=1
      break
    fi
    # Redact anything before the @ of an URL before printing: one expression
    # covers both user@host and user:password@host, because user and password
    # are the same character class up to the @.
    err="$(printf '%s\n' "$err" | sed -E 's#(https?://)[^/@[:space:]]+@#\1***@#g')"
    printf 'git fetch attempt %d/%d failed:\n%s\n' "$attempt" "$max_attempts" "$err"
    [[ "$attempt" -lt "$max_attempts" ]] && sleep 5
  done
  if [[ -z "$fetched" ]]; then
    echo "cannot fetch origin/main: refusing to sign a build whose provenance cannot be verified"
    return 1
  fi
  if ! git -C "$root" merge-base --is-ancestor HEAD FETCH_HEAD 2>/dev/null; then
    echo "this checkout is not on main: refusing to read the signing key for an unreviewed commit"
    return 1
  fi
}

preflight() {
  assert_on_main || return 1
  assert_signing_env || return 1
  [[ -d ThirdParty/llama-cpp-build/ios-device/lfm ]] || { echo "device llama build missing"; return 1; }
  echo "auris-beta-upload: preflight OK"
}

if [[ "${1:-}" == "--check" ]]; then
  preflight
  exit "$?"
fi

: "${BUILDKITE_BUILD_NUMBER:?must run under Buildkite}"
assert_on_main
assert_signing_env
assert_toolchain
assert_real_credentials
prepare_inputs
preflight

bundle exec fastlane auris_beta_build build_number:"$BUILDKITE_BUILD_NUMBER"

# The archived Release artifact is what ships: assert exactly what it is and
# that it carries no debug-log uploader (arch/ios.md build variants,
# debug-log-upload.md), before anything leaves for TestFlight.
bash "$ROOT/.buildkite/lib/release-artifact-check.sh" artifacts/auris.xcarchive

# Publishing to TestFlight follows the archive on the same run: a green
# main build reaches testers, and the build number keeps successive
# uploads from colliding. The pipeline only schedules this step on main
# after a green build-and-test, so this script never uploads from a PR.
bundle exec fastlane auris_beta_upload
