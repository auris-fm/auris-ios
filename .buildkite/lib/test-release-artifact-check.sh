#!/bin/bash
# Self-test for release-artifact-check.sh (the beta archive gate).
#
# The check is only worth trusting if it can fail. Each control builds a fake
# .app bundle — correct except for one poisoned value — and asserts the check
# rejects it; a faithful bundle passes. The fake is ad-hoc signed so the
# entitlements read works the same way it does on the real archive.

set -uo pipefail
cd "$(dirname "$0")/../.."

CHECK=.buildkite/lib/release-artifact-check.sh
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Each control is a real archive layout: <archive>/Products/<name>.app, the
# same shape the check is pointed at in the beta step.
make_app() { # make_app <archive_dir> <app_name> <bundle_id> <display_name> <app_group> [route_string] [symbol_name] [rodata_string]
	local archive="$1" appname="$2" id="$3" name="$4" group="$5" route="${6:-}"
	mkdir -p "$archive/Products/$appname.app"
	local dir="$archive/Products/$appname.app"
	cat > "$dir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>$id</string>
	<key>CFBundleDisplayName</key><string>$name</string>
	<key>CFBundleExecutable</key><string>auris</string>
</dict>
</plist>
PLIST
	# A real Mach-O: the signature must land on it, and a poison string must be
	# part of the code so `strings` sees it the way it would in a real binary.
		symbol_src=""
	if [ -n "${7:-}" ]; then
		symbol_src="int $7(void) { return 0; }"
	fi
	rodata_src=""
	if [ -n "${8:-}" ]; then
		rodata_src="const char *meta = \"$8\";"
	fi
	cc -o "$dir/auris" -x c - <<CC
const char *route = "${route}";
$symbol_src
$rodata_src
int main(void) { return route[0] == 'x' ? 1 : 0; }
CC
	cat > "$dir/entitlements.plist" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>com.apple.security.application-groups</key>
	<array><string>$group</string></array>
</dict>
</plist>
ENT
	# Bundle-level ad-hoc signing drops the entitlements blob on this OS, so the
	# signature that carries them is put on the main executable itself — the same
	# blob the check's executable fallback reads.
	codesign -s - --force --entitlements "$dir/entitlements.plist" "$dir/auris" >/dev/null 2>&1

	# The embedded App Clip lives in AppClips/, the way the project embeds it.
	local clip="$dir/AppClips/AurisClip.app"
	mkdir -p "$clip"
	cat > "$clip/Info.plist" <<CLIP
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>fm.auris.Clip</string>
	<key>CFBundleExecutable</key><string>clip</string>
	<key>AurisAppGroup</key><string>group.fm.auris</string>
</dict>
</plist>
CLIP
	cc -o "$clip/clip" -x c - <<CC2
int main(void) { return 0; }
CC2
	cat > "$clip/parent.plist" <<PARENT
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>com.apple.developer.parent-application-identifiers</key>
	<array><string>TEAMID1234.fm.auris</string></array>
</dict>
</plist>
PARENT
	codesign -s - --force --entitlements "$clip/parent.plist" "$clip/clip" >/dev/null 2>&1

	# A share extension alongside it, also carrying the key: every embedded
	# bundle that links SharedConstants must carry AurisAppGroup.
	local share="$dir/PlugIns/Share.appex"
	mkdir -p "$share"
	cat > "$share/Info.plist" <<SHARE
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>fm.auris.Share</string>
	<key>CFBundleExecutable</key><string>share</string>
	<key>AurisAppGroup</key><string>group.fm.auris</string>
</dict>
</plist>
SHARE
	cc -o "$share/share" -x c - <<'CC3'
int main(void) { return 0; }
CC3
}

# remove the key from one embedded bundle, so the missing-key control can reuse the faithful app
strip_embedded_key() { # strip_embedded_key <archive> <bundle name>
	local app
	app="$(find "$1/Products" -maxdepth 2 -name '*.app' -print -quit)"
	plutil -remove AurisAppGroup "$app/PlugIns/$2/Info.plist" >/dev/null
}

expect_pass() {
	if bash "$CHECK" "$1" >/dev/null 2>&1; then
		echo "PASS: $2"
	else
		echo "FAIL: $2 (expected clean, was rejected)"
		exit 1
	fi
}

expect_fail() {
	if bash "$CHECK" "$1" >/dev/null 2>&1; then
		echo "FAIL: $2 (expected rejection, passed)"
		exit 1
	else
		echo "PASS: $2"
	fi
}

# Control 1: the staging leak, the exact trap the check exists for — the
# bundle id CONTAINS fm.auris, so a substring check would pass it.
make_app "$WORK/staging.xcarchive" staging fm.auris.debug "Auris Staging" group.fm.auris.debug
expect_fail "$WORK/staging.xcarchive" "staging bundle id and name are rejected"

# Control 2: wrong app group.
make_app "$WORK/group.xcarchive" group fm.auris Auris group.fm.auris.prototype
expect_fail "$WORK/group.xcarchive" "a wrong app group is rejected"

# Control 3: the debug-log route in the binary.
make_app "$WORK/route.xcarchive" route fm.auris Auris group.fm.auris "/api/v1/debug/logs"
expect_fail "$WORK/route.xcarchive" "a binary carrying the debug-log route is rejected"

# Control 4: the staging host in the binary.
make_app "$WORK/host.xcarchive" host fm.auris Auris group.fm.auris "https://api-staging.auris.fm"
expect_fail "$WORK/host.xcarchive" "a binary carrying the staging host is rejected"

# Control 5: an embedded bundle without the AurisAppGroup key is rejected — it
# would fall out of the app group silently.
make_app "$WORK/nokey.xcarchive" nokey fm.auris Auris group.fm.auris
strip_embedded_key "$WORK/nokey.xcarchive" Share.appex
expect_fail "$WORK/nokey.xcarchive" "an embedded bundle missing the app-group key is rejected"

# Control 6: an embedded bundle with a WRONG app group is rejected too.
make_app "$WORK/wrongkey.xcarchive" wrongkey fm.auris Auris group.fm.auris
wrongkey_app="$(find "$WORK/wrongkey.xcarchive/Products" -maxdepth 2 -name '*.app' -print -quit)"
plutil -replace AurisAppGroup -string group.fm.auris.prototype "$wrongkey_app/PlugIns/Share.appex/Info.plist" >/dev/null
expect_fail "$WORK/wrongkey.xcarchive" "an embedded bundle with a wrong app group is rejected"

# Control 7: an unsigned bundle cannot vouch for its entitlements.
make_app "$WORK/unsigned.xcarchive" unsigned fm.auris Auris group.fm.auris
codesign --remove-signature "$WORK/unsigned.xcarchive/Products/unsigned.app/auris"
expect_fail "$WORK/unsigned.xcarchive" "an unsigned bundle is rejected"

# Control 5b: a staging log-sink symbol in the release binary. The sink and redactor are
# compiled out (`#if STAGING`), so the check greps nm, not just the route string.
make_app "$WORK/symbol.xcarchive" symbol fm.auris Auris group.fm.auris "" "DebugLogSink_unused"
expect_fail "$WORK/symbol.xcarchive" "a binary carrying a staging log-sink symbol is rejected"

# Control 5c: only the mangled Swift type name in the metadata strings — what a stripped
# release binary shows when the type survived. No symbol carries the name.
make_app "$WORK/rodata.xcarchive" rodata fm.auris Auris group.fm.auris "" "" '_$s8podcasts12DebugLogSinkC'
expect_fail "$WORK/rodata.xcarchive" "a binary carrying the mangled log-sink name is rejected"

# Control 6: a faithful release bundle passes.
make_app "$WORK/clean.xcarchive" clean fm.auris Auris group.fm.auris
expect_pass "$WORK/clean.xcarchive" "a faithful release bundle passes"

# Control 7: no archive at all.
expect_fail "$WORK/does-not-exist.xcarchive" "a missing archive is rejected"

echo "release-artifact-check self-test passed"
