#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Exercise the real bundle and image scripts without building, running or replacing Fanato.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{Scripts,Artwork,Resources,bin,dist/Fanato.app}
cp Scripts/{build,check-plists,dmg}.sh "$work/Scripts/"
cp Resources/*.plist "$work/Resources/"
cp Artwork/Fanato.icns "$work/Artwork/"
cd "$work"
unset SIGNING_IDENTITY SIGNING_KEYCHAIN
export GITHUB_RUN_NUMBER=42
printf '#!/bin/bash\necho bin\n' > Scripts/compile.sh
chmod +x Scripts/compile.sh
clang -arch arm64 -x c -o bin/Fanato - <<<'int main(void) { return 0; }'
cp bin/Fanato bin/FanatoHelper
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
Scripts/build.sh --preview "$tag"
test -f dist/Fanato.app/untouched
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
cd dist/preview
shasum -a 256 -c "Fanato-$tag-preview.dmg.sha256"
