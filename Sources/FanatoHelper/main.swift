import FanatoCore
import Foundation
import IOKit.pwr_mgt
import OSLog

private let log = Logger(subsystem: FanatoID.helper, category: "recovery")
private let cooling = Logger(subsystem: FanatoID.helper, category: "cooling")

// The lock serializes XPC, watchdog, shutdown and IOKit callbacks. Never send
// replies or call back into XPC while holding it.
final class Service: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let session: Session

    init(session: Session) {
        self.session = session
    }

    override convenience init() {
        self.init(session: Session(open: Journal.openHardware, now: {
            Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9
        }, safe: {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal, .fair: true
            default: false
            }
        }, fault: { error in
            log.fault("Fan recovery failed. Check the ownership journal and SMC access. Retrying. \(error.localizedDescription, privacy: .public)")
        }, event: { event in
            switch event {
            case let .started(cpu, cpuPeak, gpu, gpuPeak):
                cooling.notice("Started cooling. CPU mean \(cpu) peak \(cpuPeak) °C, GPU mean \(gpu) peak \(gpuPeak) °C")
            case let .stopped(reason):
                cooling.notice("Cooling session ended. Reason \(reason.rawValue, privacy: .public)")
            }
        }))
    }

    func terminate() -> Never {
        guard access({ $0.suspend(retryFor: 4) }) else {
            log.fault("Exiting without confirmed automatic fan control. Recovery journal retained.")
            exit(EXIT_FAILURE)
        }
        exit(EXIT_SUCCESS)
    }

    func access<T>(_ body: (Session) -> T) -> T {
        lock.withLock { body(session) }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let peer = Peer(service: self)
        connection.exportedInterface = NSXPCInterface(with: FanatoXPC.self)
        connection.exportedObject = peer
        connection.interruptionHandler = { peer.disconnect() }
        connection.invalidationHandler = { peer.disconnect() }
        connection.resume()
        return true
    }
}

final class Peer: NSObject, FanatoXPC, @unchecked Sendable {
    private let service: Service
    private let client: Session.Client

    init(service: Service) {
        self.service = service
        client = service.access { $0.connect() }
    }

    func update(_ request: Data, withReply reply: @escaping (Data) -> Void) {
        let result = service.access { $0.update(client, request) }
        do { reply(try JSONEncoder().encode(result)) }
        catch {
            disconnect()
            reply(Data())
        }
    }

    func stop(withReply reply: @escaping (String?) -> Void) {
        reply(service.access { $0.stop(client) })
    }

    func disconnect() {
        service.access { $0.disconnect(client) }
    }
}

final class Power {
    let service: Service
    var port: io_connect_t = 0
    init(service: Service) { self.service = service }

    func install() {
        var notifications: IONotificationPortRef?
        var notifier: io_object_t = 0
        port = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &notifications, {
            context, _, message, argument in
            guard let context else { return }
            let power = Unmanaged<Power>.fromOpaque(context).takeUnretainedValue()
            // IOMessage.h macros aren't imported by Swift.
            switch message {
            case 0xe0000280: // kIOMessageSystemWillSleep
                if !power.service.access({ $0.suspend(retryFor: 1) }) {
                    log.fault("Sleep handoff failed. Automatic fan control remains unconfirmed.")
                }
                fallthrough
            case 0xe0000270: // kIOMessageCanSystemSleep
                IOAllowPowerChange(power.port, Int(bitPattern: argument))
            case 0xe0000300, 0xe0000290: // HasPoweredOn, WillNotSleep
                power.service.access { $0.wake() }
            default: break
            }
        }, &notifier)
        guard port != 0, let notifications,
              let source = IONotificationPortGetRunLoopSource(notifications) else { exit(EXIT_FAILURE) }
        CFRunLoopAddSource(CFRunLoopGetMain(), source.takeUnretainedValue(), .commonModes)
    }
}

guard geteuid() == 0 else { exit(EXIT_FAILURE) }
umask(0o077)
signal(SIGTERM, SIG_IGN)
let service = Service()
let power = Power(service: service)
power.install()
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler {
    service.terminate()
}
termination.resume()
let thermal = NotificationCenter.default.addObserver(
    forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
) { _ in service.access { $0.tick() } }
let watchdog = DispatchSource.makeTimerSource(queue: .main)
watchdog.schedule(deadline: .now(), repeating: .milliseconds(500))
watchdog.setEventHandler { service.access { $0.tick() } }
watchdog.resume()
let listener = NSXPCListener(machServiceName: FanatoID.helper)
listener.setConnectionCodeSigningRequirement(
    "anchor apple generic and identifier \"\(FanatoID.app)\" and certificate leaf[subject.OU] = \"\(FanatoID.team)\""
)
listener.delegate = service
Logger(subsystem: FanatoID.helper, category: "startup")
    .notice("Cooling protocol version \(CoolingRequest.currentVersion, privacy: .public)")
listener.resume()
CFRunLoopRun()
service.terminate()
