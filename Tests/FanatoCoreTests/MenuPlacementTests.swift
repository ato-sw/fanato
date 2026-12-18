import FanatoCore
import SwiftUI
import Testing
@testable import Fanato

@Test func menuTemperatureScalePreservesGrabPointAndFitsBothHandles() {
    let scale = TemperatureScale(width: 278)
    #expect(scale.x(45) == TemperatureScale.radius)
    #expect(scale.x(100) == 278 - TemperatureScale.radius)
    #expect(scale.x(75) - scale.x(70) > 2 * TemperatureScale.radius)
    let settings = FanatoCore.Settings(sensor: .cpu, target: 70, fullSpeed: 75)
    let lower = scale.begin(at: scale.x(70) + 8, settings: settings)
    let upper = scale.begin(at: scale.x(75) - 8, settings: settings)
    #expect(lower.handle == .target)
    #expect(upper.handle == .fullSpeed)
    #expect(scale.degrees(at: scale.x(80) + 8, drag: lower).rounded() == 80)
    #expect(scale.degrees(at: scale.x(90) - 8, drag: upper).rounded() == 90)
}

@Test func menuTemperatureScaleTrackClickAndLimits() {
    let scale = TemperatureScale(width: 278)
    var settings = FanatoCore.Settings(sensor: .gpu, target: 70, fullSpeed: 90)
    let target = scale.begin(at: scale.x(55), settings: settings)
    let fullSpeed = scale.begin(at: scale.x(95), settings: settings)
    #expect(target.handle == .target)
    #expect(fullSpeed.handle == .fullSpeed)
    settings.setTarget(scale.degrees(at: scale.x(55), drag: target))
    settings.setFullSpeed(scale.degrees(at: scale.x(95), drag: fullSpeed))
    #expect(settings == FanatoCore.Settings(sensor: .gpu, target: 55, fullSpeed: 95))
    settings.setFullSpeed(scale.degrees(at: -20, drag: fullSpeed))
    #expect(settings.fullSpeed == 60)
    settings.setTarget(scale.degrees(at: 350, drag: target))
    #expect(settings == FanatoCore.Settings(sensor: .gpu, target: 85, fullSpeed: 90))
}

@Test func menuWaitsForAnchor() {
    let visible = CGRect(x: 0, y: 0, width: 2560, height: 1410)
    let startup = CGRect(x: 0, y: 0, width: 38, height: 0)
    #expect(MenuPlacement.heightLimit(anchor: startup, visible: visible) == nil)
    #expect(MenuPlacement.heightLimit(anchor: .init(x: 0, y: 0, width: 22, height: 22),
                                      visible: visible) == nil)
}

@Test @MainActor func menuMeasuredBeforeShowingOnRightDisplay() throws {
    let visible = CGRect(x: 2560, y: 0, width: 2560, height: 1410)
    let anchor = CGRect(x: 4574, y: 1410, width: 38, height: 30)
    let limit = try #require(MenuPlacement.heightLimit(anchor: anchor, visible: visible))
    #expect(limit == 1374)
    let model = Monitor(demo: true)
    let content = NSHostingView(rootView: MenuContent(model: model, limit: limit))
    let natural = NSHostingView(rootView: Panel(model: model))
    #expect(content.fittingSize == natural.fittingSize)
    #expect(content.fittingSize.height > 300)
    // A flexible outer frame can measure correctly but grow to the whole
    // viewport once NSPopover proposes a larger height.
    let controller = NSHostingController(rootView: MenuContent(model: model, limit: limit))
    let proposed = CGSize(width: 318, height: limit)
    #expect(controller.sizeThatFits(in: proposed) == natural.fittingSize)
}

@Test @MainActor func menuShortScreen() throws {
    let visible = CGRect(x: -1440, y: -100, width: 1440, height: 380)
    let anchor = CGRect(x: -45, y: 280, width: 24, height: 24)
    let limit = try #require(MenuPlacement.heightLimit(anchor: anchor, visible: visible))
    let content = NSHostingView(rootView: MenuContent(model: Monitor(demo: true), limit: limit))
    #expect(limit == 344)
    #expect(content.fittingSize.height == limit)
}

@Test(arguments: [true, false])
func menuAboveSideDock(dockOnRight: Bool) {
    let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let visible = CGRect(x: dockOnRight ? 0 : 110, y: 0, width: 2450, height: 1410)
    let button = CGRect(x: dockOnRight ? 2455 : 67, y: 1410, width: 38, height: 30)
    #expect(screen.contains(button))
    #expect(button.minX > visible.maxX || button.maxX < visible.minX)
    #expect(MenuPlacement.heightLimit(anchor: button, visible: visible) == 1374)
}

@Test @MainActor func menuDiagnosticsFitsShortScreen() {
    let model = Monitor(demo: true)
    model.showingDiagnostics = true
    let content = NSHostingView(rootView: MenuContent(model: model, limit: 344))
    #expect(content.fittingSize == CGSize(width: 368, height: 344))
}
