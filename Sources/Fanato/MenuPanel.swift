import SwiftUI

enum MenuPlacement {
    // During launch AppKit can report an empty status window at (0, 0).
    // Reserve room for the arrow, chrome and a bottom margin in screen points.
    static func heightLimit(anchor: CGRect, visible: CGRect) -> CGFloat? {
        guard !anchor.isEmpty, anchor.minY > visible.midY else { return nil }
        let available = min(anchor.minY, visible.maxY) - visible.minY - 36
        return available > 0 ? available : nil
    }
}

struct MenuContent: View {
    let model: Monitor
    let limit: CGFloat

    var body: some View {
        if model.showingDiagnostics {
            DiagnosticsPanel(model: model)
                .frame(width: 368, height: min(limit, 558))
        } else {
            controls
        }
    }

    private var controls: some View {
        ViewThatFits(in: .vertical) {
            Panel(model: model).fixedSize()
            ScrollView {
                Panel(model: model)
            }.frame(width: 318, height: limit)
        }
        .frame(maxHeight: limit, alignment: .top)
        .fixedSize()
    }
}

@MainActor final class MenuPanel: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let model: Monitor
    private let popover = NSPopover()
    private weak var source: NSStatusBarButton?
    private var fallback: NSPanel?

    init(model: Monitor) {
        self.model = model
        super.init()
        popover.delegate = self
        popover.behavior = .transient
    }

    func popoverDidClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didMoveNotification, object: nil)
        model.showingDiagnostics = false
        source = nil
        popover.contentViewController = nil
    }

    var isVisible: Bool { popover.isShown || fallback?.isVisible == true }
    func dismiss() {
        popover.performClose(nil)
        fallback?.close()
    }

    func windowWillClose(_ notification: Notification) {
        model.showingDiagnostics = false
        fallback = nil
    }

    // Launching an already-running copy must still work on a crowded menu
    // bar, even when macOS has hidden the status item behind a camera housing.
    func reopen() {
        if popover.isShown { popover.close() }
        if fallback?.isVisible != true {
            model.showingDiagnostics = false
            let screenHeight = NSScreen.main?.visibleFrame.height ?? 640
            let height = min(558, screenHeight - 60)
            let content = MenuContent(model: model, limit: height).frame(width: 368, height: height)
            let window = NSPanel(contentViewController: NSHostingController(rootView: content))
            window.delegate = self
            window.styleMask = [.titled, .closable]
            window.hidesOnDeactivate = false
            window.title = "Fanato"
            window.setContentSize(NSSize(width: 368, height: height))
            window.center()
            fallback = window
        }
        NSApp.activate()
        fallback?.makeKeyAndOrderFront(nil)
    }

    @objc private func statusWindowMoved(_ notification: Notification) { reanchor() }

    func reanchor() {
        guard popover.isShown, let button = source, let window = button.window else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        popover.positioningRect = button.bounds
    }

    func present(button: NSStatusBarButton) -> Bool {
        guard let window = button.window, let screen = window.screen else { return false }
        window.contentView?.layoutSubtreeIfNeeded()
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard !window.frame.isEmpty, screen.frame.intersects(anchor),
              let limit = MenuPlacement.heightLimit(anchor: anchor, visible: screen.visibleFrame)
        else { return false }

        let host = NSHostingController(rootView: MenuContent(model: model, limit: limit))
        source = button
        popover.contentViewController = host
        // AppKit otherwise anchors the initial placeholder size and grows upward.
        popover.contentSize = host.view.fittingSize
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if popover.isShown {
            NotificationCenter.default.addObserver(self, selector: #selector(statusWindowMoved(_:)),
                                                   name: NSWindow.didMoveNotification, object: window)
        }
        return popover.isShown
    }

    func audit() throws -> Data {
        if let fallback, let screen = fallback.screen {
            return try JSONSerialization.data(withJSONObject: [
                "panel": NSStringFromRect(fallback.frame),
                "visibleFrame": NSStringFromRect(screen.visibleFrame),
                "contentFits": fallback.isVisible && screen.visibleFrame.contains(fallback.frame)
            ], options: [.prettyPrinted, .sortedKeys])
        }
        guard let button = source, let buttonWindow = button.window,
              let view = popover.contentViewController?.view, let window = view.window,
              let screen = window.screen else { throw CocoaError(.fileReadUnknown) }
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        let content = window.convertToScreen(view.convert(view.bounds, to: nil))
        let details: [String: Any] = [
            "button": NSStringFromRect(anchor),
            "visibleFrame": NSStringFromRect(visible),
            "panel": NSStringFromRect(window.frame),
            "content": NSStringFromRect(content),
            "contentFits": isVisible && visible.contains(content),
            "topVisible": content.maxY <= min(anchor.minY, visible.maxY) && !content.isEmpty,
            "scrolls": NSHostingView(rootView: Panel(model: model)).fittingSize.height > content.height
        ]
        return try JSONSerialization.data(withJSONObject: details, options: [.prettyPrinted, .sortedKeys])
    }
}
