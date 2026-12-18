#!/bin/bash
set -euo pipefail

info=$1
daemon=$2
id=software.ato.Fanato

# macOS Bash 3.2 can continue after a failed [[ ... ]] even with errexit.
check_value() {
    local actual
    actual=$(plutil -extract "$2" raw -expect "${4:-string}" "$1") || exit 1
    if [[ $actual != "$3" ]]; then
        echo "$1: expected $2 to be $3, found $actual" >&2
        exit 1
    fi
}

plutil -lint "$info" "$daemon"
check_value "$info" CFBundleIdentifier "$id"
check_value "$info" SUFeedURL https://github.com/ato-sw/fanato/releases/latest/download/appcast.xml
plutil -extract SUPublicEDKey raw -expect string "$info" | grep -Eq '^[A-Za-z0-9+/]{43}=$' ||
    { echo 'Invalid SUPublicEDKey' >&2; exit 1; }
for key in SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction; do
    check_value "$info" "$key" true bool
done
check_value "$info" SUSignedFeedFailureExpirationInterval 0 integer
for key in SUAllowsKeyRotationBeforeExtraction SUAllowsPackageUpdates SUEnableAutomaticChecks \
    SUAutomaticallyUpdate SUAllowsAutomaticUpdates SUEnableSystemProfiling; do
    check_value "$info" "$key" false bool
done
check_value "$daemon" Label "$id.Helper"
check_value "$daemon" BundleProgram "Contents/Library/LaunchServices/$id.Helper"
# Escape literal dots in the service name within plutil's key path.
plutil -extract 'MachServices.software\.ato\.Fanato\.Helper' raw -expect bool "$daemon" | grep -qx true ||
    { echo "Mach service $id.Helper must be Boolean true" >&2; exit 1; }
