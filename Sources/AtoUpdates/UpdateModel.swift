import Foundation
import Observation

@MainActor public protocol UpdateInstalling {
    var isAvailable: Bool { get }
    var retryRelaunch: (() -> Void)? { get }
    func install(_ release: UpdateRelease) async throws
}

public extension UpdateInstalling {
    var retryRelaunch: (() -> Void)? { nil }
}

/// One instance per app. Call start() at launch and on wake, and stop() at termination.
@MainActor @Observable public final class UpdateModel {
    public let currentVersion: String
    public let currentBuild: String
    public let isDemo: Bool
    public var onNotificationClick: (@MainActor () -> Void)?
    public private(set) var isChecking = false
    public private(set) var isInstalling = false
    public private(set) var availableUpdate: UpdateRelease?
    public private(set) var lastChecked: Date?
    public private(set) var errorMessage: String?
    public private(set) var notificationMessage: String?
    public private(set) var notificationsEnabled: Bool
    public var checksAutomatically: Bool {
        didSet {
            guard !isDemo else { return }
            defaults.set(checksAutomatically, forKey: prefix + "automatic")
            schedule()
        }
    }

    public var canInstall: Bool {
        !isDemo && availableUpdate?.appcastURL != nil && installer.isAvailable
    }

    public var retryRelaunch: (() -> Void)? { isInstalling ? installer.retryRelaunch : nil }

    private let installer: any UpdateInstalling
    private let notifications: any UpdateNotifying
    private let defaults: UserDefaults
    private let prefix: String
    private let latest: () async throws -> UpdateRelease
    private let now: () -> Date
    private static let day: TimeInterval = 86_400
    @ObservationIgnored private var running = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var permission: Task<Void, Never>?
    @ObservationIgnored private var delivery: Task<Void, Never>?

    public convenience init(owner: String, repository: String, installer: any UpdateInstalling,
                            isDemo: Bool = false, bundle: Bundle = .main,
                            notifications: (any UpdateNotifying)? = nil) {
        let source = GitHubReleases(owner: owner, repository: repository)
        let info = bundle.infoDictionary
        self.init(
            source: source,
            currentVersion: info?["CFBundleShortVersionString"] as? String ?? "Unknown",
            currentBuild: info?["CFBundleVersion"] as? String ?? "Unknown",
            installer: installer,
            notifications: notifications ?? UpdateNotifications(name: info?["CFBundleName"] as? String ?? repository),
            isDemo: isDemo, defaults: .standard, now: Date.init, latest: source.latest
        )
    }

    init(source: GitHubReleases, currentVersion: String, currentBuild: String,
         installer: any UpdateInstalling, notifications: any UpdateNotifying,
         isDemo: Bool, defaults: UserDefaults, now: @escaping () -> Date,
         latest: @escaping () async throws -> UpdateRelease) {
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.installer = installer
        self.notifications = notifications
        self.isDemo = isDemo
        self.defaults = defaults
        self.now = now
        self.latest = latest
        let prefix = "AtoUpdates.\(source.path)."
        self.prefix = prefix
        checksAutomatically = !isDemo && (defaults.object(forKey: prefix + "automatic") as? Bool ?? true)
        notificationsEnabled = !isDemo && defaults.bool(forKey: prefix + "notifications")
        guard !isDemo else { return }
        lastChecked = defaults.object(forKey: prefix + "lastChecked") as? Date
        if checksAutomatically && defaults.object(forKey: prefix + "retry") is Date {
            errorMessage = "The last update check failed. Try again later."
        }
        if let tag = defaults.string(forKey: prefix + "tag"),
           let number = ReleaseVersion(tag: tag), let current = ReleaseVersion(currentVersion), number > current {
            availableUpdate = source.release(number, hasAppcast: defaults.bool(forKey: prefix + "appcast"))
        }
    }

    public func start() {
        guard !isDemo else { return }
        if !running && notificationsEnabled { listen() }
        running = true
        schedule()
        if !isChecking { notifyIfNeeded() }
    }

    public func stop() {
        running = false
        timer?.cancel()
        operation?.cancel()
        isChecking = false
        isInstalling = false
        permission?.cancel()
        permission = nil
        delivery?.cancel()
        delivery = nil
    }

    private func schedule() {
        timer?.cancel()
        guard running, checksAutomatically, !isChecking, !isInstalling else { return }
        let week = 7 * Self.day
        let next = defaults.object(forKey: prefix + "retry") as? Date ?? lastChecked?.addingTimeInterval(week)
        // Ignore far-future dates if the system clock has moved backwards.
        if let delay = next?.timeIntervalSince(now()), delay > 0, delay <= week {
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled { self?.schedule() }
            }
        } else {
            checkNow()
        }
    }

    public func checkNow() {
        guard !isDemo, !isChecking, !isInstalling else { return }
        guard let current = ReleaseVersion(currentVersion) else {
            errorMessage = "Couldn’t read the installed version."
            return
        }
        timer?.cancel()
        errorMessage = nil
        isChecking = true
        operation = Task {
            guard !Task.isCancelled else { return }
            do {
                let release = try await latest()
                guard !Task.isCancelled else { return }
                availableUpdate = release.number > current ? release : nil
                lastChecked = now()
                defaults.set(lastChecked, forKey: prefix + "lastChecked")
                defaults.removeObject(forKey: prefix + "retry")
                defaults.set(availableUpdate?.tag, forKey: prefix + "tag")
                defaults.set(availableUpdate?.appcastURL != nil, forKey: prefix + "appcast")
                notifyIfNeeded()
            } catch {
                guard !Task.isCancelled else { return }
                defaults.set(now().addingTimeInterval(Self.day), forKey: prefix + "retry")
                switch error {
                case ReleaseError.rateLimited:
                    errorMessage = "GitHub is limiting requests. Try again later."
                case let error as URLError where [.notConnectedToInternet, .networkConnectionLost].contains(error.code):
                    errorMessage = "You’re offline. Check again when connected."
                default:
                    errorMessage = "Couldn’t check for updates. Try again later."
                }
            }
            isChecking = false
            schedule()
        }
    }

    public func install() {
        guard canInstall, !isInstalling, !isChecking, let release = availableUpdate else { return }
        timer?.cancel()
        isInstalling = true
        errorMessage = nil
        operation = Task {
            guard !Task.isCancelled else { return }
            do {
                try await installer.install(release)
            } catch is CancellationError {
                // A user can dismiss the install sheet and keep the inline update.
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn’t install the update. Download it from GitHub."
            }
            guard !Task.isCancelled else { return }
            isInstalling = false
            schedule()
        }
    }

    private func listen() {
        notifications.listen { [weak self] in self?.onNotificationClick?() }
    }

    public func setNotificationsEnabled(_ enabled: Bool) {
        guard !isDemo else { return }
        notificationMessage = nil
        guard enabled else {
            permission?.cancel()
            permission = nil
            delivery?.cancel()
            delivery = nil
            saveNotifications(false)
            return
        }
        guard !notificationsEnabled, permission == nil else { return }
        listen()
        permission = Task {
            guard !Task.isCancelled else { return }
            do {
                let granted = try await notifications.requestPermission()
                guard !Task.isCancelled else { return }
                if granted {
                    saveNotifications(true)
                    notifyIfNeeded()
                } else {
                    permissionDenied()
                }
            } catch {
                guard !Task.isCancelled else { return }
                notificationMessage = "Couldn’t enable notifications."
            }
            permission = nil
        }
    }

    private func saveNotifications(_ enabled: Bool) {
        notificationsEnabled = enabled
        defaults.set(enabled, forKey: prefix + "notifications")
    }

    private func permissionDenied() {
        saveNotifications(false)
        notificationMessage = "Allow notifications in System Settings to get alerts."
    }

    private func notifyIfNeeded() {
        guard notificationsEnabled, let release = availableUpdate, delivery == nil else { return }
        if let tag = defaults.string(forKey: prefix + "notified"),
           let notified = ReleaseVersion(tag: tag), notified >= release.number { return }
        delivery = Task {
            guard !Task.isCancelled else { return }
            do {
                try await notifications.post(release)
                guard !Task.isCancelled else { return }
                defaults.set(release.tag, forKey: prefix + "notified")
                notificationMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                if case NotificationError.disabled = error {
                    permissionDenied()
                } else {
                    notificationMessage = "Couldn’t send a notification."
                }
            }
            delivery = nil
            if availableUpdate != release { notifyIfNeeded() }
        }
    }
}
