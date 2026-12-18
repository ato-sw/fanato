import Foundation
import UserNotifications

/// Apps with their own notification delegate can supply a custom implementation.
@MainActor public protocol UpdateNotifying {
    func listen(_ onClick: @escaping @MainActor () -> Void)
    func requestPermission() async throws -> Bool
    func post(_ release: UpdateRelease) async throws
}

enum NotificationError: Error {
    case disabled, unavailable
}

@MainActor final class UpdateNotifications: NSObject, UpdateNotifying, UNUserNotificationCenterDelegate {
    private let name: String
    private var onClick: (@MainActor () -> Void)?

    init(name: String) {
        self.name = name
    }

    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    func listen(_ onClick: @escaping @MainActor () -> Void) {
        self.onClick = onClick
        if let center, center.delegate == nil { center.delegate = self }
    }

    func requestPermission() async throws -> Bool {
        guard let center else { throw NotificationError.unavailable }
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: return try await center.requestAuthorization(options: [.alert])
        case .authorized, .provisional: return true
        default: return false
        }
    }

    func post(_ release: UpdateRelease) async throws {
        guard let center else { throw NotificationError.unavailable }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: break
        default: throw NotificationError.disabled
        }
        let content = UNMutableNotificationContent()
        content.title = "\(name) \(release.version) is available"
        content.body = "Click to review the update."
        try Task.checkCancellation()
        try await center.add(UNNotificationRequest(identifier: "AtoUpdates", content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.notification.request.identifier == "AtoUpdates",
              response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        await onClick?()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
