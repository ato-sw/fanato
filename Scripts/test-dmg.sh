#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Exercise the real bundle and image scripts without building, running or replacing Fanato.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{Scripts,Artwork,Resources,bin,dist/Fanato.app,.build/package/artifacts/sparkle}
cp Scripts/{build,check-plists,dmg,appcast}.sh "$work/Scripts/"
cp Resources/*.plist "$work/Resources/"
cp Artwork/Fanato.icns "$work/Artwork/"
[[ -x .build/artifacts/sparkle/Sparkle/bin/generate_appcast ]] || swift package resolve
ln -s "$PWD/.build/artifacts/sparkle/Sparkle" "$work/.build/package/artifacts/sparkle/Sparkle"
cd "$work"
unset SIGNING_IDENTITY SIGNING_KEYCHAIN FANATO_BUILD_NUMBER SPARKLE_PRIVATE_KEY
export GITHUB_RUN_NUMBER=42
printf '#!/bin/bash\necho bin\n' > Scripts/compile.sh
chmod +x Scripts/compile.sh
sparkle=.build/package/artifacts/sparkle/Sparkle
clang -arch arm64 -x c -o bin/FanatoHelper - <<<'int main(void) { return 0; }'
clang -arch arm64 -F "$sparkle/Sparkle.xcframework/macos-arm64_x86_64" -framework Sparkle \
    -Wl,-rpath,@loader_path -x c -o bin/Fanato - <<<'int main(void) { return 0; }'
# Public test vector, unrelated to any Keychain or release key.
test_key=$(printf 'Fanato packaging test' | openssl dgst -sha256 -binary | base64)
plutil -replace SUPublicEDKey -string '72UHi4bCFXjO6WYd+G7EWIrZi0gUUMAICOuVF/jR1DQ=' Resources/Info.plist
touch dist/Fanato.app/untouched

reject() {
    local message=$1
    shift
    if "$@" > log 2>&1; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
    grep -Fq "$message" log || { cat log >&2; exit 1; }
    echo "Rejected $*"
}

tag=v1.0.0
for script in Scripts/build.sh Scripts/dmg.sh; do
    reject 'Expected one tag' "$script" --preview
    reject 'Expected one tag' "$script" v01.0.0
    reject 'Expected one tag' "$script" --preview "$tag" extra
    reject 'Developer ID Application identity required' "$script" "$tag"
    reject 'Developer ID Application identity required' env SIGNING_IDENTITY='Developer ID Application: Example (OTHERTEAM1)' "$script" "$tag"
done
reject 'positive decimal build number' env GITHUB_RUN_NUMBER=00 Scripts/build.sh --preview "$tag"
reject 'Set FANATO_BUILD_NUMBER' env SIGNING_IDENTITY='Developer ID Application: Example (99PB6Z8PHR)' Scripts/build.sh "$tag"
Scripts/build.sh --preview "$tag"
test -f dist/Fanato.app/untouched
contents=dist/preview/Fanato.app/Contents
test -s "$contents/Resources/Sparkle-LICENSE.txt"
otool -l "$contents/MacOS/Fanato" | grep -F '@executable_path/../Frameworks' >/dev/null
framework=$contents/Frameworks/Sparkle.framework
for target in "$framework" "$framework"/{Updater.app,Autoupdate,XPCServices/{Installer,Downloader}.xpc}; do
    codesign --verify --strict "$target"
    codesign -dv "$target" 2>&1 | grep 'flags=.*runtime' >/dev/null
done
reject 'Expected app version' Scripts/dmg.sh --preview v1.0.1
reject 'Expected build' env GITHUB_RUN_NUMBER=43 Scripts/dmg.sh --preview "$tag"
mkdir dist/preview/Fanato.app/Contents/Resources/Unexpected.app
reject 'Unexpected nested app' Scripts/dmg.sh --preview "$tag"
rmdir dist/preview/Fanato.app/Contents/Resources/Unexpected.app

# A plausible certificate name alone must never promote an ad hoc app.
ditto dist/preview/Fanato.app dist/Fanato.app
reject 'requirement' env SIGNING_IDENTITY='Developer ID Application: Example (99PB6Z8PHR)' Scripts/dmg.sh "$tag"
test ! -e "dist/Fanato-$tag.dmg"
Scripts/dmg.sh --preview "$tag"
test ! -e "dist/Fanato-$tag.dmg"
(cd dist/preview && shasum -a 256 -c "Fanato-$tag-preview.dmg.sha256")

# Exercise Sparkle's actual generator and validators on the ad hoc fixture.
cp "dist/preview/Fanato-$tag-preview.dmg" "dist/Fanato-$tag.dmg"
export FANATO_BUILD_NUMBER=42 SPARKLE_PRIVATE_KEY=$test_key
reject 'requirement' Scripts/appcast.sh "$tag"
# Stub only the Apple release checks inside this temporary directory.
cat > bin/codesign <<'EOF'
#!/bin/bash
[[ $1 == --verify ]]
EOF
cat > bin/xcrun <<'EOF'
#!/bin/bash
[[ $1 == stapler && $2 == validate ]]
EOF
chmod +x bin/{codesign,xcrun}
export PATH=$work/bin:$PATH
reject 'Missing SPARKLE_PRIVATE_KEY' env SPARKLE_PRIVATE_KEY='' Scripts/appcast.sh "$tag"
SPARKLE_PRIVATE_KEY=$(openssl rand -base64 32) reject 'SUPublicEDKey' Scripts/appcast.sh "$tag"
reject 'Unexpected appcast metadata' env FANATO_BUILD_NUMBER=43 Scripts/appcast.sh "$tag"
test ! -e dist/appcast.xml
Scripts/appcast.sh "$tag"
test -s dist/appcast.xml
sed -i '' 's/Fanato-v1.0.0.dmg/Fanato-v1.0.1.dmg/' dist/appcast.xml
reject 'verification' "$sparkle/bin/sign_update" --ed-key-file - --verify dist/appcast.xml <<<"$test_key"
