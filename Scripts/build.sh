#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

identity=${SIGNING_IDENTITY:--}
version=0.0.0
build_number=${GITHUB_RUN_NUMBER-1}
[[ $build_number =~ ^[1-9][0-9]*$ ]] ||
    { echo 'Expected a positive decimal build number' >&2; exit 1; }

mode=local
output=dist
if [[ ${1:-} == --preview ]]; then
    mode=preview
    output=dist/preview
    shift
elif [[ $# -gt 0 ]]; then
    mode=release
fi
if [[ $mode != local ]]; then
    [[ $# == 1 && $1 =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
        { echo 'Expected one tag vX.Y.Z' >&2; exit 1; }
    version=${1#v}
fi

sign=(--force --options runtime --sign "$identity")
requirement=''
if [[ $mode == release ]]; then
    [[ $identity == "Developer ID Application: "*" (99PB6Z8PHR)" ]] ||
        { echo 'Ato Developer ID Application identity required' >&2; exit 1; }
    requirement=' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    sign+=(--timestamp)
    if [[ -n ${SIGNING_KEYCHAIN:-} ]]; then
        sign+=(--keychain "$SIGNING_KEYCHAIN")
    fi
else
    sign+=(--timestamp=none)
    if [[ $mode == preview && $identity != - ]]; then
        requirement=' and certificate leaf[subject.CN] = "Apple Development: "*'
    fi
fi
if [[ $identity != - ]]; then
    requirement=' and anchor apple generic and certificate leaf[subject.OU] = "99PB6Z8PHR"'"$requirement"
fi

if [[ -n ${SIGNING_KEYCHAIN:-} ]]; then
    # CI compiles before exposing the signing identity.
    bin=${FANATO_BIN_DIR:?Missing compiled release binaries}
else
    bin=$(Scripts/compile.sh)
fi

mkdir -p "$output"
stage=$(mktemp -d "$output/package.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app=$stage/Fanato.app
contents=$app/Contents
id=software.ato.Fanato
helper=$contents/Library/LaunchServices/$id.Helper
daemon=$contents/Library/LaunchDaemons/$id.Helper.plist
info=$contents/Info.plist
mkdir -p "$contents"/{MacOS,Resources,Library/{LaunchDaemons,LaunchServices}}
install -m 755 "$bin/Fanato" "$contents/MacOS/Fanato"
install -m 755 "$bin/FanatoHelper" "$helper"
install -m 644 Resources/Info.plist "$info"
install -m 644 Resources/$id.Helper.plist "$daemon"
install -m 644 Artwork/Fanato.icns "$contents/Resources/"
plutil -replace CFBundleShortVersionString -string "$version" "$info"
plutil -replace CFBundleVersion -string "$build_number" "$info"
Scripts/check-plists.sh "$info" "$daemon"

codesign "${sign[@]}" --identifier "$id.Helper" "$helper"
codesign "${sign[@]}" "$app"
codesign --verify --strict -R="identifier \"$id.Helper\"$requirement" "$helper"
codesign --verify --deep --strict -R="identifier \"$id\"$requirement" "$app"
rm -rf "$output/Fanato.app"
mv "$app" "$output/"
echo "Built $output/Fanato.app"
