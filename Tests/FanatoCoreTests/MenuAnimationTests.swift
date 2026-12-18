import AppKit
import FanatoCore
import Testing
@testable import Fanato

@Test @MainActor func menuStatusFitsTheCurrentTemperature() throws {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    defer { NSStatusBar.system.removeStatusItem(item) }
    let button = try #require(item.button)
    let mark = StatusMark()
    mark.install(on: button)
    func width(_ average: Double?) -> CGFloat {
        let reading = StatusTemperature(sensor: .cpu, average: average)
        mark.display(reading, in: item)
        button.layoutSubtreeIfNeeded()
        let image = button.cell?.imageRect(forBounds: button.bounds) ?? .zero
        #expect(button.image?.isTemplate == true)
        #expect(button.accessibilityLabel() == reading.accessibilityLabel)
        #expect(button.bounds.contains(image))
        #expect(image.size == button.image?.size)
        #expect(abs(image.minX - (button.bounds.maxX - image.maxX)) <= 1)
        return item.length
    }
    let dash = width(nil)
    let one = width(7)
    let two = width(66)
    let three = width(100)
    #expect(two == 48)
    #expect(three == 57)
    #expect(width(125) == three)
    #expect(width(99) == two)
    #expect(width(11) == two)
    #expect(width(nil) == dash)
    #expect(dash < two && one < two && two < three)
    mark.display(nil, in: item)
    #expect(item.length == NSStatusItem.squareLength)
    #expect(button.image?.size == NSSize(width: 19, height: 19))
    #expect(button.accessibilityLabel() == "Fanato")
}

@Test func menuRotationRate() throws {
    #expect(StatusMark.period(rpm: 0, reduceMotion: false) == nil)
    #expect(StatusMark.period(rpm: 2000, reduceMotion: true) == nil)
    #expect(StatusMark.period(rpm: .nan, reduceMotion: false) == nil)
    let low = try #require(StatusMark.period(rpm: 1500, reduceMotion: false))
    let high = try #require(StatusMark.period(rpm: 3000, reduceMotion: false))
    #expect(low == 2 * high)
    #expect(StatusMark.period(rpm: 1, reduceMotion: false) == 60)
    #expect(StatusMark.period(rpm: 10000, reduceMotion: false) == 6)
}

@Test @MainActor func menuTemplateMotionUsesOneCycleAndStopsForReducedMotion() throws {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    defer { NSStatusBar.system.removeStatusItem(item) }
    let button = try #require(item.button)
    let mark = StatusMark()
    let initialSubviews = button.subviews
    mark.install(on: button)
    mark.display(StatusTemperature(sensor: .cpu, average: 66), in: item)
    let initial = try #require(button.image)
    #expect(button.subviews == initialSubviews)
    mark.rotate(rpm: 3000, reduceMotion: false)
    #expect(mark.frameInterval == .milliseconds(100))
    mark.advance()
    #expect(button.image !== initial)
    for _ in 1..<20 {
        mark.advance()
        #expect(button.image?.size == initial.size)
        #expect(button.image?.isTemplate == true)
    }
    #expect(button.image === initial)
    mark.rotate(rpm: 1500, reduceMotion: false)
    #expect(mark.frameInterval == .milliseconds(200))
    mark.rotate(rpm: 1500, reduceMotion: true)
    #expect(mark.frameInterval == nil)
    mark.advance()
    #expect(button.image === initial)
    mark.rotate(rpm: 10000, reduceMotion: false)
    #expect(mark.frameInterval == .milliseconds(50))
    mark.rotate(rpm: 0, reduceMotion: false)
    #expect(mark.frameInterval == nil)
}

@Test @MainActor func menuScreenSleepPausesMotionAndWakesAtLatestSpeed() throws {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    defer { NSStatusBar.system.removeStatusItem(item) }
    let button = try #require(item.button)
    let mark = StatusMark()
    mark.install(on: button)
    let sleep = Notification(name: NSWorkspace.screensDidSleepNotification)
    let wake = Notification(name: NSWorkspace.screensDidWakeNotification)
    mark.rotate(rpm: 3000, reduceMotion: false)
    let frame = button.image
    mark.screenPowerChanged(sleep)
    mark.rotate(rpm: 1500, reduceMotion: false)
    mark.advance()
    #expect(mark.frameInterval == nil)
    #expect(frame === button.image)
    mark.screenPowerChanged(wake)
    #expect(mark.frameInterval == .milliseconds(200))
    mark.screenPowerChanged(sleep)
    mark.rotate(rpm: 1500, reduceMotion: true)
    mark.screenPowerChanged(wake)
    #expect(mark.frameInterval == nil)
}

@Test @MainActor func menuApertureStaysCenteredAcrossSpeedChangesAndLayouts() throws {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    defer { NSStatusBar.system.removeStatusItem(item) }
    let button = try #require(item.button)
    let mark = StatusMark()
    mark.install(on: button)
    for index in 0..<240 {
        if index.isMultiple(of: 40) {
            let temperature = StatusTemperature(sensor: .cpu, average: Double(60 + index / 4))
            mark.display(index.isMultiple(of: 80) ? nil : temperature, in: item)
        }
        mark.rotate(rpm: Double(1200 + index * 17), reduceMotion: index.isMultiple(of: 5))
        mark.advance()
        button.layoutSubtreeIfNeeded()
        let audit = mark.audit(in: button)
        #expect(audit["inside"] as? Bool == true)
        #expect(audit["centered"] as? Bool == true)
        #expect(audit["template"] as? Bool == true)
    }
    mark.rotate(rpm: 0, reduceMotion: false)
}
