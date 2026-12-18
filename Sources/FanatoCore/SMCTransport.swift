import Foundation
import IOKit

enum SMCError: LocalizedError {
    case unavailable
    case invalid(String)
    case inactiveGPU(String, Double)
    case readOnly
    case restore

    var errorDescription: String? {
        switch self {
        case .unavailable: "Cannot connect to AppleSMC."
        case .invalid(let key): "Unsupported or unexpected SMC response for \(key)."
        case let .inactiveGPU(key, value):
            "GPU sensor \(key) returned \(String(format: "%.1f", value)) °C after resampling. GPU temperature unavailable."
        case .readOnly: "Fan control is unavailable."
        case .restore: "Could not confirm automatic fan control."
        }
    }
}

struct SMCValue: Equatable {
    let type: String
    let bytes: [UInt8]

    static func byte(_ value: UInt8) -> Self { Self(type: "ui8 ", bytes: [value]) }
    static func float(_ value: Float) -> Self {
        Self(type: "flt ", bytes: withUnsafeBytes(of: value.bitPattern.littleEndian, Array.init))
    }

    func byte(_ key: String) throws -> Int {
        guard type == "ui8 ", bytes.count == 1 else { throw SMCError.invalid(key) }
        return Int(bytes[0])
    }

    func float(_ key: String) throws -> Double {
        guard type == "flt ", bytes.count == 4 else { throw SMCError.invalid(key) }
        let bits = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let value = Float(bitPattern: UInt32(littleEndian: bits))
        guard value.isFinite else { throw SMCError.invalid(key) }
        return Double(value)
    }
}

protocol SMCTransport {
    /// nil only for an absent key. Communication errors must throw.
    func read(_ key: String) throws -> SMCValue?
    func write(_ key: String, _ value: SMCValue) throws
}

protocol DiagnosticTransport {
    func read(_ key: String) throws -> SMCValue?
    var catalogue: KeyCatalogue { get }
    func key(at index: UInt32) throws -> String
    func diagnosticRead(_ key: String) throws -> SMCValue?
}

final class AppleSMC: SMCTransport, DiagnosticTransport {
    let catalogue = KeyCatalogue()
    private var connection: io_connect_t = 0
    // Halve the number of round trips in subsequent control scans to reduce
    // split firmware refreshes. Cache only verified float layouts, never
    // values, absent keys, or anything related to fan writes.
    private var temperatureFloats: Set<String> = []

    init() throws { try connect() }

    private func connect() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SMCError.unavailable }
        defer { IOObjectRelease(service) }
        var port: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &port) == KERN_SUCCESS else {
            throw SMCError.unavailable
        }
        connection = port
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    // AppleSMC selector 2 uses a fixed 80-byte struct. Encode the offsets
    // explicitly so Swift struct layout and tail padding cannot affect the ABI.
    private enum Command: UInt8 { case read = 5, write = 6, index = 8, info = 9 }
    static func isPresent(result: UInt8, status: UInt8, key: String, acceptsMissing: Bool) throws -> Bool {
        guard status == 0 else { throw SMCError.invalid(key) }
        if acceptsMissing && result == 0x84 { return false }
        guard result == 0 else { throw SMCError.invalid(key) }
        return true
    }

    private func call(_ command: Command, _ key: String, index: UInt32 = 0, size: Int = 0,
                      bytes: [UInt8] = [], cachedTemperature: Bool = false) throws -> [UInt8]? {
        guard key.utf8.count == 4, (0...32).contains(size), bytes.count <= size else {
            throw SMCError.invalid(key)
        }
        var request = [UInt8](repeating: 0, count: 80)
        var response = request
        request[0..<4] = ArraySlice(key.utf8.reversed())
        request[28] = UInt8(size)
        request[42] = command.rawValue
        withUnsafeBytes(of: index.littleEndian) { request.replaceSubrange(44..<48, with: $0) }
        request.replaceSubrange(48..<(48 + bytes.count), with: bytes)
        var length = response.count
        if connection == 0 { try connect() }
        let result = request.withUnsafeBytes { input in
            response.withUnsafeMutableBytes { output in
                IOConnectCallStructMethod(connection, 2, input.baseAddress, input.count,
                                          output.baseAddress, &length)
            }
        }
        guard result == KERN_SUCCESS else {
            // Never replay an ambiguous write. Reconnect on the next call so
            // rollback can continue without losing the journal retry state.
            IOServiceClose(connection)
            connection = 0
            temperatureFloats.removeAll()
            throw SMCError.unavailable
        }
        guard length == 80 else { throw SMCError.invalid(key) }
        let acceptsMissing = command == .info || (command == .read && cachedTemperature)
        guard try Self.isPresent(result: response[40], status: response[41], key: key,
                                 acceptsMissing: acceptsMissing) else { return nil }
        return response
    }

    private func info(_ key: String, diagnostic: Bool = false) throws -> (type: String, size: Int)? {
        guard let data = try call(.info, key) else { return nil }
        let size = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self) }
        let type = String(decoding: data[32..<36].reversed(), as: UTF8.self)
        guard diagnostic || (type == "flt " && size == 4) || (type == "ui8 " && size == 1) else {
            throw SMCError.invalid(key)
        }
        return (type, Int(size))
    }

    func key(at index: UInt32) throws -> String {
        guard let data = try call(.index, "\0\0\0\0", index: index),
              data.prefix(4).allSatisfy({ (32...126).contains($0) }) else {
            throw SMCError.invalid("#KEY")
        }
        return String(decoding: data.prefix(4).reversed(), as: UTF8.self)
    }

    func read(_ key: String) throws -> SMCValue? {
        try read(key, diagnostic: false)
    }

    func diagnosticRead(_ key: String) throws -> SMCValue? {
        try read(key, diagnostic: true)
    }

    private func read(_ key: String, diagnostic: Bool) throws -> SMCValue? {
        if !diagnostic, temperatureFloats.contains(key) {
            do {
                guard let data = try call(.read, key, size: 4, cachedTemperature: true) else {
                    temperatureFloats.remove(key)
                    return nil
                }
                return SMCValue(type: "flt ", bytes: Array(data[48..<52]))
            } catch {
                temperatureFloats.remove(key)
                throw error
            }
        }
        guard let metadata = try info(key, diagnostic: diagnostic) else { return nil }
        if diagnostic {
            switch (metadata.type, metadata.size) {
            case ("flt ", 4), ("sp78", 2), ("ui32", 4), ("ui8 ", 1): break
            default: return SMCValue(type: metadata.type, bytes: [])
            }
        }
        guard let data = try call(.read, key, size: metadata.size) else { throw SMCError.invalid(key) }
        if !diagnostic, key.hasPrefix("T"), metadata.type == "flt " { temperatureFloats.insert(key) }
        return SMCValue(type: metadata.type, bytes: Array(data[48..<(48 + metadata.size)]))
    }

    func write(_ key: String, _ value: SMCValue) throws {
        guard ["F0Md", "F0md", "F1Md", "F1md", "F0Tg", "F1Tg"].contains(key),
              let metadata = try info(key), metadata.type == value.type, metadata.size == value.bytes.count else {
            throw SMCError.invalid(key)
        }
        _ = try call(.write, key, size: metadata.size, bytes: value.bytes)
    }
}
