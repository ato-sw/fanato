import Foundation
import Testing
@testable import FanatoCore

private final class Probe: SMCTransport, DiagnosticTransport {
    let catalogue = KeyCatalogue()
    var keys = ["FNum", "Tp01", "Tg05", "Tz00", "Tz01", "Tz02", "Tz03", "Tz04", "Tz05"]
    var values: [String: SMCValue] = [
        "FNum": .byte(1), "Ftst": .byte(1), "F0md": .byte(1),
        "F0Ac": .float(2100), "F0Tg": .float(2200), "F0Mn": .float(1000), "F0Mx": .float(5500),
        "Tp01": .float(60), "Tg05": .float(40), "Tz00": .float(120),
        "Tz01": .init(type: "sp78", bytes: [0xff, 0x80]),
        "Tz02": .init(type: "ioft", bytes: []), "Tz03": .float(.nan),
        "Tz04": .float(126), "Tz05": .float(0)
    ]
    var indexCalls = 0
    var failedIndices = Set<UInt32>()
    var broken: String?
    var count: SMCValue? = .init(type: "ui32", bytes: [0, 0, 0, 9])

    func key(at index: UInt32) throws -> String {
        indexCalls += 1
        guard !failedIndices.contains(index), index < keys.count else { throw SMCError.invalid("#KEY") }
        return keys[Int(index)]
    }

    func diagnosticRead(_ key: String) throws -> SMCValue? {
        if key == "#KEY" { return count }
        return try read(key)
    }

    func read(_ key: String) throws -> SMCValue? {
        if key == broken { throw SMCError.invalid(key) }
        return values[key]
    }

    func write(_ key: String, _ value: SMCValue) throws {
        Issue.record("Unexpected write to \(key)")
    }

    func hardware() -> SMCHardware {
        SMCHardware(transport: self, recovering: [], persist: nil)
    }
}

struct DiagnosticsTests {
    @Test func m1DiagnosticsUsePairedGPUAndDiscoveredCPUKeys() throws {
        let source = Probe()
        for key in ["Tg04", "Tg0C", "Tg0K", "Tg0S"] { source.values[key] = .float(31) }
        for key in ["Tg05", "Tg0D", "Tg0L", "Tg0T"] { source.values[key] = .float(41) }
        source.values["Tg04"] = .float(0)
        source.values["Tg0S"] = .float(91)
        let hardware = SMCHardware(transport: source, recovering: [], profile: .m1Max, wait: { _ in }, persist: nil)
        let result = try hardware.diagnostics()
        #expect(!result.partialScan)
        #expect(result.profileName == "M1 Max · MacBookPro18,2")
        #expect(result.average(.cpu) == 60)
        #expect(result.average(.gpu) == 41)
        #expect(result.peak(.gpu)?.key == "Tg0S")
        let rows = Dictionary(uniqueKeysWithValues: result.temperatures.map { ($0.key, $0) })
        #expect(rows["Tg04"]?.status == "Possible sentinel")
        #expect(rows["Tg0S"]?.status == "Peak only")
        #expect(rows["Tg0T"]?.status == "Average")
        #expect(rows["Tg0T"]?.name == "GPU probe 4")
        let sample = try hardware.snapshot()
        #expect(sample.temperatures == [.cpu: 60, .gpu: 41])
        #expect(sample.peaks[.gpu] == 91)
        source.values["Tg0L"] = nil
        let partial = try hardware.diagnostics()
        #expect(partial.partialScan)
        #expect(partial.temperatures.first { $0.key == "Tg0L" }?.status == "Unavailable")
        #expect(partial.average(.gpu) == nil)
    }

    @Test func m2DiagnosticsUseTheControllerProfile() throws {
        let source = Probe()
        for key in SensorProfile.m2Max.keys.values.joined() { source.values[key] = .float(60) }
        source.keys = ["TCMb", "TB0T", "Tf00", "Tg05"]
        source.count = .init(type: "ui32", bytes: [0, 0, 0, 4])
        for key in source.keys { source.values[key] = .float(96) }
        source.values["Tp1C"] = .float(93)
        source.values["Tp17"] = .float(88)
        source.values["Te05"] = .float(75)
        source.values["Tg0W"] = .float(33.433)
        source.values["Tg0X"] = .float(40)
        let hardware = SMCHardware(transport: source, recovering: [], profile: .m2Max, persist: nil)
        let result = try hardware.diagnostics()
        #expect(!result.partialScan)
        #expect(result.profile == .m2Max)
        #expect(result.temperatures.filter(\.included).count == 25)
        #expect(result.temperatures.filter(\.protective).count == 74)
        let rows = Dictionary(uniqueKeysWithValues: result.temperatures.map { ($0.key, $0) })
        #expect(rows["Tp01"]?.category == "CPU performance")
        #expect(rows["Tp01"]?.name == "Bank 1 · Probe 1")
        #expect(rows["Tp01"]?.status == "Average")
        #expect(rows["Tp1C"]?.status == "Peak only")
        #expect(rows["Tp17"]?.category == "CPU auxiliary")
        #expect(rows["Te05"]?.category == "CPU efficiency")
        #expect(rows["Tg0X"]?.category == "GPU")
        #expect(rows["Tg0X"]?.status == "Average")
        #expect(rows["TB0T"]?.category == "Battery")
        #expect(rows["TCMb"]?.status == "Display only")
        #expect(rows["Tf00"]?.status == "Unclassified")
        #expect(rows["Tg05"]?.status == "Unclassified")
        #expect(result.average(.cpu) == 65)
        #expect(result.average(.gpu) == 57.5)
        #expect(result.peak(.cpu)?.key == "Tp1C")
        let sample = try hardware.snapshot()
        for group in Sensor.allCases {
            #expect(result.average(group) == sample.temperatures[group])
            #expect(result.peak(group)?.celsius == sample.peaks[group])
        }
        source.values["Tp17"] = nil
        let partial = try hardware.diagnostics()
        #expect(partial.partialScan)
        #expect(partial.temperatures.first { $0.key == "Tp17" }?.status == "Unavailable")
    }

    @Test func inventoryAndControlStaySeparate() throws {
        let source = Probe()
        let hardware = source.hardware()
        let result = try hardware.diagnostics()
        #expect(result.enumeratedKeyCount == 9)
        #expect(!result.partialScan)
        #expect(result.ftst == 1)
        #expect(result.fans == [FanReading(id: 0, modeKey: "F0md", mode: 1, rpm: 2100,
                                          target: 2200, minimum: 1000, maximum: 5500)])
        #expect(result.temperatures.filter(\.included).map(\.key) == ["Tp01"])
        let readings = Dictionary(uniqueKeysWithValues: result.temperatures.map { ($0.key, $0) })
        #expect(readings["Tg05"]?.group == .gpu)
        #expect(readings["Tg05"]?.status == "Possible sentinel")
        #expect(readings["Tz00"]?.status == "Unclassified")
        #expect(readings["Tz01"]?.celsius == -0.5)
        #expect(readings["Tz02"]?.status == "Unsupported")
        #expect(readings["Tz03"]?.status == "Invalid")
        #expect(readings["Tz04"]?.status == "Out of range")
        #expect(readings["Tz05"]?.status == "Possible sentinel")
        #expect(try hardware.snapshot().temperatures == [.cpu: 60])
        source.values["Tp01"] = .float(40)
        #expect(try hardware.diagnostics().temperatures.allSatisfy { !$0.included })
        #expect(source.indexCalls == 9)
        let failure = #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(failure?.localizedDescription ==
            "Sensor Tp01 returned 40.0 °C after resampling. Could not confirm a valid temperature.")
    }

    @Test func incompleteScanAndAmbiguousMode() throws {
        let source = Probe()
        source.count = .init(type: "ui32", bytes: [255, 255, 255, 255])
        source.broken = "Tz00"
        source.values["F0Md"] = .byte(0)
        let result = try source.hardware().diagnostics()
        #expect(result.partialScan)
        #expect(source.indexCalls == 25)
        #expect(result.fans.first?.mode == nil)
        #expect(result.temperatures.first { $0.key == "Tz00" }?.status == "Unavailable")
        #expect(result.temperatures.first { $0.key == "Tp01" }?.included == true)
    }

    @Test func fallbackPreservesKnownKeysWithoutEnumerating() throws {
        let source = Probe()
        source.count = .byte(100)
        source.values["Tp01"] = .init(type: "sp78", bytes: [54, 128])
        source.broken = "FNum"
        let result = try source.hardware().diagnostics()
        #expect(result.partialScan)
        #expect(result.fans.isEmpty)
        #expect(source.indexCalls == 0)
        #expect(result.temperatures.first { $0.key == "Tp01" }?.celsius == 54.5)
        #expect(result.temperatures.allSatisfy { !$0.included })
    }

    @Test func partialCatalogueRetriesUntilComplete() throws {
        let source = Probe()
        let hardware = source.hardware()
        source.failedIndices = [3]
        #expect(try hardware.diagnostics().partialScan)
        source.failedIndices = []
        let next = try hardware.diagnostics()
        #expect(!next.partialScan)
        #expect(next.temperatures.contains { $0.key == "Tz00" })
        #expect(source.indexCalls == 18)
    }

    @Test func scatteredMissesDoNotTruncateLaterKeys() throws {
        let source = Probe()
        source.keys = Array(repeating: "FNum", count: 32) + ["Tz00"]
        source.count = .init(type: "ui32", bytes: [0, 0, 0, 33])
        source.failedIndices = Set(stride(from: 0, to: 32, by: 2))
        let result = try source.hardware().diagnostics()
        #expect(result.partialScan)
        #expect(result.enumeratedKeyCount == 17)
        #expect(result.temperatures.contains { $0.key == "Tz00" })
    }

    @Test func slowCatalogueResumesAtNextIndex() {
        let source = Probe()
        let deadline = ContinuousClock.now
        let first = source.catalogue.scan(source, deadline: deadline) {
            source.indexCalls < 4 ? deadline - .seconds(1) : deadline
        }
        #expect(first.partial)
        #expect(first.count == 4)
        let next = source.catalogue.scan(source, deadline: .now + .seconds(1))
        #expect(!next.partial)
        #expect(next.temperatures.contains("Tz00"))
        #expect(next.temperatures.contains("Tz05"))
        #expect(source.indexCalls == 9)
    }

    @Test func expiredDeadlineStopsEnumeration() {
        let source = Probe()
        let result = source.catalogue.scan(source, deadline: .now)
        #expect(result.partial)
        #expect(source.indexCalls == 0)
    }

    @Test(arguments: ["F0Ac", "F0Mx", "F0Mn", "F0Tg", "F0md", "FNum", "Ftst"])
    func missingAndFailedFanReads(_ key: String) throws {
        let source = Probe()
        let hardware = source.hardware()
        source.broken = key
        #expect(try hardware.diagnostics().partialScan)
        source.broken = nil
        source.values[key] = nil
        let result = try hardware.diagnostics()
        #expect(result.partialScan == (key != "Ftst"))
    }

    @Test func failedModeProbeCannotConfirmOtherSpelling() throws {
        let source = Probe()
        source.broken = "F0Md"
        let result = try source.hardware().diagnostics()
        #expect(result.partialScan)
        #expect(result.fans.first?.mode == nil)
    }

    @Test func onlyObservedIdleModeCompletesScan() throws {
        let source = Probe()
        source.values["F0md"] = nil
        source.values["F0Md"] = .byte(3)
        source.values["F0Ac"] = .float(0)
        source.values["F0Tg"] = .float(0)
        let hardware = source.hardware()
        let idle = try hardware.diagnostics()
        #expect(!idle.partialScan)
        #expect(idle.fans.first?.isIdle == true)

        for key in ["F0Ac", "F0Tg"] {
            for value: SMCValue? in [nil, .byte(0), .float(0.1)] {
                source.values[key] = value
                let result = try hardware.diagnostics()
                #expect(result.partialScan)
                #expect(result.fans.first?.isIdle == false)
            }
            source.values[key] = .float(0)
        }
        source.values["F0Md"] = nil
        source.values["F0md"] = .byte(3)
        #expect(try hardware.diagnostics().partialScan)
    }

    @Test func ambiguousModeAloneMakesScanPartial() throws {
        let source = Probe()
        source.values["F0Md"] = .byte(0)
        let result = try source.hardware().diagnostics()
        #expect(result.partialScan)
        #expect(result.fans.first?.mode == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FANATO_READ_ONLY_PROBE"] == "1"))
    func liveReadOnlyDiagnostics() throws {
        let hardware = try SMCHardware()
        let result = try hardware.diagnostics()
        print("Indexed", result.enumeratedKeyCount, "keys, partial", result.partialScan,
              "T* entries", result.temperatures.count, "fans", result.fans)
        #expect(result.enumeratedKeyCount > 0)
        #expect(!result.temperatures.isEmpty)
    }
}
