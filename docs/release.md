# Building and releasing Fanato

Fanato targets Apple silicon on macOS 27 or later. Build with Xcode 27 selected. Run the development commands from the repository root.

## Local builds

```sh
swift test --enable-code-coverage
Scripts/build.sh
open dist/Fanato.app --args --demo
```

The first build fetches [Sparkle](https://sparkle-project.org/documentation/) through Swift Package Manager. The build script compiles arm64 release binaries in `.build/package`, embeds the helper, updater and icon, signs the bundle and replaces `dist/Fanato.app`. If Fanato is running from that path, build in a separate checkout. Developer ID builds enable hardened runtime throughout the bundle. The default ad hoc build supports monitoring only and omits hardened runtime on the host executable because ad hoc signatures have no team identifier for library validation. Demo mode uses sample data. Building never registers the helper.

To test the disk image layout without Apple credentials, run

```sh
Scripts/build.sh --preview v1.0.1
Scripts/dmg.sh --preview v1.0.1
(cd dist/preview && shasum -a 256 -c Fanato-v1.0.1-preview.dmg.sha256)
open dist/preview/Fanato-v1.0.1-preview.dmg
```

Both scripts use `dist/preview` in this mode. The preview image is ad hoc signed and has no notarization ticket. Keep it local. For an Ato development app, run `security find-identity -v -p codesigning` and prefix the build command with `SIGNING_IDENTITY='replace-with-hash'` using the SHA-1 hash of an Apple Development identity for team `99PB6Z8PHR`.

## GitHub Actions setup

Pull requests, branch pushes and tags starting with `v` run Swift tests with coverage, plist and packaging tests, and an ad hoc preview build on `xcode-27`. These checks need no signing credentials and can run on forks. For local workflow checks, run `shellcheck Scripts/*.sh`, `actionlint`, `Scripts/test-plists.sh` and `Scripts/test-dmg.sh`.

Protect `v*` tags against unauthorized creation, updates and deletion. Restrict the GitHub environment `release` to those tags and require approval from a trusted reviewer. Keep key files outside the checkout. Add these **environment secrets**.

| Secret | Value |
| --- | --- |
| P12_BASE64 | Password-protected Developer ID Application certificate, intermediate and private key exported as PKCS#12, encoded with `base64 -i signing.p12` |
| P12_PASSWORD | Export password |
| ASC_KEY_BASE64 | App Store Connect team API private key with notarization access, encoded with `base64 -i AuthKey.p8` |
| ASC_KEY_ID | API key ID |
| ASC_ISSUER_ID | Team issuer UUID |
| SPARKLE_PRIVATE_KEY | Sparkle Ed25519 private key matching `SUPublicEDKey` in `Resources/Info.plist`, in Sparkle’s own base64 format |

Set the **environment variable** `SIGNING_IDENTITY` to the full certificate name, including the prefix `Developer ID Application: ` and suffix ` (99PB6Z8PHR)`. Until this variable is set, tag pushes report the skipped release in the workflow summary. No assets are uploaded.

## Update signing

Fanato’s release key is in the maintainer’s login Keychain under the Sparkle account `software.ato.Fanato`. Check the public key after `swift package resolve` with

```sh
.build/artifacts/sparkle/Sparkle/bin/generate_keys --account software.ato.Fanato -p
plutil -extract SUPublicEDKey raw Resources/Info.plist
```

The two lines must match. Keep a secure backup of the private key outside this repository. Follow [Sparkle’s key management instructions](https://sparkle-project.org/documentation/) to provision the protected release environment. Never put the key in a command argument, release asset, issue or build log. Fanato requires a signed feed bound to its bundle identifier and verifies the archive before extraction. Verification failures never expire. Losing the key would require users to download a new signed app manually.

Every release needs a higher marketing version **and** a higher decimal build number than its predecessor. The update check compares the marketing version from GitHub’s stable `vX.Y.Z` tag. Sparkle compares the build number in the signed feed with `CFBundleVersion`. CI sets `FANATO_BUILD_NUMBER` to 1000 plus the workflow run number to clear builds distributed before CI. For local releases, export `FANATO_BUILD_NUMBER` before packaging and keep it set through appcast generation. Check both values before publishing.

## Prepare a draft

Tag the reviewed commit and push the tag once. Only `vX.Y.Z` with decimal components and no leading zeros passes validation.

```sh
git tag -a v1.0.1 -m 'Fanato 1.0.1'
git push origin refs/tags/v1.0.1
```

If the tag is already on GitHub, use `gh workflow run build.yml --ref v1.0.1` to retry after configuring signing. A manual run on a branch runs checks only. Verify the tag and commit before approving the release job.

After checks pass, the workflow compiles before importing the certificate into a temporary keychain. It runs `Scripts/build.sh v1.0.1` with Developer ID signing and secure timestamps. A temporary ZIP carries the app to Apple's notary service. After acceptance the workflow staples the ticket to the app and checks Gatekeeper.

`Scripts/dmg.sh v1.0.1` requires the matching signed, stapled app. It signs the image with the same identity, mounts it read-only and verifies the app, helper and Applications link. The workflow submits the DMG separately, staples its ticket and checks image integrity, signature and Gatekeeper. It removes the temporary keychain and private key, then computes the SHA-256 checksum of the final image.

After stapling, `Scripts/appcast.sh v1.0.1` signs the final DMG and generates a signed `dist/appcast.xml`. The feed points to the DMG under that specific GitHub release tag. Editing the feed or changing the DMG invalidates the signatures.

The workflow creates a **draft** or adds the DMG, checksum and appcast to an existing draft for that tag. It stops if the tag moved, the release was published or any asset name already exists. Review any existing assets before retrying. Replace all three files together if needed. Other assets and existing notes are preserved.

Wait for the entire release workflow to finish before publishing or editing the draft. Publishing during an upload can expose an incomplete set of assets.

## Verify and install

Download all three assets from the draft to the same folder on a clean Mac. Check the appcast’s bundle identifier, version, build and DMG URL. Release maintainers need Xcode command line tools for the stapler checks. In that folder, run

```sh
shasum -a 256 -c Fanato-v1.0.1.dmg.sha256
hdiutil verify Fanato-v1.0.1.dmg
codesign --verify --strict Fanato-v1.0.1.dmg
xcrun stapler validate Fanato-v1.0.1.dmg
spctl --assess --type open --context context:primary-signature --verbose Fanato-v1.0.1.dmg
```

If all checks pass, open the DMG, drag Fanato into Applications and eject the disk image. Check the installed app before launching.

```sh
codesign --verify --deep --strict /Applications/Fanato.app
codesign -dv --verbose=4 /Applications/Fanato.app
xcrun stapler validate /Applications/Fanato.app
spctl --assess --type execute --verbose /Applications/Fanato.app
```

Confirm the Developer ID Application authority and `TeamIdentifier=99PB6Z8PHR`. Launch Fanato from Applications and verify monitoring with adaptive cooling off. Stop if a check fails or macOS blocks the app. Record results from the [hardware test checklist](hardware-validation.md) before publishing. Review the draft notes, record which models were tested and publish manually when ready.

## Updating or removing Fanato

For an in-app update, use **Check Now** and select **Install & Restart** when a new version appears. Version 1.0.0 needs one manual update. For manual updates or removal, turn off Adaptive cooling, check that every fan has returned to Auto in Diagnostics and quit. The helper remains registered after you quit. To remove the app, disable its background item under System Settings → General → Login Items & Extensions before moving Fanato to the Trash. If an older helper remains active after an update, leave cooling off and restart the Mac before trying again.
