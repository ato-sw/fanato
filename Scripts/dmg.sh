#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

fail() {
    echo "$*" >&2
    exit 1
}

mode=release
if [[ ${1:-} == --preview ]]; then
    mode=preview
    shift
fi
[[ $# == 1 && $1 =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
    fail 'Expected one tag vX.Y.Z'
version=${1#v}
id=software.ato.Fanato
if [[ $mode == release ]]; then
    output=dist
    name=Fanato-$1.dmg
    [[ ${SIGNING_IDENTITY:-} == "Developer ID Application: "*" (99PB6Z8PHR)" ]] ||
        fail 'Ato Developer ID Application identity required'
    requirement=' and anchor apple generic and certificate leaf[subject.OU] = "99PB6Z8PHR"'
    requirement+=' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    sign=(--sign "$SIGNING_IDENTITY" --timestamp)
    if [[ -n ${SIGNING_KEYCHAIN:-} ]]; then
        sign+=(--keychain "$SIGNING_KEYCHAIN")
    fi
else
    echo 'Local preview only. Do not distribute this image.' >&2
    output=dist/preview
    name=Fanato-$1-preview.dmg
    requirement=''
    sign=(--sign - --timestamp=none)
fi

verify_app() {
    local app=$1 info=$1/Contents/Info.plist actual build helper apps expected
    local framework=$1/Contents/Frameworks/Sparkle.framework
    helper="$app/Contents/Library/LaunchServices/$id.Helper"
    actual=$(plutil -extract CFBundleShortVersionString raw -expect string "$info")
    [[ $actual == "$version" ]] || fail "Expected app version $version, found $actual"
    build=$(plutil -extract CFBundleVersion raw -expect string "$info")
    [[ $build =~ ^[1-9][0-9]*$ ]] || fail "Invalid build number $build"
    expected=${FANATO_BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-}}
    if [[ -n $expected && $build != "$expected" ]]; then
        fail "Expected build $expected, found $build"
    fi
    # Sparkle ships one updater and a symlink to it. Reject every other .app.
    apps=$(find "$app" -iname '*.app' ! -path "$app" ! -path "$framework/Updater.app" \
        ! -path "$framework/Versions/B/Updater.app")
    [[ -z $apps && $(readlink "$framework/Updater.app") == Versions/Current/Updater.app &&
        $(readlink "$framework/Versions/Current") == B && ! -L $framework/Versions/B/Updater.app ]] ||
        fail 'Unexpected nested app'
    codesign --verify --strict -R="identifier \"org.sparkle-project.Sparkle.Updater\"$requirement" "$framework/Updater.app"
    codesign --verify --strict -R="identifier \"$id.Helper\"$requirement" "$helper"
    codesign --verify --deep --strict -R="identifier \"$id\"$requirement" "$app"
    if [[ $mode == release ]]; then
        xcrun stapler validate "$app"
    fi
}

app=$output/Fanato.app
verify_app "$app"
stage=$(mktemp -d "$PWD/$output/image.XXXXXXXX")
mounted=false
cleanup() {
    if $mounted; then
        hdiutil detach "$stage/mount" || exit 1
    fi
    rm -rf "$stage"
}
trap cleanup EXIT

# Only these two items go on the volume, even if dist contains other builds.
mkdir "$stage/root"
ditto "$app" "$stage/root/Fanato.app"
ln -s /Applications "$stage/root/Applications"
image=$stage/$name
hdiutil create -volname Fanato -fs HFS+ -srcfolder "$stage/root" -format UDZO "$image"
codesign "${sign[@]}" --identifier "$id.dmg" "$image"
codesign --verify --strict -R="identifier \"$id.dmg\"$requirement" "$image"
hdiutil verify -nocache "$image"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$stage/mount" "$image"
mounted=true
[[ $(readlink "$stage/mount/Applications") == /Applications ]] || fail 'Invalid Applications link'
verify_app "$stage/mount/Fanato.app"
hdiutil detach "$stage/mount"
mounted=false

mv "$image" "$output/$name"
# The release workflow hashes the final DMG after Apple staples its ticket.
if [[ $mode == preview ]]; then
    (cd "$output" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
fi
echo "Built $output/$name"
