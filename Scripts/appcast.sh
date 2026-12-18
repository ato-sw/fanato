#!/bin/bash
set -euo pipefail

# Only Sparkle's signing tools should receive the private key, over stdin.
key=${SPARKLE_PRIVATE_KEY:-}
if [[ ${CI:-} == true || -n ${SPARKLE_PRIVATE_KEY+x} ]]; then
    : "${key:?Missing SPARKLE_PRIVATE_KEY}"
fi
unset SPARKLE_PRIVATE_KEY
cd "$(dirname "$0")/.."

fail() {
    echo "$*" >&2
    exit 1
}

[[ $# == 1 && $1 =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
    fail 'Expected one tag vX.Y.Z'
[[ ${FANATO_BUILD_NUMBER:-} =~ ^[1-9][0-9]*$ ]] || fail 'Expected a positive FANATO_BUILD_NUMBER'
id=software.ato.Fanato
dmg=Fanato-$1.dmg
prefix=https://github.com/ato-sw/fanato/releases/download/$1/
tools=.build/package/artifacts/sparkle/Sparkle/bin

# Signing must be the last step. Stapling changes the DMG bytes.
requirement=' and anchor apple generic and certificate leaf[subject.OU] = "99PB6Z8PHR"'
requirement+=' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
codesign --verify --strict -R="identifier \"$id.dmg\"$requirement" "dist/$dmg"
xcrun stapler validate "dist/$dmg"

sparkle() {
    local tool=$tools/$1
    shift
    if [[ -n $key ]]; then
        printf '%s\n' "$key" | "$tool" --ed-key-file - "$@"
    else
        "$tool" --account "$id" "$@"
    fi
}

# Give generate_appcast only this image, with no previous feed or delta archives.
stage=$(mktemp -d "$PWD/dist/appcast.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ln "dist/$dmg" "$stage/$dmg"
feed=$stage/appcast.xml
sparkle generate_appcast --maximum-deltas 0 --download-url-prefix "$prefix" "$stage"
sparkle sign_update --verify "$feed"

# generate_appcast can succeed without signing the enclosure when its key
# differs from SUPublicEDKey in the archived app. Require both signatures.
xml() {
    xmllint --nonet --xpath "$1" "$feed"
}
signature=$(xml 'string(/rss/channel/item/enclosure/@*[name()="sparkle:edSignature"])')
[[ -n $signature ]] || fail 'Unsigned DMG. Check the signing key against SUPublicEDKey.'
sparkle sign_update --verify "dist/$dmg" "$signature"
length=$(stat -f %z "dist/$dmg")
valid=$(xml "boolean(/rss/channel[
    *[name()='sparkle:bundleIdentifier']='$id' and count(item)=1 and
    item/*[name()='sparkle:version']='$FANATO_BUILD_NUMBER' and
    item/*[name()='sparkle:shortVersionString']='${1#v}' and
    count(item/enclosure)=1 and item/enclosure[@url='$prefix$dmg' and @length='$length']
])")
[[ $valid == true ]] || fail "Unexpected appcast metadata for $dmg build $FANATO_BUILD_NUMBER"
mv "$feed" dist/appcast.xml
echo 'Verified DMG and feed signatures. Built dist/appcast.xml'
