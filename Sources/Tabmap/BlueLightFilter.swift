import AppKit
import QuartzCore
import SwiftUI
import TabMapCore

// Blue light filter: a warm layer over the window, multiplied into what is under it, so whites turn
// amber and blacks stay black. It can follow a schedule (sunset to sunrise for this time zone's
// city, or set hours); switching it by hand holds until the schedule next changes, like Night Shift.

@MainActor
final class BlueLightFilter: ObservableObject {
    static let shared = BlueLightFilter()

    enum ScheduleKind: String { case off, sun, hours }

    private enum Key {
        static let manual = "blueLightOn"
        static let strength = "blueLightStrength"
        static let schedule = "blueLightSchedule"
        static let from = "blueLightFrom"
        static let to = "blueLightTo"
        static let override = "blueLightOverride"
        static let overrideUntil = "blueLightOverrideUntil"
    }

    /// 0.1 (barely warm) to 1 (deep amber).
    @Published var strength: Double { didSet { defaults.set(strength, forKey: Key.strength) } }
    @Published var scheduleKind: ScheduleKind {
        didSet { defaults.set(scheduleKind.rawValue, forKey: Key.schedule); clearOverride(); update() }
    }
    @Published var fromMinutes: Int { didSet { defaults.set(fromMinutes, forKey: Key.from); clearOverride(); update() } }
    @Published var toMinutes: Int { didSet { defaults.set(toMinutes, forKey: Key.to); clearOverride(); update() } }
    /// Whether the filter shows right now.
    @Published private(set) var isActive = false

    /// On or off when there is no schedule.
    private var manualOn: Bool { didSet { defaults.set(manualOn, forKey: Key.manual) } }
    /// A hand-made switch against the schedule, kept until the schedule's next change.
    private var override: (on: Bool, until: Date)?
    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private lazy var place: Coordinate = SunTimes.coordinate(for: .current, table: SunTimes.systemZoneTable())

    private init() {
        strength = defaults.object(forKey: Key.strength) as? Double ?? 0.5
        scheduleKind = ScheduleKind(rawValue: defaults.string(forKey: Key.schedule) ?? "") ?? .off
        fromMinutes = defaults.object(forKey: Key.from) as? Int ?? 21 * 60
        toMinutes = defaults.object(forKey: Key.to) as? Int ?? 7 * 60
        manualOn = defaults.bool(forKey: Key.manual)
        if let until = defaults.object(forKey: Key.overrideUntil) as? Date, until > Date() {
            override = (defaults.bool(forKey: Key.override), until)
        }
        update()
        NotificationCenter.default.addObserver(forName: NSNotification.Name.NSSystemTimeZoneDidChange, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.place = SunTimes.coordinate(for: .current, table: SunTimes.systemZoneTable())
                self.update()
            }
        }
        // Waking from sleep can skip past a sunset.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
    }

    var schedule: NightSchedule {
        switch scheduleKind {
        case .off: return .off
        case .sun: return .sunsetToSunrise
        case .hours: return .hours(from: fromMinutes, to: toMinutes)
        }
    }

    func toggle() { setActive(!isActive) }

    func setActive(_ on: Bool) {
        if scheduleKind == .off {
            manualOn = on
        } else {
            let scheduled = schedule.isOn(at: Date(), place: place, zone: .current)
            if on == scheduled {
                clearOverride()
            } else {
                let until = schedule.nextChange(after: Date(), place: place, zone: .current) ?? Date().addingTimeInterval(12 * 3600)
                override = (on, until)
                defaults.set(on, forKey: Key.override)
                defaults.set(until, forKey: Key.overrideUntil)
            }
        }
        update()
    }

    private func clearOverride() {
        override = nil
        defaults.removeObject(forKey: Key.overrideUntil)
    }

    private func update() {
        let now = Date()
        if let o = override, o.until <= now { clearOverride() }
        let on: Bool
        if let o = override { on = o.on }
        else if scheduleKind == .off { on = manualOn }
        else { on = schedule.isOn(at: now, place: place, zone: .current) }
        if isActive != on { isActive = on }

        timer?.invalidate()
        timer = nil
        let next = [override?.until, schedule.nextChange(after: now, place: place, zone: .current)].compactMap { $0 }.min()
        if let next {
            let timer = Timer(fire: next.addingTimeInterval(1), interval: 0, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.update() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    // MARK: Text

    var scheduleSummary: String {
        let time = DateFormatter()
        time.timeStyle = .short
        time.dateStyle = .none
        let now = Date()
        switch scheduleKind {
        case .off:
            return "Switch it here, in Settings, or with \(Shortcuts.shared.combo(.blueLightFilter)?.display ?? "a shortcut"). Settings can turn it on at sunset."
        case .sun, .hours:
            var text = scheduleKind == .sun ? "On from sunset to sunrise" : "On from \(time.string(from: minutesToday(fromMinutes))) to \(time.string(from: minutesToday(toMinutes)))"
            if scheduleKind == .sun, let sun = SunTimes.riseAndSet(on: now, at: place, zone: .current) {
                text += " (today \(time.string(from: sun.set)) to \(time.string(from: sun.rise)), for \(TimeZone.current.identifier.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? "your time zone"))"
            }
            if let o = override {
                text += ". Switched \(o.on ? "on" : "off") by hand until \(time.string(from: o.until))."
            } else {
                text += "."
            }
            return text
        }
    }

    private func minutesToday(_ minutes: Int) -> Date {
        Calendar.current.startOfDay(for: Date()).addingTimeInterval(TimeInterval(minutes * 60))
    }

    func timeBinding(_ path: ReferenceWritableKeyPath<BlueLightFilter, Int>) -> Binding<Date> {
        Binding(
            get: { self.minutesToday(self[keyPath: path]) },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                self[keyPath: path] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            })
    }

    /// The multiply color for a strength: toward roughly 2700 K at full strength.
    static func tint(_ strength: Double) -> NSColor {
        let s = max(0, min(1, strength))
        return NSColor(srgbRed: 1, green: 1 - 0.32 * s, blue: 1 - 0.68 * s, alpha: 1)
    }
}

/// Warms the window it sits in: a color matrix on the window's content view scales red, green
/// and blue, so whites turn amber and blacks stay black, web pages included. Takes no space and
/// ignores the mouse; fades between strengths.
struct BlueLightOverlay: NSViewRepresentable {
    @ObservedObject private var filter = BlueLightFilter.shared

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.target = filter.isActive ? filter.strength : 0
    }

    final class Probe: NSView {
        var target: Double = 0 { didSet { if target != oldValue { fade() } } }
        private var shown: Double = 0
        private var timer: Timer?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply(shown)
            fade()
        }

        private func fade() {
            timer?.invalidate()
            let start = shown, end = target, began = Date()
            // Long fades for the schedule would look like a bug; half a second reads as a change.
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    let t = min(1, Date().timeIntervalSince(began) / 0.5)
                    let eased = t * t * (3 - 2 * t)
                    self.shown = start + (end - start) * eased
                    self.apply(self.shown)
                    if t >= 1 { timer.invalidate() }
                }
            }
        }

        private func apply(_ strength: Double) {
            guard let content = window?.contentView else { return }
            content.wantsLayer = true
            if strength <= 0.001 {
                if !(content.contentFilters.isEmpty) { content.contentFilters = [] }
                return
            }
            let tint = BlueLightFilter.tint(strength)
            guard let matrix = CIFilter(name: "CIColorMatrix") else { return }
            matrix.setDefaults()
            matrix.setValue(CIVector(x: tint.redComponent, y: 0, z: 0, w: 0), forKey: "inputRVector")
            matrix.setValue(CIVector(x: 0, y: tint.greenComponent, z: 0, w: 0), forKey: "inputGVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: tint.blueComponent, w: 0), forKey: "inputBVector")
            content.contentFilters = [matrix]
        }
    }
}
