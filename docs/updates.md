# Using AtoUpdates in another Mac app

`AtoUpdates` is a Swift Package Manager library product in this repository. Link it to your app target. It depends on [Sparkle](https://sparkle-project.org/documentation/) and has no dependency on Fanato’s views, temperature sensors or privileged helper. The package currently targets macOS 27 or later.

## Connect your app

Add this checkout as a local package in Xcode and select the **AtoUpdates** product. Keep a single model alive for the lifetime of the app. For example, an app called Example could use

```swift
import AtoUpdates

@MainActor
func makeUpdates() -> UpdateModel {
    let owner = "ato-sw"
    let repository = "example"
    let installer = SparkleInstaller(
        owner: owner,
        repository: repository,
        archiveName: { tag in "Example-\(tag).dmg" }
    )
    return UpdateModel(owner: owner, repository: repository, installer: installer)
}
```

Call `start()` at launch and on wake, then `stop()` when terminating. To coordinate shutdown, supply `prepareForRelaunch` and `relaunchCancelled` to the installer. Throw from the first callback if a restart is unsafe. The second callback lets you restore the app if a restart falls through. Fanato uses these hooks to release fan control and resume monitoring.

| In your UI | Model API |
| --- | --- |
| Show the installed version and build | `currentVersion`, `currentBuild` |
| Check now and show progress | `checkNow()`, `isChecking`, `lastChecked`, `errorMessage` |
| Enable or disable weekly checks | `checksAutomatically` |
| Offer macOS alerts | `setNotificationsEnabled(_:)`, `notificationsEnabled`, `notificationMessage` |
| Open the update panel on a notification click | Set `onNotificationClick` before calling `start()` |
| Show a release or link to its notes | `availableUpdate?.version`, `availableUpdate?.releaseURL` |
| Start an explicit update and show progress | `canInstall`, `install()`, `isInstalling` |
| Offer a retry if termination stalls | Show a retry button when `retryRelaunch` contains an action |

If your app already handles notifications, pass your own `UpdateNotifying` implementation. For demos, set `isDemo: true`. To use a different installer, implement `UpdateInstalling`.

## Publish updates

1. Use a public GitHub repository. Publish stable releases with increasing `vX.Y.Z` tags, matching `CFBundleShortVersionString` values without the `v`, and increasing positive integer `CFBundleVersion` values. Checks use [GitHub’s latest release endpoint](https://docs.github.com/en/rest/releases/releases#get-the-latest-release). A release without an `appcast.xml` asset can still appear with a link to GitHub.
2. Embed and sign Sparkle in the host app. Follow [Sparkle’s setup instructions](https://sparkle-project.org/documentation/) and use the Sparkle settings in [Info.plist](../Resources/Info.plist) as a reference. Replace the feed URL and generate a separate signing key for your app. Only the public key goes into your bundle. Sandboxed apps also need [Sparkle’s sandbox setup](https://sparkle-project.org/documentation/sandboxing/).
3. Sign and notarize the app and disk image. After stapling, create a signed, single-release appcast with your bundle identifier. Point its enclosure at `https://github.com/OWNER/REPO/releases/download/TAG/Example-TAG.dmg`. Match the exact file name returned by `archiveName`. Adapt [Fanato’s release script](../Scripts/appcast.sh) for your app’s identity and paths.
4. Attach both the final DMG and `appcast.xml` to the same GitHub release. Test from a previous build. Check that a declined notification request still leaves the update visible and that a modified feed or archive fails verification.

The weekly check runs only while the app is open. A due check runs when the app next launches or wakes. Automatic checks download release metadata. Sparkle fetches the signed feed for the selected tag and the app archive when the user requests installation.
