import AtoUpdates
import FanatoCore
import ServiceManagement
import SwiftUI

private let coral = Color(red: 242/255, green: 107/255, blue: 79/255)

struct Panel: View {
    @Bindable var model: Monitor

    var body: some View {
        VStack(spacing: 13) {
            HStack(spacing: 7) {
                Image(nsImage: NSImage(size: .init(width: 23, height: 23), flipped: true) { bounds in
                    Aperture.draw(in: bounds, color: NSColor(coral))
                    return true
                }).accessibilityHidden(true)
                Text("Fanato").font(.system(size: 17, weight: .bold, design: .rounded))
                if model.demo {
                    Text("DEMO").font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.primary.opacity(0.08), in: Capsule())
                }
                Spacer()
                Button("Diagnostics", systemImage: "waveform.path.ecg") {
                    model.showingDiagnostics = true
                }.buttonStyle(.borderless).font(.callout)
                Button("Quit Fanato", systemImage: "power") { NSApp.terminate(nil) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut("q").help("Quit Fanato")
            }
            Picker("Sensor", selection: $model.settings.sensor) {
                ForEach(Sensor.allCases, id: \.self) { sensor in
                    Text(sensor.rawValue.uppercased() + " avg" + (model.sample?.temperatures[sensor].map { String(format: "  %.0f°", $0) } ?? "")).tag(sensor)
                }
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)

            Dial(temperature: model.sample?.temperatures[model.settings.sensor],
                 baseline: model.baseline, target: model.settings.target, fullSpeed: model.settings.fullSpeed)

            if let fans = model.sample?.fans, !fans.isEmpty {
                HStack(spacing: 12) {
                    ForEach(fans, id: \.id) { fan in
                        if fan.id != fans.first?.id { Divider().frame(height: 18) }
                        HStack(spacing: 5) {
                            Image(systemName: "fanblades").foregroundStyle(.secondary)
                            Text(String(format: "%.0f", fan.rpm)).monospacedDigit().fontWeight(.medium)
                            Text("RPM").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Fan \(fan.id + 1), \(fan.rpm, specifier: "%.0f") RPM")
                        .help("Fan \(fan.id + 1)")
                    }
                }
            }
            Divider()
            TemperatureSlider(settings: $model.settings).tint(coral)
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: Binding(get: { model.coolingRequested }, set: { $0 ? model.start() : model.stop() })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Adaptive cooling").fontWeight(.semibold)
                        Text(owner).font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).tint(coral)
                    .help("Quitting returns fan control to macOS. Leave this on to resume after a clean quit. Cooling won’t resume if GPU readings are unavailable when you quit.")
                    .disabled(!model.coolingRequested && ((!model.demo && (!model.canUseHelper || model.status != .enabled)) ||
                              !model.canRequestCooling || model.stopping))
                if let error = model.error {
                    Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if let message = model.notice {
                    Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let advice = model.installationAdvice {
                    Text(advice)
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                } else if let warning = model.signature.warning {
                    Text(warning + " Open Diagnostics to retry.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                } else if model.canUseHelper && model.canRequestCooling && model.status != .enabled {
                    Button(model.status == .requiresApproval ? "Approve helper in System Settings…" : "Install cooling helper…") {
                        model.register()
                    }
                }
            }
            Divider()
            Toggle("Show temperature in menu bar", isOn: $model.showTemperature)
                .toggleStyle(.checkbox).font(.callout).tint(coral)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("Show the selected CPU or GPU average next to Fanato’s icon")
            UpdateFooter(updates: model.updates, installBlocker: model.updateBlocker)
        }
        .padding(20).frame(width: 318)
    }

    private var owner: String {
        if model.stopping { return "Returning control to macOS…" }
        if model.uncertain { return "Fan control unconfirmed" }
        if model.resumePending { return "Checking sensors…" }
        if model.waitingForGPU { return "Waiting for GPU" }
        if model.waitingForFans { return "Waiting for fans" }
        if model.reconnecting { return "Reconnecting after a delay…" }
        if model.state.enabled { return model.state.decision == nil ? "Starting…" : "Fanato controls the fans" }
        return "Monitoring only"
    }
}

private struct UpdateFooter: View {
    @Bindable var updates: UpdateModel
    let installBlocker: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Text("Version \(updates.currentVersion) (\(updates.currentBuild))")
                    .monospacedDigit().foregroundStyle(.secondary)
                Button(updates.isChecking ? "Checking…" : "Check Now") { updates.checkNow() }
                    .buttonStyle(.borderless)
                    .disabled(updates.isChecking || updates.isInstalling)
                    .help("Check GitHub for a new version of Fanato")
                Spacer(minLength: 0)
                if let checked = updates.lastChecked, updates.availableUpdate == nil,
                   !updates.isChecking, updates.errorMessage == nil,
                   Calendar.current.isDateInToday(checked) {
                    ViewThatFits(in: .horizontal) {
                        Text("Up to date").font(.caption)
                        Image(systemName: "checkmark.circle").accessibilityLabel("Up to date")
                    }.foregroundStyle(.secondary)
                }
                Menu("Update settings", systemImage: "gearshape") {
                    Toggle("Check for updates weekly", isOn: $updates.checksAutomatically)
                    Toggle("Notify me about updates", isOn: Binding(
                        get: { updates.notificationsEnabled }, set: updates.setNotificationsEnabled
                    ))
                    if let checked = updates.lastChecked {
                        Divider()
                        Text("Last checked \(checked.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly)
                .fixedSize().help("Update settings")
            }
            if let release = updates.availableUpdate {
                HStack(spacing: 8) {
                    if updates.canInstall {
                        Link(destination: release.releaseURL) {
                            Label("\(release.version) available", systemImage: "arrow.up.right.square")
                        }
                        .help("View release notes and downloads on GitHub")
                    } else {
                        Text("\(release.version) available").fontWeight(.medium)
                    }
                    Spacer(minLength: 0)
                    if let retry = updates.retryRelaunch {
                        Button("Retry Restart", action: retry).controlSize(.small)
                    } else if updates.isInstalling {
                        ProgressView().controlSize(.mini)
                        Text("Installing…")
                    } else if updates.canInstall {
                        Button("Install & Restart") { updates.install() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                            .disabled(updates.isChecking || installBlocker != nil)
                            .help("Install \(release.version) and restart Fanato")
                    } else {
                        Link("View on GitHub", destination: release.releaseURL)
                    }
                }
                if updates.retryRelaunch != nil {
                    Text("The update is ready. Fanato needs to quit to finish installing.")
                }
            }
            if updates.canInstall, let installBlocker { Text(installBlocker) }
            if let message = updates.errorMessage, message != installBlocker { Text(message) }
            if let message = updates.notificationMessage { Text(message).foregroundStyle(.secondary) }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .disabled(updates.isDemo)
    }
}

private struct Dial: View {
    let temperature: Double?
    let baseline: Double?
    let target: Double
    let fullSpeed: Double

    private func fraction(_ degrees: Double) -> Double {
        min(1, max(0, (degrees - 20) / 80))
    }

    var body: some View {
        ZStack(alignment: .top) {
            ZStack {
                track(1).foregroundStyle(.primary.opacity(0.09))
                track(fraction(temperature ?? 0)).foregroundStyle(
                    AngularGradient(colors: [.orange.opacity(0.65), coral, .red], center: .center,
                                    startAngle: .degrees(0), endAngle: .degrees(270)))
                ForEach(0...32, id: \.self) { index in
                    Capsule().fill(.secondary.opacity(0.45))
                        .frame(width: 1, height: index % 4 == 0 ? 6 : 3)
                        .offset(y: -74).rotationEffect(.degrees(-135 + 270 * Double(index) / 32))
                }
                marker(target, color: .primary)
                marker(fullSpeed, color: .red)
            }.frame(width: 174, height: 174)
            VStack(spacing: 3) {
                Text(temperature.map { String(format: "%.0f°", $0) } ?? "–")
                    .font(.system(size: 48, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("Baseline " + (baseline.map { String(format: "%.0f°", $0) } ?? "–"))
                    .foregroundStyle(.secondary).font(.callout)
                    .help("Learned while adaptive cooling is on")
            }.padding(.top, 49)
        }
        .frame(height: 155, alignment: .top)
        .padding(.top, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Average temperature")
        .accessibilityValue((temperature.map { String(format: "%.0f degrees Celsius", $0) } ?? "Unavailable")
                            + (baseline.map { String(format: ", baseline %.0f degrees Celsius", $0) } ?? ""))
    }

    private func marker(_ degrees: Double, color: Color) -> some View {
        Capsule().fill(color).frame(width: 3, height: 17)
            .background(Capsule().stroke(.background, lineWidth: 2))
            .offset(y: -87).rotationEffect(.degrees(-135 + 270 * fraction(degrees)))
    }

    private func track(_ progress: Double) -> some View {
        Circle().trim(from: 0, to: progress * 0.75)
            .stroke(style: StrokeStyle(lineWidth: 9, lineCap: .round))
            .rotationEffect(.degrees(135))
    }
}
