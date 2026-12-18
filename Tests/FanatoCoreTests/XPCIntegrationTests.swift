import FanatoCore
@testable import FanatoHelper
import XCTest

private final class FakeHardware: SessionHardware {
    var applied: [Double]?
    var failRestore = false

    func snapshot() throws -> Snapshot {
        Snapshot(temperatures: [.cpu: 45, .gpu: 60],
                 fans: [Fan(id: 0, rpm: 2000, minimum: 1000, maximum: 5000)],
                 hottestKeys: [.cpu: "Tp01", .gpu: "Tg0X"],
                 peaks: [.cpu: 65, .gpu: 72])
    }

    func apply(_ rpms: [Double]) throws { applied = rpms }

    func restore() throws {
        if failRestore { throw ControlError.invalidInput }
        applied = nil
    }
}

final class XPCIntegrationTests: XCTestCase {
    func testUpdateAndStop() throws {
        try roundTrip(failRestore: false)
    }

    func testUpdateAndFailedStop() throws {
        try roundTrip(failRestore: true)
    }

    func testLegacySettingsRejected() throws {
        try roundTrip(failRestore: false, version: nil)
    }

    func testPeakOnlyVersionRejected() throws {
        try roundTrip(failRestore: false, version: 2)
    }

    func testFixedThresholdVersionRejected() throws {
        try roundTrip(failRestore: false, version: 3)
    }

    func testLegacyPeakResponseRejected() throws {
        try roundTrip(failRestore: false, version: 4)
    }

    private func roundTrip(failRestore: Bool, version: Int? = CoolingRequest.currentVersion) throws {
        let hardware = FakeHardware()
        let service = Service(session: Session(open: { hardware }, now: { 0 }, safe: { true }))
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer { listener.invalidate() }

        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: FanatoXPC.self)
        connection.resume()
        defer { connection.invalidate() }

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
                XCTAssertEqual(trace?.cpuMean, 45)
                XCTAssertEqual(trace?.cpuPeak, 65)
                XCTAssertEqual(trace?.cpuHottestKey, "Tp01")
                XCTAssertEqual(trace?.gpuMean, 60)
                XCTAssertEqual(trace?.gpuPeak, 72)
                XCTAssertEqual(trace?.gpuHottestKey, "Tg0X")
                XCTAssertEqual(trace?.fans.first?.requestedRPM, 5000)
                XCTAssertEqual(trace?.fans.first?.reasons, [.fullPeak])
            }
            updated.fulfill()
        }
        wait(for: [updated], timeout: 5)
        service.access { _ in
            XCTAssertEqual(hardware.applied, legacy ? nil : [5000])
            hardware.failRestore = failRestore
        }

        let stopped = expectation(description: "stop reply")
        proxy.stop { error in
            if failRestore {
                XCTAssertEqual(error, "Cannot confirm automatic fan control. Retrying recovery.")
            } else {
                XCTAssertNil(error)
            }
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 5)
        service.access { _ in
            XCTAssertEqual(hardware.applied, failRestore ? [5000] : nil)
        }
    }
}
