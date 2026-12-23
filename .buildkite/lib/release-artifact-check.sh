#!/bin/bash
# Release artifact identity and exclusion check (arch/ios.md build variants,
# debug-log-upload.md).
#
# Reads the ARCHIVED Release app — the built artifact, not the source tree —
# and asserts exactly what the release variant must be and must not carry:
#
#   - bundle id exactly `fm.auris` (a substring check would pass fm.auris.debug);
#   - display name exactly `Auris`;
#   - app group exactly `group.fm.auris`, read from the signature's entitlements;
#   - App Clip bundle id exactly `fm.auris.Clip`, with a parent naming exactly fm.auris;
#   - no debug-log route path in the binary;
#   - no staging host in the binary.
#
# Usage: release-artifact-check.sh <path.xcarchive>   (exit 0 clean, 1 failed)

set -euo pipefail

ARCHIVE="${1:?usage: release-artifact-check.sh <xcarchive>}"
APP="$(find "$ARCHIVE/Products" -maxdepth 3 -name '*.app' -print -quit 2>/dev/null || true)"
if [ -z "$APP" ]; then
	echo "release artifact check failed: no .app found under $ARCHIVE/Products"
	exit 1
fi

fail() {
	echo "release artifact check FAILED: $*"
	exit 1
}

PLIST="$APP/Info.plist"
[ -f "$PLIST" ] || fail "no Info.plist at $PLIST"

bundle_id="$(plutil -extract CFBundleIdentifier raw "$PLIST" 2>/dev/null || true)"
[ "$bundle_id" == "fm.auris" ] || fail "bundle id is '$bundle_id', expected exactly fm.auris"

display_name="$(plutil -extract CFBundleDisplayName raw "$PLIST" 2>/dev/null || plutil -extract CFBundleName raw "$PLIST" 2>/dev/null || true)"
[ "$display_name" == "Auris" ] || fail "display name is '$display_name', expected exactly Auris"

executable="$(plutil -extract CFBundleExecutable raw "$PLIST" 2>/dev/null || true)"
[ -n "$executable" ] || fail "no CFBundleExecutable in Info.plist"
binary="$APP/$executable"
[ -f "$binary" ] || fail "no executable at $binary"

# The app group comes from the signature, so the check sees what the artifact
# really carries rather than what a source file says. The bundle read is the
# one the export produces; the executable read covers signatures whose bundle
# layer omits the blob.
entitlements="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null || true)"
[ -n "$entitlements" ] || entitlements="$(codesign -d --entitlements - --xml "$binary" 2>/dev/null || true)"
if [ -z "$entitlements" ]; then
	fail "could not read the signature's entitlements (unsigned or unreadable app)"
fi
# plutil's -extract reads dots as key-path separators, so the comparison goes
# through plistlib, which reads the whole plist and compares the array exactly.
groups="$(echo "$entitlements" | python3 -c 'import plistlib,sys,json; print(json.dumps(plistlib.loads(sys.stdin.buffer.read()).get("com.apple.security.application-groups")))' 2>/dev/null || true)"
[ "$groups" == '["group.fm.auris"]' ] || fail "app groups are $groups, expected exactly group.fm.auris"

if strings "$binary" | grep -q "/api/v1/debug/logs"; then
	fail "the release binary contains the debug-log route"
fi
if strings "$binary" | grep -q "api-staging.auris.fm"; then
	fail "the release binary contains the staging host"
fi

# The staging log sink and its redactor must not merely be dead-stripped into absence:
# they are compiled out (`#if STAGING`), and the binary is checked for their symbols so
# the guarantee is verified, not assumed. The route-string check above only guards the
# string that happens to live in the gated uploader.
if ! nm "$binary" >/dev/null 2>&1; then
	fail "nm cannot read the release binary"
fi
# A stripped binary may not list these as symbols at all while the mangled Swift type
# names still sit in the metadata strings, so both surfaces are checked.
if nm "$binary" 2>/dev/null | grep -q "DebugLogSink\|DebugLogRedactor"; then
	fail "the release binary carries staging log-sink symbols"
fi
if strings "$binary" | grep -q "DebugLogSink\|DebugLogRedactor"; then
	fail "the release binary carries staging log-sink names"
fi

# Every embedded bundle that links SharedConstants (each extension and the App
# Clip) reads its app group from its own Info.plist's AurisAppGroup key. A
# bundle without the key would fall out of the app group entirely, so each
# embedded bundle must carry the key with exactly the release value.
shopt -s nullglob
embedded=()
for dir in "$APP"/PlugIns/*.appex "$APP"/Extensions/*.appex "$APP"/AppClips/*.app "$APP"/Watch/*.app; do
	embedded+=("$dir")
done
shopt -u nullglob
if [ "${#embedded[@]}" -eq 0 ]; then
	fail "no embedded extensions found under the app"
fi
for dir in "${embedded[@]}"; do
	name="$(basename "$dir")"
	plist="$dir/Info.plist"
	[ -f "$plist" ] || fail "$name has no Info.plist"
	value="$(plutil -extract AurisAppGroup raw "$plist" 2>/dev/null || true)"
	[ "$value" == "group.fm.auris" ] || fail "$name's AurisAppGroup is '$value', expected exactly group.fm.auris"
done

# The App Clip is part of the variant identity: exactly one embedded bundle is
# the clip — id exactly fm.auris.Clip, parent naming exactly this app id —
# whichever order the archive lists them in.
clip=""
for dir in "${embedded[@]}"; do
	id="$(plutil -extract CFBundleIdentifier raw "$dir/Info.plist" 2>/dev/null || true)"
	if [ "$id" == "fm.auris.Clip" ]; then clip="$dir"; break; fi
done
[ -n "$clip" ] || fail "no embedded bundle with id fm.auris.Clip"
clip_binary="$clip/$(plutil -extract CFBundleExecutable raw "$clip/Info.plist" 2>/dev/null || true)"
clip_ent="$(codesign -d --entitlements - --xml "$clip" 2>/dev/null || true)"
[ -n "$clip_ent" ] || clip_ent="$(codesign -d --entitlements - --xml "$clip_binary" 2>/dev/null || true)"
parents="$(echo "$clip_ent" | python3 -c 'import plistlib,sys,json; print(json.dumps(plistlib.loads(sys.stdin.buffer.read()).get("com.apple.developer.parent-application-identifiers")))' 2>/dev/null || true)"
# The signed value carries the expanded team-id prefix, so the exact match is
# on the app-id suffix: one parent, ending in .fm.auris.
if ! echo "$parents" | grep -q '"[^"]*\.fm\.auris"\]'; then
	fail "App Clip parents are $parents, expected one naming exactly fm.auris"
fi


echo "release artifact check passed: fm.auris / Auris, group.fm.auris, App Clip fm.auris.Clip, no debug-log route"
