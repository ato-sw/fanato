@testable import Fanato
import FanatoCore
import Foundation
import Testing

@MainActor private final class UnresponsiveHelper: HelperLink {
    var proxy: FanatoXPC? { nil }
    func activate(onLoss: @escaping @Sendable () -> Void) {}
    func invalidate() {}
}

@Test @MainActor func fanatoUpdateRefusesUnconfirmedHandoff() async throws {
    let model = Monitor(demo: true, helperTimeout: .milliseconds(10))
    #expect(model.updateBlocker == nil)
    model.connect(UnresponsiveHelper())
    let failure = await #expect(throws: (any Error).self) { try await model.prepareForUpdate() }
    #expect(model.uncertain)
    #expect(!model.state.enabled)
    let advice = try #require(model.updateBlocker)
    #expect(failure?.localizedDescription == advice)
    #expect(advice.contains("Auto in Diagnostics"))
    #expect(advice.contains("quit and reopen Fanato"))
    model.showingDiagnostics = true
    model.showingDiagnostics = false
    #expect(model.updateBlocker == advice)
}

@Test @MainActor func fanatoUpdateRestoresMonitoringIfRelaunchFails() async throws {
    let model = Monitor(demo: true)
    model.start()
    #expect(model.state.enabled)
    try await model.prepareForUpdate()
    #expect(!model.state.enabled)
    model.start()
    #expect(!model.state.enabled)
    model.cancelUpdateRestart()
    model.start()
    #expect(model.state.enabled)
}
