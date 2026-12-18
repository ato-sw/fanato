import Foundation
import Observation
import Sparkle

/// Installs one explicitly selected GitHub release. Sparkle owns verification,
/// authorization, replacement and relaunch. It never schedules update checks.
@MainActor @Observable public final class SparkleInstaller: UpdateInstalling {
    private let releases: GitHubReleases
    private let archiveName: (String) -> String
    private let prepareForRelaunch: @MainActor () async throws -> Void
    private let relaunchCancelled: () -> Void
    private var installing = false
    public private(set) var retryRelaunch: (() -> Void)?

    public init(owner: String, repository: String, archiveName: @escaping (String) -> String,
                prepareForRelaunch: @escaping @MainActor () async throws -> Void = {},
                relaunchCancelled: @escaping @MainActor () -> Void = {}) {
        releases = GitHubReleases(owner: owner, repository: repository)
        self.archiveName = archiveName
        self.prepareForRelaunch = prepareForRelaunch
        self.relaunchCancelled = relaunchCancelled
    }

    public var isAvailable: Bool {
        guard Bundle.main.bundleURL.pathExtension == "app", let info = Bundle.main.infoDictionary,
              let key = info["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32 else { return false }
        return ["SURequireSignedFeed", "SURequireFeedBundleIdentifier", "SUVerifyUpdateBeforeExtraction"]
            .allSatisfy { info[$0] as? Bool == true }
            && ["SUAllowsKeyRotationBeforeExtraction", "SUAllowsPackageUpdates", "SUAllowsAutomaticUpdates",
                "SUEnableAutomaticChecks"].allSatisfy { info[$0] as? Bool == false }
    }

    public func install(_ release: UpdateRelease) async throws {
        guard !installing, isAvailable,
              let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
              let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
              let target = InstallTarget(releases: releases, release: release, archive: archiveName(release.tag),
                                         currentVersion: version, currentBuild: build) else {
            throw InstallError.unverified
        }
        installing = true
        defer { installing = false }
        let driver = InstallDriver(target: target, prepareForRelaunch: prepareForRelaunch,
                                   relaunchCancelled: relaunchCancelled)
        driver.offerRetry = { [weak self] in self?.retryRelaunch = $0 }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: driver)
        defer { withExtendedLifetime(updater) {} }
        updater.automaticallyChecksForUpdates = false
        updater.sendsSystemProfile = false
        try updater.start()
        guard updater.canCheckForUpdates, updater.feedURL == target.feed else { throw InstallError.unverified }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            driver.completion = { continuation.resume(with: $0) }
            updater.checkForUpdates()
        }
    }
}

private enum InstallError: LocalizedError {
    case unverified, unavailable, cancelled
    var errorDescription: String? {
        switch self {
        case .unverified: "Couldn’t verify this release. Check for updates again."
        case .unavailable: "No newer compatible build was found. Review the release on GitHub."
        case .cancelled: "Installation cancelled."
        }
    }
}

struct InstallTarget {
    let feed: URL
    let archive: URL
    let version: String
    let currentBuild: Int

    init?(releases: GitHubReleases, release: UpdateRelease, archive: String,
          currentVersion: String, currentBuild: String) {
        guard let installed = ReleaseVersion(currentVersion), installed < release.number,
              let build = Int(currentBuild), build > 0,
              release == releases.release(release.number, hasAppcast: true),
              let feed = release.appcastURL else { return nil }
        self.feed = feed
        self.archive = feed.deletingLastPathComponent().appending(path: archive)
        version = release.version
        self.currentBuild = build
    }

    func accepts(version: String, build: String, file: URL?, signed: Bool) -> Bool {
        guard signed, version == self.version, file == archive,
              let number = Int(build), String(number) == build, number > currentBuild else { return false }
        return true
    }
}

@MainActor final class InstallDriver: NSObject, SPUUpdaterDelegate, SPUUserDriver {
    private let target: InstallTarget
    private let prepareForRelaunch: @MainActor () async throws -> Void
    private let relaunchCancelled: () -> Void
    private var accepted = false
    private var failure: Error?
    private var installed = false
    private var prepared = false
    private var retryTimer: Task<Void, Never>?
    var offerRetry: ((() -> Void)?) -> Void = { _ in }
    var completion: ((Result<Void, Error>) -> Void)?

    init(target: InstallTarget, prepareForRelaunch: @escaping @MainActor () async throws -> Void,
         relaunchCancelled: @escaping () -> Void) {
        self.target = target
        self.prepareForRelaunch = prepareForRelaunch
        self.relaunchCancelled = relaunchCancelled
    }

    func feedURLString(for updater: SPUUpdater) -> String? { target.feed.absoluteString }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard updateCheck == .updates, completion != nil else { throw InstallError.cancelled }
    }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool { false }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        guard updateCheck == .updates else { return }
        finish(error: error)
    }

    func finish(error: Error?) {
        guard let completion else { return }
        self.completion = nil
        retryTimer?.cancel()
        offerRetry(nil)
        if installed {
            completion(.success(()))
        } else {
            if prepared { relaunchCancelled() }
            completion(.failure(failure ?? Self.installError(error)))
        }
    }

    private static func installError(_ error: Error?) -> Error {
        guard let error, !(error is CancellationError) else { return InstallError.cancelled }
        let details = error as NSError
        guard details.domain == SUSparkleErrorDomain else { return error }
        switch details.code {
        case Int(SUError.installationCanceledError.rawValue): return InstallError.cancelled
        case Int(SUError.noUpdateError.rawValue): return InstallError.unavailable
        default: return error
        }
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let trusted = !item.isInformationOnlyUpdate && !item.isDeltaUpdate && item.installationType == "application"
            && target.accepts(version: item.displayVersionString, build: item.versionString,
                              file: item.fileURL, signed: item.signingValidationStatus == .succeeded)
        reply(choose(userInitiated: state.userInitiated, stage: state.stage, trusted: trusted))
    }

    func choose(userInitiated: Bool, stage: SPUUserUpdateStage, trusted: Bool) -> SPUUserUpdateChoice {
        // A previous session can surface an already staged update. Installing
        // it here would bypass the ready-to-relaunch handoff below.
        guard completion != nil, failure == nil, !accepted, !prepared,
              userInitiated, stage == .notDownloaded, trusted else {
            failure = InstallError.unverified
            return stage == .notDownloaded ? .dismiss : .skip
        }
        accepted = true
        return .install
    }

    func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        guard completion != nil, failure == nil, accepted else { return .skip }
        accepted = false
        do {
            try await prepareForRelaunch()
            guard completion != nil else {
                relaunchCancelled()
                return .skip
            }
            prepared = true
            return .install
        } catch {
            // At this stage .dismiss would still install on quit. .skip cancels
            // this attempt and lets the user retry the same version.
            failure = Self.installError(error)
            return .skip
        }
    }

    func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false)
    }

    // A quit event can be delayed or vetoed. Keep the installation pending
    // and let the user explicitly ask Sparkle to send another quit event.
    func showInstallingUpdate(withApplicationTerminated terminated: Bool,
                              retryTerminatingApplication retry: @escaping () -> Void) {
        retryTimer?.cancel()
        offerRetry(nil)
        guard !terminated, prepared, completion != nil else { return }
        retryTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.offerRetry { [weak self] in
                guard let self, completion != nil, !installed, retryTimer?.isCancelled == false else { return }
                retry()
            }
        }
    }

    // The panel displays progress for the whole session and any error from
    // didFinishUpdateCycle. There are no additional Sparkle windows to dismiss.
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
    func showUpdateNotFoundWithError(_ error: Error) async {}
    func showUpdaterError(_ error: Error) async {}
    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async { installed = true }
    func dismissUpdateInstallation() {}
}
