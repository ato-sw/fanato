import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: Monitor
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let mark = StatusMark()
    private lazy var panel = MenuPanel(model: model)
    private var opening: Task<Void, Never>?
    private let auditPath: String?

    init(demo: Bool, auditPath: String?) {
        self.auditPath = auditPath
        model = Monitor(demo: demo || auditPath != nil)
        if auditPath != nil && CommandLine.arguments.contains("--audit-temperature") {
            model.showTemperature = true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let advice = model.installationAdvice {
            let alert = NSAlert()
            alert.messageText = model.signed ? "Move Fanato to Applications" : "Fanato can’t verify this copy"
            alert.informativeText = advice + "\n\nAdaptive cooling and updates are unavailable until you open an installed, verified copy."
            alert.addButton(withTitle: "Quit Fanato")
            alert.addButton(withTitle: "Continue Monitoring")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn {
                NSApp.terminate(nil)
                return
            }
        }
        if let button = item.button {
            mark.install(on: button)
            button.setAccessibilityLabel("Fanato")
            button.target = self
            button.action = #selector(toggle)
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(refreshMotion),
                           name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        model.resume()
        model.updates.onNotificationClick = { [weak self] in
            self?.model.showingDiagnostics = false
            self?.panel.reopen()
        }
        model.updates.start()
        observeFans()
        if model.demo { toggle() }
    }

    private func observeFans() {
        withObservationTracking {
            refreshMotion()
            let previousLength = item.length
            mark.display(model.statusTemperature, in: item)
            if previousLength != item.length {
                panel.reanchor()
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeFans() }
        }
    }

    @objc private func refreshMotion() {
        mark.rotate(rpm: model.sample?.fans.map(\.rpm).max() ?? 0,
                    reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if opening == nil { panel.reopen() }
        return false
    }

    @objc private func toggle() {
        if let opening {
            opening.cancel()
            self.opening = nil
        } else if panel.isVisible {
            panel.dismiss()
        } else {
            opening = Task {
                for _ in 0..<60 {
                    guard !Task.isCancelled else { return }
                    if let button = item.button, panel.present(button: button) {
                        opening = nil
                        if let auditPath {
                            do {
                                try await audit(button: button, path: auditPath)
                                exit(0)
                            } catch {
                                print("Demo audit failed: \(error)")
                                exit(1)
                            }
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                opening = nil
                if auditPath != nil { exit(1) }
            }
        }
    }

    private func audit(button: NSStatusBarButton, path: String) async throws {
        try await Task.sleep(for: .milliseconds(500))
        let url = URL(fileURLWithPath: path)
        try panel.audit().write(to: url)
        if CommandLine.arguments.contains("--audit-motion") {
            var measurements: [[String: Any]] = []
            for i in 0..<20 {
                mark.rotate(rpm: 3000 + Double(i * 7), reduceMotion: i >= 15)
                try await Task.sleep(for: .milliseconds(180))
                measurements.append(mark.audit(in: button))
            }
            try JSONSerialization.data(withJSONObject: measurements)
                .write(to: url.appendingPathExtension("motion"))
        }
        if CommandLine.arguments.contains("--audit-navigation") {
            for page in ["diagnostics", "back"] {
                model.showingDiagnostics = page == "diagnostics"
                try await Task.sleep(for: .milliseconds(500))
                try panel.audit().write(to: url.appendingPathExtension(page))
            }
            model.showTemperature.toggle()
            try await Task.sleep(for: .milliseconds(500))
            try panel.audit().write(to: url.appendingPathExtension("resized"))
        }
        if CommandLine.arguments.contains("--audit-reopen") {
            panel.dismiss()
            try await Task.sleep(for: .milliseconds(500))
            _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
            try await Task.sleep(for: .milliseconds(500))
            try panel.audit().write(to: url.appendingPathExtension("reopened"))
        }
    }

    @objc private func sleep() { model.suspend() }
    @objc private func wake() {
        model.resume()
        model.updates.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.beginQuit()
        if !model.state.enabled && !model.stopping && !model.uncertain && model.coolingLog?.hasPendingWrites != true {
            return .terminateNow
        }
        Task {
            let quit = await model.shouldQuit {
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "Fanato couldn’t confirm automatic fan control."
                alert.addButton(withTitle: "Keep Monitoring")
                // A staged update may install on quit. Never override an
                // unconfirmed handoff while an installation is in progress.
                let installing = model.updates.isInstalling
                if installing {
                    alert.informativeText = "Fanato needs to stay open until the update stops. Check fan modes in Diagnostics before trying again."
                } else {
                    alert.informativeText = "Stop heavy workloads and check that macOS has resumed automatic fan control before continuing. Quitting stops monitoring."
                    alert.addButton(withTitle: "Quit Anyway")
                }
                sender.activate()
                return alert.runModal() == .alertSecondButtonReturn && !installing
            }
            // Never hold up the handoff for disk I/O. Give the final events
            // a bounded opportunity to reach disk once control has ended.
            if quit, let log = model.coolingLog, log.hasPendingWrites { await log.flush(timeout: .milliseconds(500)) }
            sender.reply(toApplicationShouldTerminate: quit)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.willTerminate()
        model.updates.stop()
    }
}

@MainActor func snapshot(_ path: String, diagnostics: Bool) throws {
    let model = Monitor(demo: true)
    if !diagnostics { model.start() }
    model.showingDiagnostics = diagnostics
    let host = NSHostingView(rootView: MenuContent(model: model, limit: 558).environment(\.controlActiveState, .key).background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
    host.cacheDisplay(in: host.bounds, to: bitmap)
    guard let data = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
    try data.write(to: URL(fileURLWithPath: path))
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
if let index = CommandLine.arguments.firstIndex(where: { ["--snapshot", "--snapshot-diagnostics"].contains($0) }) {
    guard CommandLine.arguments.indices.contains(index + 1) else { exit(2) }
    try snapshot(CommandLine.arguments[index + 1], diagnostics: CommandLine.arguments[index] == "--snapshot-diagnostics")
} else {
    var auditPath: String?
    if let index = CommandLine.arguments.firstIndex(of: "--audit-panel") {
        guard CommandLine.arguments.indices.contains(index + 1) else { exit(2) }
        auditPath = CommandLine.arguments[index + 1]
    }
    let delegate = AppDelegate(demo: CommandLine.arguments.contains("--demo"), auditPath: auditPath)
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
