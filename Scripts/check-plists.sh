#!/bin/bash
set -euo pipefail

info=$1
daemon=$2
id=software.ato.Fanato

# macOS Bash 3.2 can continue after a failed [[ ... ]] even with errexit.
check_string() {
    local actual
    actual=$(plutil -extract "$2" raw -expect string "$1") || exit 1
    if [[ $actual != "$3" ]]; then
        echo "$1: expected $2 to be $3, found $actual" >&2
        exit 1
    fi
}

plutil -lint "$info" "$daemon"
check_string "$info" CFBundleIdentifier "$id"
check_string "$daemon" Label "$id.Helper"
check_string "$daemon" BundleProgram "Contents/Library/LaunchServices/$id.Helper"
# Escape literal dots in the service name within plutil's key path.
plutil -extract 'MachServices.software\.ato\.Fanato\.Helper' raw -expect bool "$daemon" | grep -qx true ||
    { echo "Mach service $id.Helper must be Boolean true" >&2; exit 1; }
