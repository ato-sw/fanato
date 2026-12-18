import Foundation
import Testing
@testable import FanatoCore

private final class FakeSMC: SMCTransport {
    var keys: [String: SMCValue] = [
        "FNum": .byte(2), "Tp01": .float(50), "Te05": .float(55),
        "Tg05": .float(46), "Ta00": .float(104), "TpZZ": .float(107),
        "F0Md": .byte(0), "F1md": .byte(0)
    ]
    var writes: [String] = []
    var journal: [Set<Int>] = []
    var fail: String?
    var invalidRead: String?
    var ignore: String?
    var fractionalReadback = false
    var ticks = 0
    var manualDelay = 0
    var secondManualDelay: Int?
    var autoDelay = 0
    var targetDelay = 0
    var throwAfterManual = false
    var pending: [Int: [String: SMCValue]] = [:]
    var afterRead: ((String) -> Void)?

    func advance(_ interval: TimeInterval) {
        #expect(interval == 0.05)
        ticks += 1
        for (key, value) in pending.removeValue(forKey: ticks) ?? [:] {
            #expect(journal.last?.contains(Int(String(key.dropFirst().first!))!) == true)
            keys[key] = value
        }
    }

    init() {
        for id in 0...1 {
            keys["F\(id)Ac"] = .float(0)
            keys["F\(id)Mn"] = .float(1000)
            keys["F\(id)Mx"] = .float(5000)
            keys["F\(id)Tg"] = .float(1200)
        }
    }
    func read(_ key: String) throws -> SMCValue? {
        if invalidRead == key { throw SMCError.invalid(key) }
        defer { afterRead?(key) }
        return keys[key]
    }
    func write(_ key: String, _ value: SMCValue) throws {
        writes.append(key)
        #expect(journal.last?.contains(Int(String(key.dropFirst().first!))!) == true)
        if key == fail { throw SMCError.invalid(key) }
        if key == ignore { return }
        let target = key.hasSuffix("Tg")
        if target {
            #expect(keys["F0Md"] == .byte(1))
            if keys["FNum"] == .byte(2) { #expect(keys["F1md"] == .byte(1)) }
        }
        let adoption = key == "F1md" ? secondManualDelay ?? manualDelay : manualDelay
        let delay = target ? targetDelay : (value == .byte(1) ? adoption : autoDelay)
        if delay > 0 {
            pending[ticks + delay, default: [:]][key] = value
        } else {
            keys[key] = value
        }
        if throwAfterManual && value == .byte(1) { throw SMCError.invalid(key) }
        if fractionalReadback && key == "F1Tg" { keys[key] = .float(2200.25) }
    }
    func hardware() -> SMCHardware {
        SMCHardware(transport: self, recovering: [], wait: advance) { self.journal.append($0) }
    }

    func m1Hardware() -> SMCHardware {
        // MacBookPro18,2 diagnostics, in probe order.
        for (key, value) in ["Tg04": Float(28.7), "Tg05": 37.9, "Tg0C": 28.6, "Tg0D": 37.8,
                             "Tg0K": 30.5, "Tg0L": 39.7, "Tg0S": 29.9, "Tg0T": 39.1] {
            keys[key] = .float(value)
        }
        return SMCHardware(transport: self, recovering: [], profile: .m1Max, wait: advance) { self.journal.append($0) }
    }

    func awakeM2Max() {
        for key in SensorProfile.m2Max.keys.values.joined() { keys[key] = .float(50) }
    }

    // Recorded Mac14,6 offsets. Tp16/17/18 sleep with Tp0, not Tp1.
    func sleepBank(_ bank: Int) {
        let suffixes = [
            ["00","01","02","04","05","06","08","09","0A","0C","0D","0E",
             "0W","0X","0Y","0a","0b","0c","0e","0f","0g","0i","0j","0k","16","17","18"],
            ["1A","1B","1C","1E","1F","1G","1I","1J","1K","1M","1N","1O",
             "1g","1h","1i","1k","1l","1m","1o","1p","1q","1s","1t","1u","2G","2H","2I"]
        ][bank]
        let repeatOffsets: [Float] = [0, 6.700, 8.425, 0, 4.633, 5.325]
        let offsets = Array(repeating: repeatOffsets, count: 4).flatMap { $0 }
        for (suffix, offset) in zip(suffixes, offsets + [0, 6.033, 7.425]) {
            keys["Tp" + suffix] = .float(offset)
        }
    }

    func m2Hardware() -> SMCHardware {
        SMCHardware(transport: self, recovering: [], profile: .m2Max, wait: advance, persist: nil)
    }
}

struct SMCTests {
    @Test func m1PairedGPUResamplesZeroAndKeepsWatchingForHeat() throws {
        #expect(SensorProfile.profile(for: "MacBookPro18,2") == .m1Max)
        #expect(SensorProfile.profile(for: "MacBookPro18,1") == .generic)
        let fake = FakeSMC()
        let hardware = fake.m1Hardware()
        fake.keys["F1md"] = nil
        for id in 0...1 {
            fake.keys["F\(id)Md"] = .byte(3)
            fake.keys["F\(id)Tg"] = .float(0)
        }
        for _ in 0..<2 {
            let sample = try hardware.snapshot()
            #expect(sample.temperatures[.cpu] == 52.5)
            #expect(sample.primaryReadings?[.cpu]?.count == 2)
            #expect(abs(try #require(sample.temperatures[.gpu]) - 38.625) < 0.001)
            #expect(sample.hottestKeys[.gpu] == "Tg0L")
        }
        fake.keys["Tg04"] = .float(0)
        let idle = try hardware.snapshot()
        #expect(fake.ticks == 1)
        #expect(idle.primaryReadings?[.gpu]?.count == 4)
        #expect(abs(try #require(idle.temperatures[.gpu]) - 38.625) < 0.001)
        #expect(try hardware.waitingForFanWake())
        fake.keys["Tg04"] = .float(97)
        let awake = try hardware.snapshot()
        #expect(awake.temperatures == idle.temperatures)
        #expect(awake.peaks[.gpu] == 97 && awake.hottestKeys[.gpu] == "Tg04")
        #expect(fake.writes.isEmpty)
    }

    @Test func m1ColdStartRetryPreservesPrimaryAndSecondaryPeaks() throws {
        let fake = FakeSMC()
        let hardware = fake.m1Hardware()
        fake.keys["Tg04"] = .float(0)
        fake.keys["Tg0K"] = .float(97)
        fake.keys["Tg0T"] = .float(93)
        fake.afterRead = { key in
            if key == "Tg0T" {
                fake.keys["Tg04"] = .float(32)
                fake.keys["Tg0K"] = .float(31)
                fake.keys["Tg0T"] = .float(39.1)
                fake.afterRead = nil
            }
        }
        let sample = try hardware.snapshot()
        #expect(fake.ticks == 1)
        #expect(abs(try #require(sample.temperatures[.gpu]) - 38.625) < 0.001)
        #expect(sample.peaks[.gpu] == 97 && sample.hottestKeys[.gpu] == "Tg0K")
        #expect(sample.primaryReadings?[.gpu]?.peak == 93)
        #expect(sample.primaryReadings?[.gpu]?.hottestKey == "Tg0T")
    }

    @Test(arguments: ["Tg05", "Tg0D", "Tg0L", "Tg0T"])
    func m1PrimaryZeroRequiresFreshGPUReadings(_ key: String) throws {
        let fake = FakeSMC()
        let hardware = fake.m1Hardware()
        fake.keys[key] = .float(0)
        let error = try #require(throws: SMCError.self) { try hardware.snapshot() }
        #expect(SMCHardware.canWaitForGPU(error))
        #expect(SMCHardware.sensorLogReason(error)?.contains(key) == true)
        #expect(fake.ticks == 1)
        fake.keys[key] = .float(61)
        #expect(try hardware.snapshot().peaks[.gpu] == 61)
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: ["offset", "low", "forty", "missing", "malformed", "high", "cpu", "fan", "no fans", "no cpu"])
    func m1InactiveGPUCannotMaskOtherFaults(_ fault: String) throws {
        let fake = FakeSMC()
        let hardware = fake.m1Hardware()
        if fault != "no cpu" { _ = try hardware.snapshot() }
        fake.keys["Tg04"] = .float(0)
        fake.keys["Tg05"] = .float(9.2)
        switch fault {
        case "offset": fake.keys["Tg0D"] = .float(9.2) // no accompanying zero
        case "low": fake.keys["Tg05"] = .float(9.1)
        case "forty": fake.keys["Tg0S"] = .float(40)
        case "missing": fake.keys["Tg0S"] = nil
        case "malformed": fake.keys["Tg0S"] = .byte(0)
        case "high": fake.keys["Tg0S"] = .float(126)
        case "cpu": fake.keys["Tp01"] = .float(0)
        case "fan": fake.keys["F1Ac"] = nil
        case "no fans": fake.keys["FNum"] = .byte(0)
        default:
            fake.keys["Tp01"] = nil
            fake.keys["Te05"] = nil
        }
        let error = try #require(throws: (any Error).self) { try hardware.snapshot() }
        #expect(!SMCHardware.canWaitForGPU(error))
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: [Float(0), 9.17, 9.2, 9.24])
    func m1InactiveGPUAtStartupPreservesCPUHistory(_ offset: Float) throws {
        let fake = FakeSMC()
        let hardware = fake.m1Hardware()
        for key in ["Tg04", "Tg0C", "Tg0K", "Tg0S"] { fake.keys[key] = .float(0) }
        for key in ["Tg05", "Tg0D", "Tg0L", "Tg0T"] { fake.keys[key] = .float(offset) }
        let idle = try #require(throws: SMCError.self) { try hardware.snapshot() }
        #expect(SMCHardware.canWaitForGPU(idle))
        fake.keys["Tp01"] = .float(260.6)
        let spike = try #require(throws: (any Error).self) { try hardware.snapshot() }
        #expect(!SMCHardware.canWaitForGPU(spike))
        #expect(spike.localizedDescription.contains("Tp01"))
        for key in ["Tg05", "Tg0D", "Tg0L", "Tg0T"] { fake.keys[key] = .float(52) }
        fake.keys["Tp01"] = .float(0)
        let fault = try #require(throws: (any Error).self) { try hardware.snapshot() }
        #expect(!SMCHardware.canWaitForGPU(fault))
        #expect(fault.localizedDescription.contains("Tp01"))
    }

    @Test func m1GPUOffsetStopsActiveSessionAndReleasesFans() throws {
        let fake = FakeSMC()
        let hardware = fake.m1Hardware()
        var time = 0.0
        let session = Session(open: { hardware }, now: { time }, safe: { true })
        let client = session.connect()
        let request = try JSONEncoder().encode(CoolingRequest(settings: Settings(sensor: .cpu, target: 70)))
        #expect(session.update(client, request).decision != nil)
        fake.keys["Tg04"] = .float(0)
        fake.keys["Tg05"] = .float(9.2)
        time += 2
        #expect(session.update(client, request).error?.contains("Tg05") == true)
        #expect(fake.journal.last == [])
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(0))
        let error = try #require(throws: SMCError.self) { try hardware.snapshot() }
        #expect(SMCHardware.canWaitForGPU(error))
    }

    @Test func cachedTemperatureHandlesOnlyExplicitMissingResponseAsAbsence() throws {
        func present(_ result: UInt8, status: UInt8 = 0, allowMissing: Bool = true) throws -> Bool {
            try AppleSMC.isPresent(result: result, status: status, key: "Tp00", acceptsMissing: allowMissing)
        }
        #expect(try present(0))
        #expect(try !present(0x84))
        #expect(throws: SMCError.self) { try present(0x84, allowMissing: false) }
        #expect(throws: SMCError.self) { try present(0x84, status: 1) }
        #expect(throws: SMCError.self) { try present(0x80) }
    }

    @Test func modelSpecificProbesAreAveragedOnceAndPeaksStayIndependent() throws {
        #expect(SensorProfile.profile(for: "Mac14,6") == .m2Max)
        #expect(SensorProfile.profile(for: "Mac14,5") == .generic)
        #expect(SensorProfile.profile(for: "") == .generic)
        let fake = FakeSMC()
        fake.awakeM2Max()
        let hardware = fake.m2Hardware()
        for key in "Tp01 Tp05 Tp09 Tp0D Tp0X Tp0b Tp0f Tp0j".split(separator: " ") {
            fake.keys[String(key)] = .float(80)
        }
        for key in "Tp1B Tp1F Tp1J Tp1N Tp1h Tp1l Tp1p Tp1t".split(separator: " ") {
            fake.keys[String(key)] = .float(70)
        }
        for key in "Tg0X Tg0f Tg0j Tg1h Tg1l Tg2X Tg2f Tg3Z".split(separator: " ") {
            fake.keys[String(key)] = .float(62)
        }
        fake.keys["Te05"] = .float(60)
        fake.keys["Tp17"] = .float(88)
        fake.keys["Tp1K"] = .float(96)
        fake.keys["Tg0W"] = .float(73)
        for unused in ["Tg05", "Tp0V", "Tf00", "ftE0", "TCMb"] { fake.keys[unused] = .float(115) }
        let result = try hardware.snapshot()
        #expect(result.temperatures == [.cpu: 70, .gpu: 62])
        #expect(result.peaks == [.cpu: 96, .gpu: 73])
        #expect(result.hottestKeys == [.cpu: "Tp1K", .gpu: "Tg0W"])
        var controller = Controller()
        let decision = try controller.step(snapshot: result, settings: Settings(sensor: .cpu, target: 70), now: 0)
        let trace = try #require(decision.trace)
        #expect(trace.cpuPrimaryPeak == 80 && trace.cpuPrimaryCount == 17)
        #expect(trace.cpuPrimaryHottestKey == "Tp01")
        #expect(trace.gpuPrimaryPeak == 62 && trace.gpuPrimaryCount == 8)
        #expect(trace.gpuPrimaryHottestKey == "Tg0X")
        #expect(trace.cpuPeak == 96 && trace.gpuPeak == 73)
        #expect(trace.fans.allSatisfy { $0.requestedRPM < 5000 })
        fake.keys["TCMz"] = .float(99)
        #expect(try hardware.snapshot().hottestKeys[.cpu] == "TCMz")
        #expect(fake.writes.isEmpty)
    }

    @Test func m2BanksCanSleepAtStartupSwitchAndWake() throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.sleepBank(0)
        let hardware = fake.m2Hardware()
        fake.keys["Te05"] = .float(60)
        #expect(try hardware.snapshot().temperatures[.cpu] == 55)
        fake.awakeM2Max()
        fake.sleepBank(1)
        fake.keys["Tp01"] = .float(82)
        let partial = try hardware.snapshot()
        #expect(partial.temperatures[.cpu] == 52)
        #expect(partial.primaryReadings?[.cpu]?.count == 9)
        #expect(partial.primaryReadings?[.cpu]?.peak == 82)
        fake.sleepBank(0)
        fake.keys["Te05"] = .float(68)
        fake.keys["TCMz"] = .float(96)
        let idle = try hardware.snapshot()
        #expect(idle.temperatures[.cpu] == 68)
        #expect(idle.peaks[.cpu] == 96)
        #expect(idle.primaryReadings?[.cpu]?.count == 1)
        #expect(idle.primaryReadings?[.cpu]?.peak == 68)
        fake.awakeM2Max()
        fake.keys["Te05"] = .float(62)
        #expect(try hardware.snapshot().temperatures[.cpu] == 54)
        #expect(fake.ticks == 0)
    }

    @Test(arguments: ["Te05", "Te04", "TCMz", "Tp00", "Tp17", "Tp1u", "Tg3Z"])
    func m2IdleBanksRequireCompleteReadings(_ key: String) {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.sleepBank(0)
        fake.sleepBank(1)
        fake.keys[key] = nil
        #expect(throws: (any Error).self) { try fake.m2Hardware().snapshot() }
        #expect(fake.ticks == 1)
        #expect(fake.writes.isEmpty)
    }

    @Test func m2FirstSampleSplitRefreshRetriesAndProtectsHotObservation() throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.sleepBank(0)
        fake.keys["Tp0g"] = .float(99)
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            fake.advance(interval)
            fake.sleepBank(0)
        }, persist: nil)
        let result = try hardware.snapshot()
        #expect(result.hottestKeys[.cpu] == "Tp0g")
        #expect(result.peaks[.cpu] == 99)
        #expect(result.temperatures[.cpu] == 50)
        #expect(fake.ticks == 1)
        fake.keys["Tp0g"] = .float(8.1)
        #expect(throws: (any Error).self) { try fake.m2Hardware().snapshot() }
    }

    @Test(arguments: [true, false])
    func m2ObservedFifteenKeyTransitionGetsOneFinalRetry(settles: Bool) throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.sleepBank(0)
        // Mac14,6 capture. The first four triplets remained live while
        // Tp0W through Tp18 already had the complete idle signature.
        let live: [String: Float] = [
            "Tp00": 51.662, "Tp01": 58.362, "Tp02": 73.331,
            "Tp04": 52.194, "Tp05": 56.827, "Tp06": 65.825,
            "Tp08": 53.149, "Tp09": 59.849, "Tp0A": 73.566,
            "Tp0C": 52.245, "Tp0D": 56.878, "Tp0E": 65.075
        ]
        for (key, value) in live { fake.keys[key] = .float(value) }
        var waits: [TimeInterval] = []
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            waits.append(interval)
            if waits.count == 2 && settles { fake.sleepBank(0) }
        }, persist: nil)
        if settles {
            let result = try hardware.snapshot()
            #expect(result.temperatures[.cpu] == 50)
            #expect(result.hottestKeys[.cpu] == "Tp0A")
            #expect(result.primaryReadings?[.cpu]?.count == 9)
            #expect(result.primaryReadings?[.cpu]?.hottestKey == "Tp09")
            #expect(result.primaryReadings?[.cpu]?.peak == Double(Float(59.849)))
        } else {
            #expect(throws: (any Error).self) { try hardware.snapshot() }
        }
        #expect(waits == [0.05, 1.1])
        #expect(fake.writes.isEmpty)
    }

    @Test func m2PeakChannelsAtFortyRequireCorroboration() throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        let hardware = fake.m2Hardware()
        fake.keys["Tp00"] = .float(29)
        fake.keys["Tp01"] = .float(35.7)
        fake.keys["Tp02"] = .float(40)
        #expect(try hardware.snapshot().peaks[.cpu] == 50)
        fake.keys["Tp00"] = .float(28)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        fake.sleepBank(0)
        fake.sleepBank(1)
        fake.keys["Te04"] = .float(31.9)
        fake.keys["Te05"] = .float(38)
        fake.keys["Te06"] = .float(40)
        fake.keys["TCMz"] = .float(40)
        #expect(try hardware.snapshot().peaks[.cpu] == 40)
        fake.keys["Te04"] = .float(31)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        fake.keys["Te04"] = .float(31.9)
        fake.keys["Te06"] = .float(47)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
    }

    @Test(arguments: [("Tp1K", 1), ("Tp0Y", 0), ("Tp1G", 1), ("Tp18", 0), ("Tp2I", 1)], [true, false])
    func m2IdleSpikeWaitsForFirmwareRefresh(probe: (String, Int), settles: Bool) throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        let (key, bank) = probe
        fake.sleepBank(bank)
        // First the sleeping probe spikes, then the firmware peak mirrors
        // it. Both persisted for nearly a second in the Tp1K capture.
        let spike: SMCValue = switch key {
        case "Tp1K": .float(265.7843628)
        case "Tp18": .float(260.6)
        default: .float(260.8)
        }
        fake.keys[key] = spike
        fake.keys["TCMz"] = .float(79.722)
        var waits: [TimeInterval] = []
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            waits.append(interval)
            fake.keys["TCMz"] = spike
            if waits.count == 2 && settles {
                fake.sleepBank(bank)
                fake.keys["TCMz"] = .float(74)
            }
        }, persist: nil)
        if settles {
            let result = try hardware.snapshot()
            #expect(result.temperatures[.cpu] == 50)
            #expect(result.peaks[.cpu] == Double(Float(79.722)))
            #expect(result.hottestKeys[.cpu] == "TCMz")
        } else {
            let error = #expect(throws: (any Error).self) { try hardware.snapshot() }
            #expect(error?.localizedDescription.contains(key) == true)
            #expect(error?.localizedDescription.contains("out-of-range") == true)
        }
        #expect(waits == [0.05, 1.1])
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: ["Tp0Y", "Tp18", "Tp2I", "TCMz"])
    func m2TransientSpikeNeedsFreshScanAndKeepsRealHeat(_ key: String) throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.keys[key] = .float(260.8)
        fake.keys["Tp1B"] = .float(95)
        fake.keys["Tp1C"] = .float(125)
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            fake.advance(interval)
            fake.awakeM2Max()
        }, persist: nil)
        let result = try hardware.snapshot()
        #expect(fake.ticks == 1)
        #expect(result.temperatures[.cpu] == 50)
        #expect(result.peaks[.cpu] == 125)
        #expect(result.hottestKeys[.cpu] == "Tp1C")
        #expect(result.primaryReadings?[.cpu]?.peak == 95)
        var controller = Controller()
        let decision = try controller.step(snapshot: result, settings: Settings(sensor: .cpu, target: 70), now: 0)
        #expect(decision.rpms == [5000, 5000])
        #expect(try hardware.snapshot().peaks[.cpu] == 50)
    }

    @Test(arguments: [0, 1, 2], [true, false])
    func m2FirmwarePeakAloneGetsOneRefresh(sleepingBanks: Int, settles: Bool) throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        for bank in 0..<sleepingBanks { fake.sleepBank(bank) }
        fake.keys["TCMz"] = .float(260.9)
        var waits: [TimeInterval] = []
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            waits.append(interval)
            if waits.count == 2 && settles { fake.keys["TCMz"] = .float(54) }
        }, persist: nil)
        if settles {
            let result = try hardware.snapshot()
            #expect(result.temperatures[.cpu] == 50)
            #expect(result.peaks[.cpu] == 54)
            #expect(result.primaryReadings?[.cpu]?.count == 17 - sleepingBanks * 8)
        } else {
            let error = try #require(throws: (any Error).self) { try hardware.snapshot() }
            let reason = try #require(SMCHardware.sensorLogReason(error))
            #expect(reason.contains("TCMz"))
            #expect(reason.contains("260.9"))
            #expect(reason.contains("3 CPU scans"))
        }
        #expect(waits == [0.05, 1.1])
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: [true, false])
    func m2ChangingSpikesAcrossBanksRequireCleanScan(settles: Bool) throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.keys["Tp0Y"] = .float(256)
        fake.keys["TCMz"] = .float(260.9)
        fake.keys["Tp1B"] = .float(92)
        var waits: [TimeInterval] = []
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            waits.append(interval)
            if waits.count == 1 {
                fake.sleepBank(0)
                for key in ["Tp00", "Tp01", "Tp02"] { fake.keys[key] = .float(50) }
                fake.keys["Tp0k"] = .float(260.8)
                fake.keys["Tp1B"] = .float(60)
                fake.keys["Tp1K"] = .float(Float(270).nextDown)
                fake.keys["Tp1u"] = .float(98)
            } else if settles {
                fake.sleepBank(0)
                fake.sleepBank(1)
                fake.keys["TCMz"] = .float(52)
            }
        }, persist: nil)
        if settles {
            let result = try hardware.snapshot()
            #expect(result.temperatures[.cpu] == 50)
            #expect(result.primaryReadings?[.cpu]?.count == 1)
            #expect(result.primaryReadings?[.cpu]?.peak == 92)
            #expect(result.primaryReadings?[.cpu]?.hottestKey == "Tp1B")
            #expect(result.peaks[.cpu] == 98)
            #expect(result.hottestKeys[.cpu] == "Tp1u")
        } else {
            let error = try #require(throws: (any Error).self) { try hardware.snapshot() }
            let reason = try #require(SMCHardware.sensorLogReason(error))
            #expect(reason.contains("Tp0k"))
            #expect(reason.contains("3 affected"))
        }
        #expect(waits == [0.05, 1.1])
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: ["Tp1u", "Te05", "TCMz"])
    func m2ClearedSpikeCannotHideMissingReading(_ key: String) {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.sleepBank(0)
        fake.sleepBank(1)
        fake.keys["TCMz"] = .float(260.9)
        var waits: [TimeInterval] = []
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            waits.append(interval)
            if waits.count == 2 {
                fake.keys["TCMz"] = .float(51)
                fake.keys[key] = nil
            }
        }, persist: nil)
        let error = #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(error?.localizedDescription.contains(key) == true)
        #expect(waits == [0.05, 1.1])
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: [
        (0, "Tp0g", "Tp0A"), (0, "Tp18", "Tp0A"), (0, "Tp0g", "Tp18"),
        (1, "Tp1q", "Tp1K"), (1, "Tp2I", "Tp1K"), (1, "Tp1q", "Tp2I")
    ], [true, false])
    func m2MirroredSpikeMovesWithinAnIdleBank(move: (Int, String, String), otherIdle: Bool) throws {
        let (bank, first, second) = move
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.sleepBank(bank)
        let other = bank == 1 ? "Tp01" : "Tp1B"
        if otherIdle { fake.sleepBank(1 - bank) }
        fake.keys[first] = .float(263.675)
        fake.keys["TCMz"] = .float(97)
        var waits: [TimeInterval] = []
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            waits.append(interval)
            if waits.count == 1 {
                fake.keys["TCMz"] = fake.keys[first]
                fake.keys[otherIdle ? "Te05" : other] = .float(93)
            } else {
                fake.sleepBank(bank)
                fake.keys[second] = .float(262.081)
                fake.keys["TCMz"] = fake.keys[second]
                fake.keys[otherIdle ? "Te05" : other] = .float(50)
            }
        }, persist: nil)
        let result = try hardware.snapshot()
        #expect(result.temperatures[.cpu] == 50)
        #expect(result.peaks[.cpu] == 97)
        #expect(result.hottestKeys[.cpu] == "TCMz")
        #expect(result.primaryReadings?[.cpu]?.peak == 93)
        #expect(result.primaryReadings?[.cpu]?.count == (otherIdle ? 1 : 9))
        #expect(waits == [0.05, 1.1])
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: ["sameProbe", "sameValue", "otherBank", "otherBankAux", "noMirror", "badMirror",
                      "extraSpike", "extraAuxSpike",
                      "firmwareOnly", "wrongOffset", "liveTriplet", "mixedOther", "missingOther",
                      "missingEfficiency", "unconfirmedForty"], [1, 2])
    func m2AmbiguousSpikeRotationStillFails(fault: String, badRetry: Int) {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.sleepBank(1)
        fake.keys["Tp1q"] = .float(263.675)
        fake.keys["TCMz"] = fake.keys["Tp1q"]
        var waits: [TimeInterval] = []
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            waits.append(interval)
            fake.awakeM2Max()
            fake.sleepBank(1)
            let first = waits.count == 1
            let probe = first ? "Tp1q" : "Tp1K"
            let alternate = first ? "Tp1K" : "Tp1q"
            let value: SMCValue = .float(first ? 263.675 : 262.081)
            fake.keys[probe] = value
            fake.keys["TCMz"] = value
            guard waits.count == badRetry else { return }
            switch fault {
            case "sameProbe":
                fake.sleepBank(1)
                fake.keys[alternate] = value
            case "sameValue":
                fake.keys[probe] = .float(first ? 262.081 : 263.675)
                fake.keys["TCMz"] = fake.keys[probe]
            case "otherBank", "otherBankAux":
                fake.sleepBank(1)
                fake.sleepBank(0)
                fake.keys[fault == "otherBank" ? "Tp0g" : "Tp18"] = value
            case "noMirror": fake.keys["TCMz"] = .float(52)
            case "badMirror": fake.keys["TCMz"] = .float(260.9)
            case "extraSpike": fake.keys["Tp1u"] = value
            case "extraAuxSpike": fake.keys["Tp2I"] = value
            case "firmwareOnly": fake.sleepBank(1)
            case "wrongOffset": fake.keys["Tp2I"] = .float(7.5)
            case "liveTriplet":
                for key in ["Tp1A", "Tp1B", "Tp1C"] { fake.keys[key] = .float(50) }
            case "mixedOther":
                fake.sleepBank(0)
                for key in ["Tp00", "Tp01", "Tp02"] { fake.keys[key] = .float(50) }
            case "missingOther": fake.keys["Tp00"] = nil
            case "missingEfficiency": fake.keys["Te04"] = nil
            case "unconfirmedForty": fake.keys["Te06"] = .float(40)
            default: Issue.record("Unknown fault")
            }
        }, persist: nil)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        let invalid = ["wrongOffset", "missingOther", "missingEfficiency", "unconfirmedForty"]
        let shortOnly = badRetry == 1 && invalid.contains(fault)
        #expect(waits == (shortOnly ? [0.05] : [0.05, 1.1]))
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: ["wrongOffset", "ambiguousPeak", "missingEfficiency", "missingOtherBank",
                      "uncorroboratedForty", "incompleteRetry"])
    func m2UnconfirmedSpikeGetsOnlyShortRetry(_ scenario: String) {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.keys["Tp0Y"] = .float(260.8)
        switch scenario {
        case "wrongOffset", "ambiguousPeak", "missingEfficiency":
            fake.sleepBank(0)
            fake.keys["Tp0Y"] = .float(260.8)
            if scenario == "wrongOffset" { fake.keys["Tp18"] = .float(7.5) }
            if scenario == "ambiguousPeak" { fake.keys["TCMz"] = .float(40) }
            if scenario == "missingEfficiency" { fake.keys["Te05"] = nil }
        case "missingOtherBank": fake.keys["Tp1A"] = nil
        case "uncorroboratedForty": fake.keys["Te06"] = .float(40)
        default: break
        }
        let hardware = SMCHardware(transport: fake, recovering: [], profile: .m2Max, wait: { interval in
            fake.advance(interval)
            if scenario == "incompleteRetry" {
                fake.keys["Tp0Y"] = .float(50)
                fake.keys["Tp1u"] = nil
            }
        }, persist: nil)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(fake.ticks == 1)
    }

    @Test(arguments: ["Tp18", "Tp2I"])
    func m2InvalidAuxiliaryReadingFailsImmediately(_ key: String) {
        #expect(!SensorProfile.generic.isPossibleFirmwareSpike(key, 260.6))
        for invalid in [SMCValue.byte(1), .float(.nan), .float(125.1), .float(Float(256).nextDown), .float(270)] {
            let fake = FakeSMC()
            fake.awakeM2Max()
            fake.keys[key] = invalid
            fake.keys["TCMz"] = .float(260.6)
            #expect(throws: (any Error).self) { try fake.m2Hardware().snapshot() }
            #expect(fake.ticks == 0)
            #expect(fake.writes.isEmpty)
        }
    }

    @Test(arguments: ["generic", "Tp0W", "Tp0X", "Tp16", "Tp17", "Tp2G", "Tp2H",
                      "Te06", "Tg1l", "low", "high", "badMirror"])
    func unrecognizedExcessiveTemperatureNeverRetried(_ scenario: String) {
        let fake = FakeSMC()
        fake.awakeM2Max()
        fake.keys["Tp0Y"] = .float(260.8)
        switch scenario {
        case "generic": break
        case "badMirror": fake.keys["TCMz"] = .float(270)
        case "low": fake.keys["Tp0Y"] = .float(255.99)
        case "high": fake.keys["Tp0Y"] = .float(270)
        default:
            fake.keys["Tp0Y"] = .float(50)
            fake.keys[scenario] = .float(260.8)
        }
        let hardware = scenario == "generic" ? fake.hardware() : fake.m2Hardware()
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(fake.ticks == 0)
    }

    @Test func m2ExactFortyRequiresMatchingCalibration() throws {
        let fake = FakeSMC()
        fake.awakeM2Max()
        let hardware = fake.m2Hardware()
        fake.keys["Tp00"] = .float(40)
        fake.keys["Tp01"] = .float(46.7)
        fake.keys["Te04"] = .float(33.9)
        fake.keys["Te05"] = .float(40)
        fake.keys["Tg0W"] = .float(33.433)
        fake.keys["Tg0X"] = .float(40)
        #expect(try hardware.snapshot().temperatures[.gpu] == 48.75)
        #expect(fake.ticks == 0)
        fake.keys["Te04"] = .float(72)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(fake.ticks == 1)
    }

    @Test func bothFansSettleWithinSharedBudgets() throws {
        let fake = FakeSMC(), hardware = fake.hardware()
        fake.manualDelay = 20
        fake.targetDelay = 20
        fake.autoDelay = 20
        try hardware.apply([2000, 2100])
        #expect(fake.ticks == 41)
        #expect(fake.keys["F1Tg"] == .float(2100))
        try hardware.apply([2100, 2200])
        #expect(fake.ticks == 61)
        try hardware.restore()
        #expect(fake.ticks == 83)
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(0))
        #expect(fake.journal.last == [])
    }

    @Test(arguments: [true, false])
    func failedSetupCatchesLateManualTransition(throwAfterWrite: Bool) {
        let fake = FakeSMC(), hardware = fake.hardware()
        fake.throwAfterManual = throwAfterWrite
        fake.manualDelay = throwAfterWrite ? 26 : 28
        fake.autoDelay = 2
        #expect(throws: FanControlError.self) { try hardware.apply([2000, 2100]) }
        fake.advance(0.05)
        #expect(!fake.writes.contains("F0Tg"))
        #expect(fake.writes.filter { $0 == "F0Md" }.count == 3)
        #expect(fake.pending.isEmpty)
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(0))
        #expect(fake.journal.last == [])
    }

    @Test func targetDriftWhileWaitingForOtherModePreventsAllTargets() {
        let fake = FakeSMC(), hardware = fake.hardware()
        fake.secondManualDelay = 20
        fake.pending[8] = ["F0Tg": .float(2600)]
        let error = #expect(throws: FanControlError.self) { try hardware.apply([2000, 2100]) }
        #expect(error?.localizedDescription.contains("target changed during setup (F0Tg=2600") == true)
        #expect(fake.writes.allSatisfy { !$0.hasSuffix("Tg") })
        #expect(fake.keys["F0Tg"] == .float(2600))
        #expect(fake.keys["F1md"] == .byte(0))
        #expect(fake.journal.last == [])
    }

    @Test func staleDuringAcquisitionNeverWritesTarget() {
        let fake = FakeSMC(), hardware = fake.hardware()
        fake.manualDelay = 20
        #expect(throws: (any Error).self) {
            try hardware.apply([2000, 2100], whileSafe: { fake.ticks < 2 })
        }
        #expect(fake.writes == ["F0Md", "F1md", "F0Md", "F1md", "F0Md", "F1md"])
        #expect(fake.pending.isEmpty)
        #expect(fake.journal.last == [])
    }

    @Test func otherOwnerAppearingDuringJournalSaveIsLeftAlone() {
        let fake = FakeSMC()
        let hardware = SMCHardware(transport: fake, recovering: [], wait: fake.advance) { ids in
            fake.journal.append(ids)
            if ids.contains(1) { fake.keys["F1md"] = .byte(1) }
        }
        let failure = #expect(throws: FanControlError.self) { try hardware.apply([2000, 2100]) }
        #expect(failure?.conflictingFan == 1)
        #expect(fake.keys["F1md"] == .byte(1))
        #expect(fake.writes == ["F0Md", "F0Md"])
        #expect(fake.journal.last == [])
    }

    @Test func transientAutoReadDoesNotClearOwnership() throws {
        let fake = FakeSMC(), hardware = fake.hardware()
        try hardware.apply([2000, 2100])
        fake.pending[fake.ticks + 1] = ["F0Md": .byte(1)]
        #expect(throws: (any Error).self) { try hardware.restore() }
        #expect(hardware.managed == [0])
        #expect(fake.journal.last == [0])
        try hardware.restore()
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.journal.last == [])
    }

    @Test func restartObservesLateManualAndRetainsJournalUntilStableAuto() throws {
        let fake = FakeSMC()
        fake.journal = [[0]]
        fake.keys["F1md"] = .byte(1)
        fake.pending[26] = ["F0Md": .byte(1)]
        fake.autoDelay = 20
        let hardware = SMCHardware(transport: fake, recovering: [0], wait: fake.advance) { fake.journal.append($0) }
        #expect(throws: (any Error).self) { try hardware.restore() }
        #expect(fake.journal.last == [0])
        #expect(hardware.managed == [0])
        while fake.ticks < 46 { fake.advance(0.05) }
        try hardware.restore()
        #expect(fake.writes == ["F0Md", "F0Md"])
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(1))
        #expect(fake.journal.last == [])
    }

    @Test func activeSessionIncreasesToMaximumAtOtherGroupAverageUntilStopped() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        #expect(try hardware.snapshot().hottestKeys == [.cpu: "Te05", .gpu: "Tg05"])
        var time = 0.0
        let session = Session(open: { hardware }, now: { time }, safe: { true })
        let client = session.connect()
        let request = try JSONEncoder().encode(CoolingRequest(settings: Settings(sensor: .gpu, target: 70)))
        #expect(session.update(client, request).decision != nil)
        fake.keys["Tp01"] = .float(90.5)
        time += 2
        let spike = try #require(session.update(client, request).decision)
        #expect(spike.trace?.cpuPeak == 90.5)
        #expect(spike.trace?.cpuMean == 72.75)
        #expect(spike.rpms.allSatisfy { $0 < 5000 })
        fake.keys["Te05"] = .float(89.5)
        time += 2
        let reply = session.update(client, request)
        #expect(reply.decision?.trace?.cpuMean == 90)
        #expect(reply.decision?.trace?.fans.allSatisfy { $0.reasons == [.fullAverage] } == true)
        #expect(reply.decision?.rpms == [5000, 5000])
        #expect(reply.error == nil)
        #expect(fake.keys["F0Tg"] == .float(5000))
        #expect(fake.keys["F1Tg"] == .float(5000))
        #expect(reply.conflictingFan == nil)
        #expect(session.stop(client) == nil)
        #expect(fake.journal.last == [])
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(0))
    }

    @Test func onlyPreexistingManualReportsConflict() throws {
        let request = try JSONEncoder().encode(CoolingRequest(settings: Settings(sensor: .cpu, target: 70)))
        for (mode, reason) in [(1, "already in manual"), (2, "unsupported mode"), (0, "rejected manual")] {
            let fake = FakeSMC()
            fake.keys["F1md"] = .byte(UInt8(mode))
            fake.ignore = "F1md"
            let session = Session(open: fake.hardware, now: { 0 }, safe: { true })
            let reply = session.update(session.connect(), request)
            #expect(reply.conflictingFan == (mode == 1 ? 1 : nil))
            #expect(reply.error?.contains(reason) == true)
            #expect(reply.error?.contains("Fan 2") == true)
            #expect(reply.error?.contains("F1md") == true)
            if mode != 0 { #expect(fake.writes.isEmpty) }
            #expect(fake.keys["F0Md"] == .byte(0))
        }
    }

    @Test func lostModeEndsControlWithoutConflictHint() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        try hardware.apply([2000, 2100])
        fake.keys["F1md"] = .byte(0)
        fake.writes.removeAll()
        let error = #expect(throws: FanControlError.self) { try hardware.apply([2100, 2200]) }
        #expect(error?.localizedDescription.contains("lost manual mode before update (F1md=0)") == true)
        #expect(error?.conflictingFan == nil)
        #expect(fake.writes == ["F0Md"])
        #expect(hardware.managed.isEmpty)
    }

    @Test func secondTargetDriftStopsBothBeforeAnyNewTarget() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        try hardware.apply([2000, 2100])
        fake.keys["F1Tg"] = .float(5000)
        fake.writes.removeAll()
        let error = #expect(throws: FanControlError.self) { try hardware.apply([2100, 2200]) }
        #expect(error?.localizedDescription.contains("target changed before update (F1Tg=5000") == true)
        #expect(error?.conflictingFan == nil)
        #expect(fake.writes == ["F0Md", "F1md"])
        #expect(hardware.managed.isEmpty)
    }

    @Test func wholeTargetsWithinBoundsAndExactReadback() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        fake.keys["F0Mn"] = .float(1000.25)
        fake.keys["F1Mx"] = .float(4999.75)
        try hardware.apply([1000.25, 4999.75])
        #expect(fake.keys["F0Tg"] == .float(1001))
        #expect(fake.keys["F1Tg"] == .float(4999))
        try hardware.apply([2000.75, 2300.25])
        #expect(fake.keys["F0Tg"] == .float(2001))
        #expect(fake.keys["F1Tg"] == .float(2300))
        fake.fractionalReadback = true
        let error = #expect(throws: FanControlError.self) { try hardware.apply([2100, 2200.25]) }
        #expect(error?.localizedDescription.contains("target readback failed (F1Tg=2200.25") == true)
        #expect(error?.conflictingFan == nil)
        #expect(hardware.managed.isEmpty)
    }

    @Test(arguments: [nil, Float(0), Float(40), Float(6.7)])
    func transientSensorLossResamplesWholeGroupAndKeepsPeak(dropout: Float?) throws {
        let fake = FakeSMC()
        fake.keys["Tp00"] = .float(62)
        let hardware = SMCHardware(transport: fake, recovering: [], wait: { interval in
            fake.advance(interval)
            fake.keys["Tp00"] = .float(60)
            fake.keys["Tp01"] = .float(63)
            fake.keys["Te05"] = .float(66)
        }, persist: nil)
        _ = try hardware.snapshot()
        fake.keys["Tp00"] = dropout.map(SMCValue.float)
        fake.keys["Te05"] = .float(98)
        let sample = try hardware.snapshot()
        #expect(fake.ticks == 1)
        #expect(sample.temperatures[.cpu] == 63)
        #expect(sample.peaks[.cpu] == 98)
        #expect(sample.hottestKeys[.cpu] == "Te05")
        #expect(try hardware.snapshot().peaks[.cpu] == 66)
        #expect(fake.writes.isEmpty)
    }

    @Test func splitRefreshDoesNotEndAnActiveSession() throws {
        // Mac14,6. Combine the sleeping prefix through Tp0b with the
        // newly awake suffix, approximating a refresh mid-read.
        let fake = FakeSMC()
        let awake: [String: Float] = [
            "Tp00": 54.31, "Tp01": 61.01, "Tp0b": 58.95, "Tp0c": 64.79, "Tp0g": 73.66,
            "Tp1E": 55.82, "Tp1F": 60.45, "Tp1G": 70.51
        ]
        let sleeping: [String: Float] = [
            "Tp00": 0, "Tp01": 6.7, "Tp0b": 4.633, "Tp0c": 5.325, "Tp0g": 8.425
        ]
        func setKeys(_ values: [String: Float]) {
            for (key, value) in values { fake.keys[key] = .float(value) }
        }
        setKeys(awake)
        var resumeBank = false
        let hardware = SMCHardware(transport: fake, recovering: [], wait: { delay in
            fake.advance(delay)
            if resumeBank { setKeys(awake) }
        }, persist: { fake.journal.append($0) })
        var time = 0.0
        let session = Session(open: { hardware }, now: { time }, safe: { true })
        let client = session.connect()
        let request = try JSONEncoder().encode(CoolingRequest(settings: Settings(sensor: .cpu, target: 60)))
        #expect(session.update(client, request).decision != nil)
        setKeys(sleeping)
        time += 2
        #expect(session.update(client, request).decision != nil)
        setKeys(["Tp0c": 64.79, "Tp0g": 73.66])
        resumeBank = true
        let ticks = fake.ticks
        fake.writes.removeAll()
        time += 2
        #expect(session.update(client, request).decision != nil)
        #expect(fake.ticks == ticks + 1)
        #expect(fake.writes == ["F0Tg", "F1Tg"])
        #expect(hardware.managed == [0, 1])
        time += 2
        #expect(session.update(client, request).decision != nil)
        #expect(session.stop(client) == nil)
        #expect(fake.journal.last == [])
    }

    @Test func persistentInactiveSlotReportsReading() throws {
        let fake = FakeSMC(), hardware = fake.hardware()
        fake.keys["Tp00"] = .float(66)
        _ = try hardware.snapshot()
        fake.keys["Tp00"] = .float(0)
        let error = #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(error?.localizedDescription.contains("Tp00") == true)
        #expect(error?.localizedDescription.contains("0.0 °C") == true)
        #expect((1...2).contains(fake.ticks))
        #expect(fake.writes.isEmpty)
    }

    @Test func thrownSensorResponseIsDistinctFromMissingKey() throws {
        let fake = FakeSMC(), hardware = fake.hardware()
        fake.keys["Tp00"] = .float(66)
        _ = try hardware.snapshot()
        fake.invalidRead = "Tp00"
        let response = #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(response?.localizedDescription.contains("Tp00") == true)
        #expect(response?.localizedDescription.contains("response") == true)
        if let response { #expect(SMCHardware.sensorLogReason(response) == response.localizedDescription) }
        #expect(SMCHardware.sensorLogReason(SMCError.invalid("anything")) == nil)
        #expect(fake.ticks == 0)
        fake.invalidRead = nil
        fake.keys["Tp00"] = nil
        let missing = #expect(throws: (any Error).self) { try hardware.snapshot() }
        #expect(missing?.localizedDescription.contains("Tp00") == true)
        #expect(missing?.localizedDescription.contains("unavailable") == true)
        #expect(fake.ticks == 1)
        #expect(fake.writes.isEmpty)
    }

    @Test func malformedOrExcessiveTemperatureNeverRetried() throws {
        for invalid in [SMCValue.byte(1), .float(.nan), .float(125.1)] {
            let fake = FakeSMC(), hardware = fake.hardware()
            fake.keys["Tp00"] = .float(60)
            _ = try hardware.snapshot()
            fake.keys["Tp00"] = .float(0)
            fake.keys["Te05"] = invalid
            #expect(throws: (any Error).self) { try hardware.snapshot() }
            #expect(fake.ticks == 0)
            #expect(fake.writes.isEmpty)
        }
    }

    @Test func failedFanReadDoesNotCommitSensorHistoryOrKeyCache() throws {
        let fake = FakeSMC(), hardware = fake.hardware()
        fake.keys["Tp00"] = .float(65)
        fake.keys["F0Ac"] = .byte(1)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        fake.keys["F0Ac"] = .float(1500)
        fake.keys["Tp00"] = .float(0)
        fake.keys["Tp04"] = .float(93)
        let sample = try hardware.snapshot()
        #expect(sample.peaks[.cpu] == 93)
        #expect(fake.ticks == 0)
        #expect(fake.writes.isEmpty)
    }

    @Test func hotCoreSentinelEndsSession() throws {
        let fake = FakeSMC()
        fake.keys["Te05"] = .float(89)
        var time = 0.0
        let session = Session(open: fake.hardware, now: { time }, safe: { true })
        let client = session.connect()
        let request = try JSONEncoder().encode(CoolingRequest(settings: Settings(sensor: .gpu, target: 70)))
        #expect(session.update(client, request).decision != nil)
        time += 2
        fake.keys["Te05"] = .float(40)
        #expect(session.update(client, request).error != nil)
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(0))
        fake.keys["Te05"] = .float(60)
        time += 2
        #expect(session.update(client, request).error != nil)
        #expect(fake.journal.last == [])
    }

    @Test func droppedCoreDoesNotHideBehindCoolerCore() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        fake.keys["Te05"] = .float(89)
        #expect(try hardware.snapshot().peaks[.cpu] == 89)
        fake.keys["Te05"] = .float(0)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        fake.keys["Te05"] = .float(40)
        #expect(throws: (any Error).self) { try hardware.snapshot() }
        fake.keys["Te05"] = .float(66)
        #expect(try hardware.snapshot().peaks[.cpu] == 66)
    }

    @Test(arguments: [nil, Float(0), Float(40), Float(-1)])
    func sleepingCPUBanksSwitchWithoutLosingTelemetry(unused: Float?) throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        if let unused {
            fake.keys["Tp04"] = .float(unused)
            fake.keys["Tp1h"] = .float(unused)
        }
        // Subsets of each bank on Mac14,6 alternate between live values
        // and zero plus small offsets. Te05 is independently active.
        fake.keys["Tp00"] = .float(64)
        fake.keys["Tp01"] = .float(71)
        fake.keys["Tp0g"] = .float(93)
        fake.keys["Tp1E"] = .float(0)
        fake.keys["Tp1F"] = .float(4.633)
        fake.keys["Tp1G"] = .float(5.325)
        let first = try hardware.snapshot()
        #expect(first.temperatures[.cpu] == 70.75)
        #expect(first.peaks[.cpu] == 93)

        fake.keys["Tp00"] = .float(0)
        fake.keys["Tp01"] = .float(6.700)
        fake.keys["Tp0g"] = .float(8.425)
        fake.keys["Tp1E"] = .float(57)
        fake.keys["Tp1F"] = .float(62)
        fake.keys["Tp1G"] = .float(70)
        let second = try hardware.snapshot()
        #expect(second.temperatures[.cpu] == 61)
        #expect(second.hottestKeys[.cpu] == "Tp1G")

        fake.keys["Tp00"] = .float(60)
        fake.keys["Tp01"] = .float(65)
        fake.keys["Tp0g"] = .float(95)
        #expect(try hardware.snapshot().peaks[.cpu] == 95)
        fake.keys["Tp1E"] = .float(0)
        fake.keys["Tp1F"] = .float(4.633)
        fake.keys["Tp1G"] = .float(5.325)
        let last = try hardware.snapshot()
        #expect(last.temperatures[.cpu] == 68.75)
        #expect(last.peaks[.cpu] == 95)
        #expect(fake.writes.isEmpty)
    }

    @Test(arguments: ["partial", "missing", "allZero", "noZero", "bothIdle", "forty", "tooFew", "unusedZero"])
    func ambiguousBankDropoutIsStillAnError(_ failure: String) throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        let keys = ["Tp00", "Tp01", "Tp0g", "Tp1E", "Tp1F", "Tp1G"]
        for key in keys { fake.keys[key] = .float(70) }
        if failure == "tooFew" { fake.keys["Tp1G"] = nil }
        if failure == "unusedZero" { fake.keys["Tp04"] = .float(0) }
        _ = try hardware.snapshot()
        fake.keys["Tp00"] = .float(0)
        fake.keys["Tp01"] = .float(6.700)
        fake.keys["Tp0g"] = .float(8.425)
        switch failure {
        case "partial": fake.keys["Tp0g"] = .float(77)
        case "missing": fake.keys["Tp00"] = nil
        case "allZero":
            fake.keys["Tp01"] = .float(0)
            fake.keys["Tp0g"] = .float(0)
        case "noZero", "unusedZero": fake.keys["Tp00"] = .float(4.633)
        case "bothIdle":
            fake.keys["Tp1E"] = .float(0)
            fake.keys["Tp1F"] = .float(4.633)
            fake.keys["Tp1G"] = .float(5.325)
        case "forty": fake.keys["Tp01"] = .float(40)
        default: break
        }
        #expect(throws: (any Error).self) { try hardware.snapshot() }
    }

    @Test func journalRetryLeavesNewOwnerAlone() throws {
        let fake = FakeSMC()
        fake.keys["FNum"] = .byte(1)
        var blocked = true
        let hardware = SMCHardware(transport: fake, recovering: [], wait: fake.advance) { ids in
            if ids.isEmpty && blocked { throw SMCError.restore }
            fake.journal.append(ids)
        }
        try hardware.apply([2000])
        #expect(throws: (any Error).self) { try hardware.restore() }
        #expect(fake.keys["F0Md"] == .byte(0))
        fake.keys["F0Md"] = .byte(1)
        blocked = false
        #expect(throws: (any Error).self) { try hardware.apply([2000]) }
        try hardware.restore()
        #expect(fake.journal.last == [])
        #expect(fake.keys["F0Md"] == .byte(1))
    }

    @Test func journalFailurePreventsManualMode() {
        let fake = FakeSMC()
        let hardware = SMCHardware(transport: fake, recovering: [], wait: fake.advance) { ids in
            if ids.contains(1) { throw SMCError.restore }
            fake.journal.append(ids)
        }
        #expect(throws: (any Error).self) { try hardware.apply([2000, 2100]) }
        #expect(fake.writes == ["F0Md", "F0Md"])
        #expect(hardware.managed.isEmpty)
    }

    @Test func monitorAndMissingSensor() throws {
        let fake = FakeSMC()
        let hardware = SMCHardware(transport: fake, recovering: [], persist: nil)
        #expect(throws: (any Error).self) { try hardware.apply([2000, 2100]) }
        #expect(fake.writes.isEmpty)
        fake.keys["Tg05"] = .float(40)
        #expect(try hardware.snapshot().temperatures[.gpu] == nil)
        fake.keys["Tg05"] = .float(67)
        #expect(try hardware.snapshot().temperatures[.gpu] == 67)
        fake.keys["Tg05"] = nil
        #expect(throws: (any Error).self) { try hardware.snapshot() }
    }

    @Test func retryOnlyFailedRestore() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        try hardware.apply([2000, 2100])
        try hardware.apply([2200, 2300])
        fake.ignore = "F0Md"
        #expect(throws: (any Error).self) { try hardware.restore() }
        #expect(hardware.managed == [0])
        #expect(fake.journal.last == [0])
        #expect(fake.keys["F0Md"] == .byte(1))
        #expect(fake.keys["F1md"] == .byte(0))
        // Another utility takes the released fan before recovery retries.
        fake.keys["F1md"] = .byte(1)
        fake.writes.removeAll()
        fake.ignore = nil
        try hardware.restore()
        #expect(fake.writes == ["F0Md"])
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(1))
        #expect(fake.journal.last == [])
    }

    @Test func telemetry() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        let sample = try hardware.snapshot()
        #expect(sample.temperatures == [.cpu: 52.5, .gpu: 46])
        #expect(sample.peaks == [.cpu: 55, .gpu: 46])
        #expect(sample.fans.map(\.rpm) == [0, 0])
        fake.keys["FNum"] = .byte(0)
        #expect(try hardware.snapshot().fans.isEmpty)
        #expect(throws: (any Error).self) { try hardware.apply([]) }
    }

    @Test func malformed() {
        for value in [SMCValue(type: "flt ", bytes: [0]), .byte(1), .float(.nan)] {
            let fake = FakeSMC()
            fake.keys["F0Ac"] = value
            #expect(throws: (any Error).self) { try fake.hardware().snapshot() }
        }
    }

    @Test(arguments: [SensorProfile.generic, .m1Max, .m2Max])
    func preflightWaitsUntilEveryFanIsAutomatic(_ profile: SensorProfile) throws {
        let fake = FakeSMC()
        fake.keys["F1md"] = nil
        for id in 0...1 {
            fake.keys["F\(id)Md"] = .byte(3)
            fake.keys["F\(id)Tg"] = .float(0)
        }
        let monitor = SMCHardware(transport: fake, recovering: [], profile: profile, wait: fake.advance, persist: nil)
        #expect(try monitor.waitingForFanWake())
        fake.keys["F0Md"] = .byte(0)
        fake.keys["F0Ac"] = .float(1500)
        fake.keys["F0Tg"] = .float(1600)
        #expect(try monitor.waitingForFanWake())
        fake.keys["F1Md"] = .byte(0)
        #expect(try !monitor.waitingForFanWake())
        #expect(fake.ticks == 0)
        #expect(fake.writes.isEmpty)
    }

    @Test func preflightChecksOtherFanEvenWhenFirstIsIdle() throws {
        let fake = FakeSMC()
        fake.keys["F0Md"] = .byte(3)
        fake.keys["F0Tg"] = .float(0)
        let hardware = fake.hardware()
        #expect(try hardware.waitingForFanWake())
        fake.keys["F1md"] = .byte(1)
        let conflict = try #require(throws: FanControlError.self) { try hardware.waitingForFanWake() }
        #expect(SMCHardware.conflictingFan(conflict) == 1)
        #expect(conflict.localizedDescription.contains("already in manual mode"))
        #expect(conflict.localizedDescription.contains("Auto"))
        for value: SMCValue? in [nil, .byte(2), .byte(255), .float(0), .init(type: "ui8 ", bytes: [0, 0])] {
            fake.keys["F1md"] = value
            let error = try #require(throws: FanControlError.self) { try hardware.waitingForFanWake() }
            #expect(SMCHardware.conflictingFan(error) == nil)
        }
        fake.keys["F1md"] = .byte(0)
        fake.keys["F1Md"] = .byte(0)
        #expect(throws: FanControlError.self) { try hardware.waitingForFanWake() }
        fake.keys["F1Md"] = nil
        fake.keys["F1Tg"] = nil
        #expect(throws: SMCError.self) { try hardware.waitingForFanWake() }
        #expect(fake.writes.isEmpty)
        #expect(fake.journal.isEmpty)
    }

    @Test(arguments: [0, 1, 2, 3])
    func preflightRechecksModeOnceIfFanWakesDuringRead(_ next: Int) throws {
        let fake = FakeSMC()
        fake.keys["F0Md"] = .byte(3)
        var reads = 0
        fake.afterRead = { [unowned fake] key in
            if key == "F0Md" { reads += 1 }
            if key == "F0Tg" { fake.keys["F0Md"] = .byte(UInt8(next)) }
        }
        let hardware = fake.hardware()
        if next == 0 {
            #expect(try !hardware.waitingForFanWake())
        } else {
            let error = try #require(throws: FanControlError.self) { try hardware.waitingForFanWake() }
            #expect(SMCHardware.conflictingFan(error) == (next == 1 ? 0 : nil))
        }
        #expect(reads == 2)
        #expect(fake.ticks == 0)
        #expect(fake.writes.isEmpty)
        #expect(fake.journal.isEmpty)
    }

    @Test func preflightRequiresObservedIdleSignature() {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        fake.keys["F0Md"] = .byte(3)
        for key in ["F0Tg", "F0Ac"] {
            for value: SMCValue? in [nil, .float(0.01), .float(-1), .float(.nan), .byte(0)] {
                fake.keys[key] = value
                #expect(throws: (any Error).self) { try hardware.waitingForFanWake() }
            }
            fake.keys[key] = .float(0)
        }
        fake.keys["F0Md"] = nil
        fake.keys["F0md"] = .byte(3)
        #expect(throws: FanControlError.self) { try hardware.waitingForFanWake() }
        for count in [0, 3] {
            fake.keys["FNum"] = .byte(UInt8(count))
            #expect(throws: SMCError.self) { try hardware.waitingForFanWake() }
        }
        #expect(fake.writes.isEmpty)
        #expect(fake.journal.isEmpty)
    }

    @Test func idleModeStillBlocksAcquisitionAndRecovery() {
        let fake = FakeSMC()
        fake.keys["F1md"] = nil
        fake.keys["F1Md"] = .byte(3)
        fake.keys["F1Tg"] = .float(0)
        let helper = fake.hardware()
        #expect(throws: FanControlError.self) { try helper.apply([2000, 2100]) }
        #expect(helper.managed.isEmpty)
        let recovering = SMCHardware(transport: fake, recovering: [1], wait: fake.advance) { fake.journal.append($0) }
        #expect(throws: SMCError.self) { try recovering.restore() }
        #expect(recovering.managed == [1])
        #expect(fake.writes.isEmpty)
        #expect(fake.journal.isEmpty)
    }

    @Test func modeCases() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        try hardware.apply([2000, 2100])
        #expect(fake.writes == ["F0Md", "F1md", "F0Tg", "F1Tg"])
        #expect(fake.journal == [[0], [0, 1]])
        try hardware.restore()
        #expect(fake.keys["F0Md"] == .byte(0))
        #expect(fake.keys["F1md"] == .byte(0))
        #expect(fake.journal.last == [])
    }

    @Test func conflictAndBounds() {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        for targets in [[2000, Double.nan], [2000, 5100], [2000]] {
            #expect(throws: (any Error).self) { try hardware.apply(targets) }
        }
        fake.keys["F1Md"] = .byte(1)
        #expect(throws: (any Error).self) { try hardware.apply([2000, 2000]) }
        fake.keys["F1md"] = nil
        #expect(throws: (any Error).self) { try hardware.apply([2000, 2000]) }
        #expect(fake.writes.isEmpty)
    }

    @Test func partialFailure() {
        for ignored in ["F1md", "F1Tg", nil] {
            let fake = FakeSMC()
            fake.ignore = ignored
            if ignored == nil { fake.fail = "F1Tg" }
            let hardware = fake.hardware()
            #expect(throws: (any Error).self) { try hardware.apply([2000, 2100]) }
            #expect(fake.keys["F0Md"] == .byte(0))
            #expect(fake.keys["F1md"] == .byte(0))
            #expect(hardware.managed.isEmpty)
        }
    }

    @Test func recovery() throws {
        let fake = FakeSMC()
        fake.keys["F0Md"] = .byte(1)
        fake.keys["F1md"] = .byte(1)
        fake.journal = [[1]]
        let hardware = SMCHardware(transport: fake, recovering: [1], wait: fake.advance) { fake.journal.append($0) }
        fake.fail = "F1md"
        #expect(throws: (any Error).self) { try hardware.restore() }
        #expect(hardware.managed == [1])
        #expect(fake.journal.last == [1])
        #expect(fake.keys["F1md"] == .byte(1))
        fake.fail = nil
        try hardware.restore()
        #expect(fake.keys["F0Md"] == .byte(1))
        #expect(fake.keys["F1md"] == .byte(0))
        #expect(fake.journal.last == [])
        #expect(hardware.managed.isEmpty)
    }

    @Test func meansUseEligibleReadingsFromOnePollEvenWhenPeakMoves() throws {
        let fake = FakeSMC()
        let hardware = fake.hardware()
        fake.keys["Tp04"] = .float(0)
        fake.keys["Tp05"] = .float(40)
        fake.keys["Tg04"] = .float(70)
        let first = try hardware.snapshot()
        #expect(first.temperatures == [.cpu: 52.5, .gpu: 58])
        #expect(first.peaks == [.cpu: 55, .gpu: 70])
        #expect(first.hottestKeys == [.cpu: "Te05", .gpu: "Tg04"])
        fake.keys["Tp01"] = .float(60)
        fake.keys["Te05"] = .float(45)
        fake.keys["Tg04"] = .float(42)
        let next = try hardware.snapshot()
        #expect(next.temperatures == [.cpu: 52.5, .gpu: 44])
        #expect(next.peaks == [.cpu: 60, .gpu: 46])
        #expect(next.hottestKeys == [.cpu: "Tp01", .gpu: "Tg05"])
        fake.keys["Tp04"] = .float(75)
        #expect(try hardware.snapshot().temperatures[.cpu] == 60)
        #expect(fake.writes.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FANATO_MEAN_PROBE"] == "1"))
    func readOnlyMeanAndPeakProbe() async throws {
        let hardware = try SMCHardware()
        for poll in 1...18 {
            if poll > 1 { try await Task.sleep(for: .seconds(2)) }
            let sample = try hardware.snapshot()
            for sensor in Sensor.allCases {
                let mean = try #require(sample.temperatures[sensor])
                let peak = try #require(sample.peaks[sensor])
                let key = try #require(sample.hottestKeys[sensor])
                #expect(mean <= peak)
                print("Poll \(poll) \(sensor.rawValue) mean \(String(format: "%.2f", mean)) peak \(String(format: "%.2f", peak)) \(key)")
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FANATO_PROBE"] == "1"))
    func readOnlyProbe() throws {
        let hardware = try SMCHardware()
        print(try hardware.snapshot())
    }
}
