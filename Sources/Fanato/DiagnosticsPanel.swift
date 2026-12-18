import FanatoCore
import SwiftUI

actor DiagnosticsReader {
    private var hardware: SMCHardware?

    func read() throws -> Diagnostics {
        try Task.checkCancellation()
        let source = try hardware ?? SMCHardware()
        hardware = source
        do {
            return try source.diagnostics()
        } catch {
            hardware = nil
            throw error
        }
    }
}

extension Diagnostics {
    struct Section: Identifiable {
        let id: String
        let rows: [TemperatureReading]
    }

    func sections(matching query: String) -> [Section] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = temperatures.filter { row in
            search.isEmpty || [row.key, row.name ?? "", row.category, row.groupName, row.status, row.type]
                .contains { $0.localizedCaseInsensitiveContains(search) }
        }
        let order = ["CPU performance", "CPU efficiency", "GPU", "CPU auxiliary", "CPU", "Battery"]
        let grouped = Dictionary(grouping: matches, by: \.category)
        return grouped.keys.sorted {
            let first = order.firstIndex(of: $0) ?? order.count
            let second = order.firstIndex(of: $1) ?? order.count
            return first == second ? $0 < $1 : first < second
        }.map { category in
            let rows = grouped[category, default: []].sorted { a, b in
                let order = (a.name ?? a.key).localizedStandardCompare(b.name ?? b.key)
                return order == .orderedSame ? a.key < b.key : order == .orderedAscending
            }
            return Section(id: category, rows: rows)
        }
    }

    func averageLabel(_ group: Sensor) -> String {
        average(group).map { String(format: "%.1f °C", $0) } ?? "Unavailable"
    }

    func groupReport(_ group: Sensor) -> String {
        let label = "\(group.rawValue.uppercased()) average \(averageLabel(group))"
        guard let peak = peak(group) else { return label }
        return "\(label) · Peak \(peak.key) \(peak.degrees)"
    }

    static let demo = Diagnostics(temperatures: [
        TemperatureReading(key: "Tp00", group: .cpu, celsius: 63.2),
        TemperatureReading(key: "Tp01", group: .cpu, celsius: 65.3),
        TemperatureReading(key: "Tp1B", group: .cpu, celsius: 58.7),
        TemperatureReading(key: "Te05", group: .cpu, celsius: 62),
        TemperatureReading(key: "Tg0X", group: .gpu, celsius: 53.5),
        TemperatureReading(key: "Tg0f", group: .gpu, celsius: 44.5),
        TemperatureReading(key: "TB0T", group: nil, celsius: 32.4, type: "sp78"),
        TemperatureReading(key: "TCHP", group: nil, celsius: nil)
    ], fans: [
        FanReading(id: 0, modeKey: "F0Md", mode: 0, rpm: 2410, target: 2400, minimum: 1200, maximum: 5800),
        FanReading(id: 1, modeKey: "F1Md", mode: 0, rpm: 2280, target: 2300, minimum: 1200, maximum: 5800)
    ], ftst: 0, enumeratedKeyCount: 1514, profile: .m2Max)
}

extension FanReading {
    var modeLabel: String {
        let label = switch mode {
        case 0: "Auto"
        case 1: "Manual"
        case 3 where isIdle: "Idle"
        default: "Unknown"
        }
        return "\(label) · \(modeKey ?? "Mode")=\(mode.map(String.init) ?? "—")"
    }

    fileprivate var speeds: String {
        func formatRPM(_ value: Double?) -> String { value.map { String(format: "%.0f", $0) } ?? "—" }
        return "\(formatRPM(rpm)) RPM · Target \(formatRPM(target)) · Range \(formatRPM(minimum))–\(formatRPM(maximum))"
    }
}

extension TemperatureReading {
    fileprivate var degrees: String { celsius.map { String(format: "%.1f °C", $0) } ?? "—" }
    fileprivate var groupName: String { group?.rawValue.uppercased() ?? "Other" }

    var highPeak: Bool {
        protective && (celsius ?? 0) >= Controller.peakOverride
    }

    var report: String {
        let parts = [category, name, key, type, degrees, status, highPeak ? "Threshold reached" : nil]
        return parts.compactMap { $0?.trimmingCharacters(in: .whitespaces) }.joined(separator: " · ")
    }
}

struct DiagnosticsPanel: View {
    let model: Monitor
    @State private var data: Diagnostics?
    @State private var preflightToken: UUID?
    @State private var failure: String?
    @State private var query = ""
    @State private var copied = false
    @State private var retried = false
    @State private var finderError: String?

    init(model: Monitor) {
        self.model = model
        _data = State(initialValue: model.demo ? .demo : nil)
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button("Back", systemImage: "chevron.left") { model.showingDiagnostics = false }
                    .buttonStyle(.borderless)
                Spacer()
                Text("Diagnostics").font(.headline)
                Spacer()
                Button(copied ? "Copied" : "Copy all", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(report, forType: .string)
                }.buttonStyle(.borderless)
                    .disabled(data == nil && failure == nil && model.signature.warning == nil)
            }
            logging
            TextField("Filter by name, key, group or status", text: $query)
                .textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if query.isEmpty {
                        Text(appReport).textSelection(.enabled)
                        if model.signature.warning != nil {
                            HStack {
                                Button("Retry verification") {
                                    model.retryVerification()
                                    retried = true
                                    copied = false
                                }
                                if retried { Text("Still unverified").foregroundStyle(.secondary) }
                            }
                            Text("If verification fails, quit Fanato. Drag a fresh copy to Applications, eject the disk image and reopen Fanato from Applications.")
                            Link("Download the official release", destination: URL(string: "https://github.com/ato-sw/fanato/releases/latest")!)
                        }
                        Divider()
                    }
                    if let error = model.error { Text(error).foregroundStyle(.red) }
                    if let obstacle = model.notice { Text(obstacle) }
                    if let failure { Text(failure).foregroundStyle(.red) }
                    if let data {
                        if query.isEmpty { readings(data) }
                        temperatures(data)
                    } else if failure == nil {
                        ProgressView("Reading SMC keys…").frame(maxWidth: .infinity)
                    }
                }
                .font(.callout)
                .padding(.trailing, 6)
            }
        }
        .padding(16)
        .task(id: copied) {
            if copied {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                copied = false
            }
        }
        .task {
            guard !model.demo else { return }
            let reader = model.diagnosticsReader
            while !Task.isCancelled {
                do {
                    let token = model.preflightToken
                    let sample = try await reader.read()
                    try Task.checkCancellation()
                    preflightToken = token
                    data = sample
                    failure = nil
                } catch {
                    guard !Task.isCancelled else { break }
                    data = nil
                    failure = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var logging: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle("Log cooling data", isOn: $model.logCoolingData)
                    .toggleStyle(.checkbox)
                    .help("Save temperatures, fan speeds, settings and control decisions locally. Turning this off keeps existing logs.")
                Spacer()
                Button("Show in Finder", systemImage: "folder") {
                    guard let log = model.coolingLog else { return }
                    Task {
                        await log.flush(timeout: .milliseconds(500))
                        let directory = log.directory
                        let exists = await Task.detached(priority: .utility) {
                            var folder: ObjCBool = false
                            return FileManager.default.fileExists(atPath: directory.path, isDirectory: &folder) && folder.boolValue
                        }.value
                        if exists {
                            NSWorkspace.shared.activateFileViewerSelecting([directory])
                            finderError = nil
                        } else {
                            finderError = model.logCoolingData ? "Couldn’t open the log folder." : "Turn logging on to create the log folder."
                        }
                    }
                }.buttonStyle(.borderless)
            }
            .disabled(model.coolingLog == nil)
            .onChange(of: model.logCoolingData) { finderError = nil }
            if let error = model.coolingLog?.error ?? finderError {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if model.logCoolingData {
                Text(model.helperDetailUnavailable ? "Helper detail unavailable. Logging app readings and fan targets."
                     : "Local logs only · Up to 3 files of 16 MiB each")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.font(.callout)
    }

    private func summary(_ data: Diagnostics) -> String {
        let scan = data.partialScan ? "Partial scan" : model.demo ? "Demo" : "SMC"
        let test = data.ftst.map { " · Ftst=\($0)" } ?? ""
        return "\(data.profileName) · \(scan)\n\(data.enumeratedKeyCount) keys · \(data.temperatures.count) temperatures\(test)"
    }

    private func explanation(_ data: Diagnostics) -> String {
        let settings = model.settings
        let group = settings.sensor.rawValue.uppercased()
        let cpu = data.profile == .m2Max ? "Active CPU banks count equally. " : ""
        return "\(cpu)\(group) target \(Int(settings.target)) °C. "
            + "Full speed when either average reaches \(Int(settings.fullSpeed)) °C "
            + "or a monitored probe reaches \(Int(Controller.peakOverride)) °C. "
            + "Sustained peaks above \(Int(Controller.peakRampStart)) °C can add cooling. This scan refreshes separately."
    }

    @ViewBuilder private func readings(_ data: Diagnostics) -> some View {
        Text(summary(data)).foregroundStyle(data.partialScan ? Color.orange : .secondary)
        HStack(spacing: 8) {
            ForEach(Sensor.allCases, id: \.self) { sensor in
                let peak = data.peak(sensor)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(sensor.rawValue.uppercased()) average").bold()
                    Text(data.averageLabel(sensor))
                        .font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle((data.average(sensor) ?? 0) >= model.settings.fullSpeed ? Color.red : .primary)
                    HStack(spacing: 4) {
                        Text("Peak")
                        Text(peak?.key ?? "—").monospaced()
                        Spacer()
                        Text(peak?.degrees ?? "—").monospacedDigit()
                    }
                    .foregroundStyle(peak?.highPeak == true ? Color.red : .secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(9).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
            }
        }
        if data.fans.isEmpty { Text(data.partialScan ? "Fan readings unavailable" : "No fans detected") }
        ForEach(data.fans, id: \.id) { fan in
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Fan \(fan.id + 1)").bold()
                    Spacer()
                    Text(fan.modeLabel).monospacedDigit()
                }
                Text(fan.speeds).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        if let preflightToken, preflightToken == model.preflightToken, data.fans.contains(where: { $0.mode == 1 }) {
            Text("Manual mode detected. " + Monitor.manualAdvice).foregroundStyle(.orange)
        }
        Divider()
        Text(explanation(data)).foregroundStyle(.secondary)
    }

    @ViewBuilder private func temperatures(_ data: Diagnostics) -> some View {
        let sections = data.sections(matching: query)
        if sections.isEmpty { Text(query.isEmpty ? "No temperature keys found" : "No matching temperatures") }
        ForEach(sections) { section in
            HStack {
                Text(section.id).bold()
                Spacer()
                Text("Sensor use").frame(width: 92, alignment: .trailing)
                Text("Value").frame(width: 60, alignment: .trailing)
            }
            .foregroundStyle(.secondary).padding(.top, 5)
            Divider()
            ForEach(section.rows, id: \.key) { reading in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        if let name = reading.name { Text(name).fontWeight(.medium) }
                        HStack(spacing: 5) {
                            Text(reading.key).monospaced()
                            Text(reading.type).monospaced().foregroundStyle(.secondary)
                        }
                        .font(reading.name == nil ? .callout : .caption)
                        .foregroundStyle(reading.name == nil ? .primary : .secondary)
                    }
                    Spacer(minLength: 0)
                    Text(reading.status).font(.caption)
                        .foregroundStyle(reading.included ? .primary : .secondary)
                        .frame(width: 92, alignment: .trailing)
                    Text(reading.degrees).monospacedDigit().fontWeight(.medium)
                        .foregroundStyle(reading.highPeak ? Color.red : .primary)
                        .frame(width: 60, alignment: .trailing)
                }.accessibilityElement(children: .combine)
            }
        }
    }

    private var appReport: String {
        guard !model.demo else { return model.signature.report }
        let updates = model.updates
        return """
        Fanato \(updates.currentVersion) (\(updates.currentBuild)) · \(model.location.rawValue)
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        \(model.signature.report)
        """
    }

    var report: String {
        var lines = ["Fanato diagnostics", appReport, model.error, model.notice, failure].compactMap { $0 }
        if let data {
            lines.append(summary(data))
            lines.append(explanation(data))
            for group in Sensor.allCases { lines.append(data.groupReport(group)) }
            for fan in data.fans { lines.append("Fan \(fan.id + 1) · \(fan.modeLabel) · \(fan.speeds)") }
            for section in data.sections(matching: "") {
                for row in section.rows { lines.append(row.report) }
            }
        }
        return lines.joined(separator: "\n")
    }
}
