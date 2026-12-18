import FanatoCore
@testable import FanatoHelper
import XCTest

private final class FakeHardware: SessionHardware {
    var applied: [Double]?
    var failRestore = false
    var restores = 0

    func snapshot() throws -> Snapshot {
        Snapshot(temperatures: [.cpu: 72, .gpu: 60],
                 fans: [Fan(id: 0, rpm: 2000, minimum: 1000, maximum: 5000)],
                 hottestKeys: [.cpu: "Tp01", .gpu: "Tg0X"],
                 peaks: [.cpu: 77, .gpu: 82])
    }

    func apply(_ rpms: [Double]) throws { applied = rpms }

    func restore() throws {
        restores += 1
        if failRestore { throw ControlError.invalidInput }
        applied = nil
    }
}

final class XPCIntegrationTests: XCTestCase {
    private enum Ending { case stop, failedStop, disconnect }

    func testUpdateAndStop() throws {
        try roundTrip()
    }

    func testUpdateAndFailedStop() throws {
        try roundTrip(ending: .failedStop)
    }

    func testDisconnectWithoutStopRestoresOnce() throws {
        try roundTrip(ending: .disconnect)
    }

    func testLegacySettingsRejected() throws {
        try roundTrip(version: nil)
    }

    func testPeakOnlyVersionRejected() throws {
        try roundTrip(version: 2)
    }

    func testFixedThresholdVersionRejected() throws {
        try roundTrip(version: 3)
    }

    func testLegacyPeakResponseRejected() throws {
        try roundTrip(version: 4)
    }

    func testLegacyGenericGPUProfileRejected() throws {
        try roundTrip(version: 5)
    }

    func testLegacyPeakThresholdRejected() throws {
        try roundTrip(version: 6)
    }

    private func roundTrip(ending: Ending = .stop, version: Int? = CoolingRequest.currentVersion) throws {
        let hardware = FakeHardware()
        let disconnected = ending == .disconnect ? expectation(description: "service observed disconnect") : nil
        let service = Service(session: Session(open: { hardware }, now: { 0 }, safe: { true }, event: { event in
            guard let disconnected, case .stopped(let reason) = event else { return }
            XCTAssertEqual(reason, .disconnect)
            disconnected.fulfill()
        }))
        let startupRestores = hardware.restores
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer { listener.invalidate() }

        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: FanatoXPC.self)
        connection.resume()
        defer { if disconnected == nil { connection.invalidate() } }

        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            XCTFail("XPC transport failed: \(error)")
        } as? FanatoXPC)
        let updated = expectation(description: "update reply")
        let settings = Settings(sensor: .gpu, target: 60, fullSpeed: 72)
        let legacy = version != CoolingRequest.currentVersion
        let request: Data
        if let version {
            request = try JSONEncoder().encode(CoolingRequest(version: version, settings: settings))
        } else {
            request = try JSONEncoder().encode(settings)
        }
        proxy.update(request) { data in
            let reply = try? JSONDecoder().decode(ControlReply.self, from: data)
            if legacy {
                XCTAssertNotNil(reply?.error)
                XCTAssertNil(reply?.decision)
                XCTAssertEqual(reply?.stopReason, "incompatible")
            } else {
                XCTAssertNil(reply?.error)
                XCTAssertNil(reply?.stopReason)
                XCTAssertEqual(reply?.decision?.baseline, 40)
                XCTAssertEqual(reply?.decision?.rpms, [5000])
                let trace = reply?.decision?.trace
                XCTAssertEqual(trace?.settings, settings)
                XCTAssertEqual(trace?.cpuMean, 72)
                XCTAssertEqual(trace?.cpuPeak, 77)
                XCTAssertEqual(trace?.cpuHottestKey, "Tp01")
                XCTAssertEqual(trace?.gpuMean, 60)
                XCTAssertEqual(trace?.gpuPeak, 82)
                XCTAssertEqual(trace?.gpuHottestKey, "Tg0X")
                XCTAssertEqual(trace?.fans.first?.requestedRPM, 5000)
                XCTAssertEqual(trace?.fans.first?.reasons, [.fullAverage])
            }
            updated.fulfill()
        }
        wait(for: [updated], timeout: 5)
        service.access { _ in
            XCTAssertEqual(hardware.applied, legacy ? nil : [5000])
            XCTAssertEqual(hardware.restores, startupRestores)
            hardware.failRestore = ending == .failedStop
        }

        if let disconnected {
            connection.invalidate()
            wait(for: [disconnected], timeout: 5)
            service.access { _ in
                XCTAssertNil(hardware.applied)
                XCTAssertEqual(hardware.restores, startupRestores + 1)
            }
            return
        }

        let stopped = expectation(description: "stop reply")
        proxy.stop { error in
            if ending == .failedStop {
                XCTAssertEqual(error, "Cannot confirm automatic fan control. Retrying recovery.")
            } else {
                XCTAssertNil(error)
            }
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 5)
        service.access { _ in
            XCTAssertEqual(hardware.applied, ending == .failedStop ? [5000] : nil)
        }
    }
}
