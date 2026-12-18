import Foundation
import Testing
@testable import AtoUpdates

@MainActor private final class Fixture: UpdateInstalling, UpdateNotifying {
    let source = GitHubReleases(owner: "example", repository: "app")
    let suite = "AtoUpdatesTests." + UUID().uuidString
    lazy var defaults = UserDefaults(suiteName: suite)!
    var now = Date()
    var version = "2.0.0"
    var hasAppcast = true
    var networkError: Error?
    var checks = 0
    var isAvailable = true
    var installs = [UpdateRelease]()
    var installError: Error?
    var authorizations = 0
    var granted = false
    var onClick: (@MainActor () -> Void)?
    var posts = [String]()
    var postError: Error?

    func model(current: String = "1.0.0", demo: Bool = false) -> UpdateModel {
        UpdateModel(source: source, currentVersion: current, currentBuild: "17",
                    installer: self, notifications: self, isDemo: demo, defaults: defaults,
                    now: { self.now }) {
            self.checks += 1
            if let error = self.networkError { throw error }
            return self.source.release(ReleaseVersion(self.version)!, hasAppcast: self.hasAppcast)
        }
    }

    func clean() { defaults.removePersistentDomain(forName: suite) }

    func install(_ release: UpdateRelease) async throws {
        installs.append(release)
        if let error = installError { throw error }
    }

    func listen(_ onClick: @escaping @MainActor () -> Void) { self.onClick = onClick }
    func requestPermission() async throws -> Bool {
        authorizations += 1
        return granted
    }
    func post(_ release: UpdateRelease) async throws {
        if let postError { throw postError }
        posts.append(release.tag)
    }
}

@MainActor private func waitFor(_ done: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while !done(), ContinuousClock.now < deadline { await Task.yield() }
    #expect(done())
}

private let day: TimeInterval = 86_400

@Test @MainActor func weeklyCheckSurvivesRelaunchAndWake() async {
    let fixture = Fixture()
    defer { fixture.clean() }
    let model = fixture.model()
    #expect(model.currentVersion == "1.0.0" && model.currentBuild == "17")
    #expect(model.checksAutomatically)
    model.start()
    model.start()
    model.checkNow()
    await waitFor { !model.isChecking }
    #expect(fixture.checks == 1)
    #expect(model.lastChecked == fixture.now)
    #expect(model.canInstall && fixture.installs.isEmpty)
    #expect(fixture.authorizations == 0 && fixture.onClick == nil)
    model.stop()

    fixture.now.addTimeInterval(7 * day - 1)
    let relaunched = fixture.model()
    defer { relaunched.stop() }
    relaunched.start()
    #expect(!relaunched.isChecking)
    #expect(relaunched.availableUpdate == model.availableUpdate && relaunched.canInstall)
    fixture.now.addTimeInterval(1)
    relaunched.start()
    await waitFor { !relaunched.isChecking }
    #expect(fixture.checks == 2)
    #expect(fixture.model(current: "2.0.0").availableUpdate == nil)
    #expect(fixture.model(current: "3.0.0").availableUpdate == nil)
}

@Test @MainActor func weeklyOptOutPersistsAndManualCheckStillWorks() async {
    let fixture = Fixture()
    defer { fixture.clean() }
    fixture.model().checksAutomatically = false
    let model = fixture.model()
    defer { model.stop() }
    model.start()
    #expect(!model.isChecking && !model.checksAutomatically)
    model.checkNow()
    await waitFor { !model.isChecking }
    #expect(fixture.checks == 1)
    fixture.now.addTimeInterval(8 * day)
    model.start()
    #expect(!model.isChecking)
    fixture.version = "0.9.9"
    model.checksAutomatically = true
    await waitFor { !model.isChecking }
    #expect(fixture.checks == 2)
    #expect(model.availableUpdate == nil)
    #expect(fixture.model().availableUpdate == nil)
}

@Test @MainActor func failedChecksKeepCachedUpdateAndRetryAfterADay() async {
    let fixture = Fixture()
    defer { fixture.clean() }
    let model = fixture.model()
    model.start()
    await waitFor { !model.isChecking }
    let lastSuccess = model.lastChecked
    fixture.now.addTimeInterval(100)
    fixture.networkError = URLError(.notConnectedToInternet)
    model.checkNow()
    await waitFor { !model.isChecking }
    #expect(model.errorMessage?.contains("offline") == true)
    #expect(model.lastChecked == lastSuccess)
    model.stop()

    let resumed = fixture.model()
    defer { resumed.stop() }
    resumed.start()
    #expect(!resumed.isChecking && resumed.errorMessage != nil)
    #expect(resumed.availableUpdate?.version == "2.0.0")
    fixture.networkError = ReleaseError.rateLimited
    fixture.now.addTimeInterval(day)
    resumed.start()
    await waitFor { !resumed.isChecking }
    #expect(resumed.errorMessage?.contains("limiting") == true)
    fixture.networkError = nil
    resumed.checkNow()
    await waitFor { !resumed.isChecking }
    #expect(resumed.errorMessage == nil)
    #expect(resumed.lastChecked == fixture.now)
}

@Test @MainActor func notificationPermissionIsExplicitAndDeduplicatedAcrossLaunches() async {
    let fixture = Fixture()
    defer { fixture.clean() }
    let model = fixture.model()
    model.start()
    await waitFor { !model.isChecking }
    model.setNotificationsEnabled(true)
    await waitFor { model.notificationMessage != nil }
    #expect(!model.notificationsEnabled && fixture.posts.isEmpty)
    #expect(model.availableUpdate != nil && model.errorMessage == nil)
    model.stop()

    fixture.granted = true
    let allowed = fixture.model()
    allowed.start()
    #expect(fixture.authorizations == 1)
    allowed.setNotificationsEnabled(true)
    allowed.setNotificationsEnabled(true)
    await waitFor { fixture.posts == ["v2.0.0"] }
    #expect(allowed.notificationsEnabled && fixture.authorizations == 2)
    allowed.stop()
    let resumed = fixture.model()
    defer { resumed.stop() }
    var clicked = false
    resumed.onNotificationClick = { clicked = true }
    resumed.start()
    fixture.onClick?()
    #expect(clicked)
    resumed.checkNow()
    await waitFor { !resumed.isChecking }
    fixture.version = "2.1.0"
    resumed.checkNow()
    await waitFor { fixture.posts.count == 2 }
    fixture.version = "2.0.0"
    resumed.checkNow()
    await waitFor { !resumed.isChecking }
    await Task.yield()
    #expect(fixture.posts == ["v2.0.0", "v2.1.0"])
    #expect(fixture.authorizations == 2)
    resumed.setNotificationsEnabled(false)
    #expect(resumed.notificationMessage == nil && !fixture.model().notificationsEnabled)
}

@Test @MainActor func notificationRevocationDoesNotAffectUpdateAvailability() async {
    let fixture = Fixture()
    defer { fixture.clean() }
    fixture.granted = true
    fixture.postError = NotificationError.disabled
    let model = fixture.model()
    defer { model.stop() }
    model.setNotificationsEnabled(true)
    model.start()
    await waitFor { model.notificationMessage != nil }
    #expect(model.availableUpdate != nil && model.errorMessage == nil)
    #expect(!model.notificationsEnabled && !fixture.model().notificationsEnabled)
    #expect(fixture.authorizations == 1)
}

@Test @MainActor func timerFiresWithoutWakeAndStopCancelsQueuedWork() async {
    let fixture = Fixture()
    defer { fixture.clean() }
    let model = fixture.model()
    model.start()
    await waitFor { !model.isChecking }
    model.stop()
    fixture.now.addTimeInterval(7 * day - 0.05)
    model.start()
    #expect(!model.isChecking)
    fixture.now.addTimeInterval(1)
    await waitFor { fixture.checks == 2 }
    model.checkNow()
    model.setNotificationsEnabled(true)
    model.stop()
    await Task.yield()
    #expect(fixture.checks == 2 && fixture.authorizations == 0)
    #expect(!model.isChecking)
}

@Test @MainActor func installRequiresExplicitActionAndAppcastAndRetainsFallbackOnFailure() async {
    struct HandoffError: LocalizedError { var errorDescription: String? { "Check fan control." } }
    let fixture = Fixture()
    defer { fixture.clean() }
    let model = fixture.model()
    defer { model.stop() }
    fixture.hasAppcast = false
    model.checkNow()
    await waitFor { !model.isChecking }
    #expect(!model.canInstall && model.availableUpdate?.releaseURL != nil)
    model.install()
    #expect(!model.isInstalling)
    fixture.hasAppcast = true
    fixture.isAvailable = false
    model.checkNow()
    await waitFor { !model.isChecking }
    #expect(!model.canInstall)
    fixture.isAvailable = true
    fixture.installError = HandoffError()
    model.install()
    model.install()
    model.checkNow()
    await waitFor { !model.isInstalling }
    #expect(fixture.installs.count == 1 && fixture.checks == 2)
    #expect(model.errorMessage == "Check fan control.")
    #expect(model.availableUpdate?.releaseURL == fixture.installs.first?.releaseURL)
}

@Test @MainActor func demoNeverContactsServicesOrWritesPreferences() async {
    let fixture = Fixture()
    defer { fixture.clean() }
    let demo = fixture.model(demo: true)
    demo.start()
    demo.checksAutomatically = true
    demo.checkNow()
    demo.setNotificationsEnabled(true)
    demo.install()
    await Task.yield()
    #expect(!demo.isChecking && !demo.isInstalling)
    #expect(fixture.onClick == nil && fixture.checks == 0 && fixture.authorizations == 0)
    #expect(fixture.defaults.persistentDomain(forName: fixture.suite)?.isEmpty != false)
}
