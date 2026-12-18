#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
info=Info.plist
daemon=software.ato.Fanato.Helper.plist
Scripts/check-plists.sh "Resources/$info" "Resources/$daemon"

expect_rejection() {
    cp "Resources/$info" "Resources/$daemon" "$work/"
    plutil -replace "$2" "${3:--string}" "${4:-invalid}" "$work/$1"
    if Scripts/check-plists.sh "$work/$info" "$work/$daemon" > "$work/log" 2>&1; then
        echo "Accepted invalid $2" >&2
        exit 1
    fi
    grep -q "$2" "$work/log" || { cat "$work/log"; exit 1; }
    echo "Rejected invalid $2"
}

expect_rejection "$info" CFBundleIdentifier
expect_rejection "$info" SUFeedURL
expect_rejection "$info" SUPublicEDKey
expect_rejection "$info" SURequireSignedFeed -bool false
expect_rejection "$info" SURequireFeedBundleIdentifier -bool false
expect_rejection "$info" SUVerifyUpdateBeforeExtraction -bool false
expect_rejection "$info" SUSignedFeedFailureExpirationInterval -integer 60
expect_rejection "$info" SUEnableAutomaticChecks -bool true
expect_rejection "$daemon" Label
expect_rejection "$daemon" BundleProgram

cp "Resources/$info" "Resources/$daemon" "$work/"
plutil -replace 'MachServices.software\.ato\.Fanato\.Helper' -string true "$work/$daemon"
if Scripts/check-plists.sh "$work/$info" "$work/$daemon" > "$work/log" 2>&1; then
    echo 'Accepted string true for Mach service' >&2
    exit 1
fi
grep -q 'Mach service' "$work/log" || { cat "$work/log"; exit 1; }
echo 'Rejected string true for Mach service'
