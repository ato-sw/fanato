#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

identity=${SIGNING_IDENTITY:--}
version=0.0.0
build_number=${FANATO_BUILD_NUMBER-${GITHUB_RUN_NUMBER-1}}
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
    : "${FANATO_BUILD_NUMBER:?Set FANATO_BUILD_NUMBER above the last published build}"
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
sparkle=.build/package/artifacts/sparkle/Sparkle
framework=$contents/Frameworks/Sparkle.framework
mkdir -p "$contents"/{MacOS,Resources,Frameworks,Library/{LaunchDaemons,LaunchServices}}
install -m 755 "$bin/Fanato" "$contents/MacOS/Fanato"
install -m 755 "$bin/FanatoHelper" "$helper"
# SwiftPM puts the framework next to the executable. The app uses Contents/Frameworks.
install_name_tool -rpath @loader_path @executable_path/../Frameworks "$contents/MacOS/Fanato"
otool -L "$contents/MacOS/Fanato" | grep -F '@rpath/Sparkle.framework/' >/dev/null
helper_links=$(otool -L "$helper")
[[ $helper_links != *Sparkle.framework* ]] ||
    { echo 'FanatoHelper must not link Sparkle' >&2; exit 1; }
ditto "$sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$framework"
install -m 644 "$sparkle/LICENSE" "$contents/Resources/Sparkle-LICENSE.txt"
install -m 644 Resources/Info.plist "$info"
install -m 644 Resources/$id.Helper.plist "$daemon"
install -m 644 Artwork/Fanato.icns "$contents/Resources/"
plutil -replace CFBundleShortVersionString -string "$version" "$info"
plutil -replace CFBundleVersion -string "$build_number" "$info"
Scripts/check-plists.sh "$info" "$daemon"

# Sign nested code first, with the app's identity and hardened runtime.
current=$framework/Versions/Current
codesign "${sign[@]}" "$current/XPCServices/Downloader.xpc"
codesign "${sign[@]}" "$current/XPCServices/Installer.xpc"
codesign "${sign[@]}" "$current/Autoupdate"
codesign "${sign[@]}" "$current/Updater.app"
codesign "${sign[@]}" "$framework"
codesign "${sign[@]}" --identifier "$id.Helper" "$helper"
if [[ $identity == - ]]; then
    # Hardened library validation requires matching Team IDs. Ad hoc signatures
    # have no Team ID, so only the local host runs without hardened runtime.
    codesign --force --sign - --timestamp=none "$app"
else
    codesign "${sign[@]}" "$app"
fi
codesign --verify --strict -R="identifier \"$id.Helper\"$requirement" "$helper"
codesign --verify --deep --strict -R="identifier \"$id\"$requirement" "$app"
rm -rf "$output/Fanato.app"
mv "$app" "$output/"
echo "Built $output/Fanato.app"
