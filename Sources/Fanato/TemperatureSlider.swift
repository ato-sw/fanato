import FanatoCore
import SwiftUI

/// One Celsius scale for both handles. Keep the selected handle and the
/// original grab offset throughout a drag, even past the other handle.
struct TemperatureScale {
    enum Handle: CaseIterable { case target, fullSpeed }
    struct Drag {
        let handle: Handle
        let offset: CGFloat
    }

    static let radius: CGFloat = 10
    private let lower = FanatoCore.Settings.targetRange.lowerBound
    private let upper = FanatoCore.Settings.fullSpeedRange.upperBound
    let width: CGFloat

    private var span: CGFloat { max(1, width - 2 * Self.radius) }

    func x(_ value: Double) -> CGFloat {
        Self.radius + span * (value - lower) / (upper - lower)
    }

    func begin(at start: CGFloat, settings: FanatoCore.Settings) -> Drag {
        let fromTarget = start - x(settings.target)
        let fromFull = start - x(settings.fullSpeed)
        let target = abs(fromTarget) <= abs(fromFull)
        let offset = target ? fromTarget : fromFull
        return Drag(handle: target ? .target : .fullSpeed, offset: abs(offset) <= Self.radius ? offset : 0)
    }

    func degrees(at point: CGFloat, drag: Drag) -> Double {
        lower + (point - drag.offset - Self.radius) / span * (upper - lower)
    }
}

struct TemperatureSlider: View {
    private typealias Handle = TemperatureScale.Handle
    @Binding var settings: FanatoCore.Settings
    @FocusState private var focus: Handle?
    @State private var drag: TemperatureScale.Drag?

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                label(.target)
                Spacer()
                label(.fullSpeed)
            }.accessibilityHidden(true)
            GeometryReader { proxy in
                let scale = TemperatureScale(width: proxy.size.width)
                let target = scale.x(settings.target)
                let full = scale.x(settings.fullSpeed)
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.17)).frame(height: 6)
                    Capsule().fill(LinearGradient(colors: [.orange, .red], startPoint: .leading, endPoint: .trailing))
                        .frame(width: full - target, height: 6).offset(x: target)
                    ForEach(Handle.allCases, id: \.self) { handle in
                        thumb(handle).offset(x: scale.x(value(handle)) - TemperatureScale.radius)
                    }
                }
                .frame(height: proxy.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { event in
                        let selection = drag ?? scale.begin(at: event.startLocation.x, settings: settings)
                        drag = selection
                        focus = selection.handle
                        set(selection.handle, to: scale.degrees(at: event.location.x, drag: selection))
                    }
                    .onEnded { _ in drag = nil })
            }
            .frame(height: 26)
        }
    }

    private func value(_ handle: Handle) -> Double {
        handle == .target ? settings.target : settings.fullSpeed
    }

    private func set(_ handle: Handle, to degrees: Double) {
        switch handle {
        case .target: settings.setTarget(degrees)
        case .fullSpeed: settings.setFullSpeed(degrees)
        }
    }

    private func label(_ handle: Handle) -> some View {
        HStack(spacing: 5) {
            Circle().fill(handle == .target ? Color.primary : .red).frame(width: 7, height: 7)
            Text(handle == .target ? "Target" : "Full speed").fontWeight(.medium)
            Text("\(value(handle), specifier: "%.0f") °C").monospacedDigit().bold()
        }
        .help(handle == .target ? "Aim for this average on the selected sensor."
              : "Run fans at maximum speed when the CPU or GPU average reaches this temperature. A single monitored probe also triggers full speed at \(Int(Controller.peakOverride)) °C.")
    }

    private func thumb(_ handle: Handle) -> some View {
        let diameter = 2 * TemperatureScale.radius
        return Circle().fill(.white)
            .overlay(Circle().stroke(.black.opacity(0.1)))
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
            .overlay(Circle().fill(handle == .target ? Color.black : .red).padding(6))
            .frame(width: diameter, height: diameter)
            .focusable()
            .focused($focus, equals: handle)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .downArrow, .upArrow]) { key in
                let increment = key.key == .rightArrow || key.key == .upArrow
                set(handle, to: value(handle) + (increment ? 1 : -1))
                return .handled
            }
            .accessibilityRepresentation {
                let low = settings.target + FanatoCore.Settings.minimumGap
                let range = handle == .target ? FanatoCore.Settings.targetRange : low...FanatoCore.Settings.fullSpeedRange.upperBound
                Slider(value: Binding(get: { value(handle) }, set: { set(handle, to: $0) }), in: range, step: 1) {
                    Text(handle == .target ? "Target temperature" : "Full speed temperature")
                }
                .accessibilityValue("\(value(handle), specifier: "%.0f") degrees Celsius")
            }
    }
}
