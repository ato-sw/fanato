@testable import AtoUpdates
import Foundation
import Testing

private let source = GitHubReleases(owner: "ato-sw", repository: "fanato")

private func target(_ release: UpdateRelease, from version: String = "1.0.0") -> InstallTarget? {
    InstallTarget(releases: source, release: release, archive: "Fanato-\(release.tag).dmg",
                  currentVersion: version, currentBuild: "18")
}

@Test func sparkleRequiresAnExactNewerRelease() throws {
    let number = try #require(ReleaseVersion("1.1.0"))
    let release = source.release(number, hasAppcast: true)
    #expect(target(release, from: "1.1.0") == nil)
    #expect(target(release, from: "2.0.0") == nil)
    #expect(target(source.release(number, hasAppcast: false)) == nil)
    let other = GitHubReleases(owner: "other", repository: "fanato")
    #expect(target(other.release(number, hasAppcast: true)) == nil)

    let selected = try #require(target(release))
    let base = "https://github.com/ato-sw/fanato/releases/download/v1.1.0/"
    #expect(selected.feed.absoluteString == base + "appcast.xml")
    #expect(selected.archive.absoluteString == base + "Fanato-v1.1.0.dmg")
    #expect(selected.accepts(version: "1.1.0", build: "19", file: selected.archive, signed: true))
    #expect(!selected.accepts(version: "1.1.0", build: "19", file: selected.archive, signed: false))
    #expect(!selected.accepts(version: "1.1.1", build: "19", file: selected.archive, signed: true))
    #expect(!selected.accepts(version: "1.1.0", build: "19", file: selected.feed, signed: true))
    for build in ["17", "18", "019", "+19", "19.1", ""] {
        #expect(!selected.accepts(version: "1.1.0", build: build, file: selected.archive, signed: true))
    }
}

@MainActor private func makeDriver(prepare: @escaping @MainActor () async throws -> Void = {},
                                   cancel: @escaping () -> Void = {}) throws -> InstallDriver {
    let number = try #require(ReleaseVersion("1.1.0"))
    let selection = try #require(target(source.release(number, hasAppcast: true)))
    return InstallDriver(target: selection, prepareForRelaunch: prepare, relaunchCancelled: cancel)
}

@Test @MainActor func sparkleOnlyAcceptsFreshUserRequests() async throws {
    let driver = try makeDriver()
    #expect(driver.choose(userInitiated: true, stage: .notDownloaded, trusted: true) == .dismiss)
    driver.completion = { _ in }
    #expect(driver.choose(userInitiated: false, stage: .notDownloaded, trusted: true) == .dismiss)
    #expect(driver.choose(userInitiated: true, stage: .notDownloaded, trusted: false) == .dismiss)
    #expect(driver.choose(userInitiated: true, stage: .installing, trusted: true) == .skip)
    #expect(driver.choose(userInitiated: true, stage: .downloaded, trusted: true) == .skip)
    #expect(await driver.showReadyToInstallAndRelaunch() == .skip)
}

@Test @MainActor func sparkleCancelsStagedUpdateOnHandoffFailure() async throws {
    struct Unsafe: Error {}
    let driver = try makeDriver(prepare: { throw Unsafe() })
    var failure: Error?
    driver.completion = { if case .failure(let error) = $0 { failure = error } }
    #expect(driver.choose(userInitiated: true, stage: .notDownloaded, trusted: true) == .install)
    #expect(await driver.showReadyToInstallAndRelaunch() == .skip)
    driver.finish(error: CancellationError())
    #expect(failure is Unsafe)
}

@Test @MainActor func sparkleRecoversWhenInstallationFailsAfterHandoff() async throws {
    var events: [String] = []
    let driver = try makeDriver(prepare: { events.append("prepare") }, cancel: { events.append("cancel") })
    driver.completion = { _ in events.append("finish") }
    #expect(driver.choose(userInitiated: true, stage: .notDownloaded, trusted: true) == .install)
    #expect(events.isEmpty)
    #expect(await driver.showReadyToInstallAndRelaunch() == .install)
    #expect(events == ["prepare"])
    driver.finish(error: CancellationError())
    driver.finish(error: nil)
    #expect(events == ["prepare", "cancel", "finish"])
}

@Test @MainActor func sparkleWaitsForUserBeforeRetryingRestart() async throws {
    let driver = try makeDriver()
    var retries = 0
    var retry: (() -> Void)?
    driver.offerRetry = { retry = $0 }
    driver.completion = { _ in }
    #expect(driver.choose(userInitiated: true, stage: .notDownloaded, trusted: true) == .install)
    #expect(await driver.showReadyToInstallAndRelaunch() == .install)
    driver.showInstallingUpdate(withApplicationTerminated: false) { retries += 1 }
    #expect(retry == nil)
    let deadline = ContinuousClock.now + .seconds(6)
    while retry == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    let clicked = try #require(retry)
    #expect(retries == 0)
    clicked()
    #expect(retries == 1)
    driver.showInstallingUpdate(withApplicationTerminated: true) { retries += 1 }
    #expect(retry == nil)
    clicked()
    #expect(retries == 1)
    driver.finish(error: nil)
}
