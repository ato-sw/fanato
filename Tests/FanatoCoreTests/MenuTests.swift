import Testing
import Foundation
import FanatoCore

private let sample = Snapshot(temperatures: [.cpu: 56, .gpu: 43],
                              fans: [Fan(id: 0, rpm: 1500, minimum: 1200, maximum: 5600)])

@Test func menuPreferences() throws {
    let settings = Settings(sensor: .gpu, target: 55, fullSpeed: 93)
    #expect(MenuState.preferences(try JSONEncoder().encode(settings)) == settings)
    let invalid = Settings(sensor: .cpu, target: 90)
    #expect(MenuState.preferences(try JSONEncoder().encode(invalid)).target == 70)
    let defaults = Settings(sensor: .cpu, target: 70, fullSpeed: 90)
    #expect(MenuState.preferences(Data()) == defaults)
    #expect(MenuState.preferences(nil) == defaults)
    let tooClose = Settings(sensor: .gpu, target: 65, fullSpeed: 69)
    #expect(MenuState.preferences(try JSONEncoder().encode(tooClose)) == defaults)
    #expect(!MenuState().enabled)
}

@Test func menuMigratesLegacyPreferences() {
    for (target, fullSpeed) in [(45, 65), (60, 80), (70, 90), (80, 90), (85, 90)] {
        let legacy = Data(#"{"sensor":"gpu","target":\#(target)}"#.utf8)
        #expect(MenuState.preferences(legacy) == Settings(sensor: .gpu, target: Double(target),
                                                          fullSpeed: Double(fullSpeed)))
    }
}

@Test func menuTemperatureBoundsAndSpacing() {
    var settings = Settings(sensor: .gpu, target: 65, fullSpeed: 75)
    settings.setTarget(120)
    #expect(settings == Settings(sensor: .gpu, target: 85, fullSpeed: 90))
    settings.setFullSpeed(120)
    #expect(settings.fullSpeed == 100)
    settings.setTarget(38)
    #expect(settings.target == 45 && settings.fullSpeed == 100)
    settings.setFullSpeed(40)
    #expect(settings.fullSpeed == 50)
    settings.setTarget(60.6)
    settings.setFullSpeed(64.9)
    #expect(settings == Settings(sensor: .gpu, target: 61, fullSpeed: 66))
    settings.setTarget(.nan)
    settings.setFullSpeed(.infinity)
    #expect(settings == Settings(sensor: .gpu, target: 61, fullSpeed: 66))
}

@Test func menuDisabled() {
    #expect(MenuState.blocker(nil, hot: false) != nil)
    #expect(MenuState.blocker(sample, hot: true) != nil)
    let hotGPU = Snapshot(temperatures: [.cpu: 50, .gpu: 90], fans: sample.fans)
    #expect(MenuState.blocker(hotGPU, hot: false) == nil)
    #expect(MenuState.blocker(Snapshot(temperatures: [.cpu: 50], fans: sample.fans), hot: false) != nil)
    #expect(MenuState.blocker(Snapshot(temperatures: sample.temperatures, fans: []), hot: false) != nil)
    #expect(MenuState.blocker(sample, hot: false) == nil)
}

@Test func menuLateReply() throws {
    var state = MenuState()
    state.start()
    let first = state.beginUpdate(for: .cpu)
    let old = try #require(first)
    #expect(state.beginUpdate(for: .cpu) == nil)
    state.stop()
    state.start()
    let next = state.beginUpdate(for: .cpu)
    let current = try #require(next)
    let decision = Decision(baseline: 44, rpms: [1720])
    state.complete(old, decision: decision)
    #expect(state.decision == nil)
    #expect(state.pending == current)
    state.complete(current, decision: decision)
    #expect(state.decision == decision)
    #expect(state.baseline(for: .cpu) == decision.baseline)
    #expect(state.baseline(for: .gpu) == nil)
    let pendingGPU = state.beginUpdate(for: .gpu)
    let gpu = try #require(pendingGPU)
    state.complete(gpu, decision: Decision(baseline: 33, rpms: [1710]))
    #expect(state.baseline(for: .gpu) == 33)
    #expect(state.baseline(for: .cpu) == nil)
    state.stop()
    #expect(state.decision == nil)
}
