#!/usr/bin/env bash
# Writes a faithful release xcarchive fixture for the beta-upload self-test:
# the app plus its App Clip (with the parent-id entitlement) and a widget
# extension, every bundle carrying the app-group key and signed, so the
# release gate exercises its real checks. $1 is the artifacts directory; $2
# overrides the app group — pass the staging group to make the gate reject it.
set -euo pipefail
artifacts="$1"
group="${2:-group.fm.auris}"

app="$artifacts/auris.xcarchive/Products/Auris.app"
mkdir -p "$app/AppClips/AurisClip.app" "$app/PlugIns/AurisWidgets.appex"

cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>fm.auris</string>
<key>CFBundleDisplayName</key><string>Auris</string>
<key>CFBundleExecutable</key><string>auris</string>
<key>AurisAppGroup</key><string>$group</string>
</dict></plist>
PLIST
cat > "$app/entitlements.plist" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.security.application-groups</key>
<array><string>$group</string></array>
</dict></plist>
ENT
printf 'int main(void) { return 0; }\n' | cc -o "$app/auris" -x c -
codesign --force --sign - --entitlements "$app/entitlements.plist" "$app/auris"

cat > "$app/AppClips/AurisClip.app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>fm.auris.Clip</string>
<key>CFBundleDisplayName</key><string>Auris Clip</string>
<key>CFBundleExecutable</key><string>auris-clip</string>
<key>AurisAppGroup</key><string>$group</string>
</dict></plist>
PLIST
cat > "$app/AppClips/AurisClip.app/clip-ent.plist" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.security.application-groups</key>
<array><string>$group</string></array>
<key>com.apple.developer.parent-application-identifiers</key>
<array><string>TEAMID.fm.auris</string></array>
</dict></plist>
ENT
printf 'int main(void) { return 0; }\n' | cc -o "$app/AppClips/AurisClip.app/auris-clip" -x c -
codesign --force --sign - --entitlements "$app/AppClips/AurisClip.app/clip-ent.plist" "$app/AppClips/AurisClip.app/auris-clip"

cat > "$app/PlugIns/AurisWidgets.appex/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>fm.auris.AurisWidgets</string>
<key>CFBundleDisplayName</key><string>Auris Widgets</string>
<key>CFBundleExecutable</key><string>auris-widgets</string>
<key>AurisAppGroup</key><string>$group</string>
</dict></plist>
PLIST
printf 'int main(void) { return 0; }\n' | cc -o "$app/PlugIns/AurisWidgets.appex/auris-widgets" -x c -
codesign --force --sign - "$app/PlugIns/AurisWidgets.appex/auris-widgets"
