# Building and releasing Fanato

Fanato targets Apple silicon on macOS 27 or later. Build with Xcode 27 selected. Run the development commands from the repository root.

## Local builds

```sh
swift test --enable-code-coverage
Scripts/build.sh
open dist/Fanato.app --args --demo
```

The build script compiles arm64 release binaries in `.build/package`, embeds the helper and icon, signs the helper and then the app with hardened runtime, checks both signatures and replaces `dist/Fanato.app`. If Fanato is running from that path, build in a separate checkout. The default ad hoc build supports monitoring only. Demo mode uses sample data. Building never registers the helper.

To test the disk image layout without Apple credentials, run

```sh
Scripts/build.sh --preview v1.0.0
Scripts/dmg.sh --preview v1.0.0
(cd dist/preview && shasum -a 256 -c Fanato-v1.0.0-preview.dmg.sha256)
open dist/preview/Fanato-v1.0.0-preview.dmg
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

Set the **environment variable** `SIGNING_IDENTITY` to the full certificate name, including the prefix `Developer ID Application: ` and suffix ` (99PB6Z8PHR)`. Until this variable is set, tag pushes report the skipped release in the workflow summary. No assets are uploaded.

## Prepare the 1.0.0 draft

Tag the reviewed commit and push the tag once. Only `vX.Y.Z` with decimal components and no leading zeros passes validation.

```sh
git tag -a v1.0.0 -m 'Fanato 1.0.0'
git push origin refs/tags/v1.0.0
```

If the tag is already on GitHub, use `gh workflow run build.yml --ref v1.0.0` to retry after configuring signing. A manual run on a branch runs checks only. Verify the tag and commit before approving the release job.

After checks pass, the workflow compiles before importing the certificate into a temporary keychain. It runs `Scripts/build.sh v1.0.0` with Developer ID signing and secure timestamps. A temporary ZIP carries the app to Apple's notary service. After acceptance the workflow staples the ticket to the app and checks Gatekeeper.

`Scripts/dmg.sh v1.0.0` requires the matching signed, stapled app. It signs the image with the same identity, mounts it read-only and verifies the app, helper and Applications link. The workflow submits the DMG separately, staples its ticket and checks image integrity, signature and Gatekeeper. It removes the temporary keychain and private key, then computes the SHA-256 checksum of the final image.

The workflow creates a **draft** or adds both files to an existing draft for that tag. It stops if the tag moved, the release was published or either asset name already exists. Review any existing assets before retrying. If a partial upload needs replacing, remove the affected pair from the draft after review. Other assets and existing notes are preserved.

Wait for the entire release workflow to finish before publishing or editing the draft. Publishing during an upload can expose an incomplete set of assets.

## Verify and install

Download both assets from the draft to the same folder on a clean Mac. Release maintainers need Xcode command line tools for the stapler checks. In that folder, run

```sh
shasum -a 256 -c Fanato-v1.0.0.dmg.sha256
hdiutil verify Fanato-v1.0.0.dmg
codesign --verify --strict Fanato-v1.0.0.dmg
xcrun stapler validate Fanato-v1.0.0.dmg
spctl --assess --type open --context context:primary-signature --verbose Fanato-v1.0.0.dmg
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

Turn off Adaptive cooling, check that every fan has returned to Auto in Diagnostics and quit. The helper remains registered after you quit. To remove the app, disable its background item under System Settings → General → Login Items & Extensions before moving Fanato to the Trash. If an older helper remains active after an update, leave cooling off and restart the Mac before trying again.
