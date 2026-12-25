import AppKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import Observation

/// How long a manual Keep Awake session should run. `nil` deadline means indefinite.
enum KeepAwakeSpan: Equatable, Sendable {
    case indefinite
    case minutes(Int)

    static func clamp(_ minutes: Int) -> Int { min(1440, max(1, minutes)) }

    init(storageValue: String) {
        if storageValue.hasPrefix("m:"), let minutes = Int(storageValue.dropFirst(2)) {
            self = .minutes(Self.clamp(minutes))
        } else {
            self = .indefinite
        }
    }

    var storageValue: String {
        switch self {
        case .indefinite: return "indefinite"
        case .minutes(let minutes): return "m:\(Self.clamp(minutes))"
        }
    }

    static let presets: [KeepAwakeSpan] = [.indefinite, .minutes(30), .minutes(60), .minutes(120)]

    var menuTitle: String {
        switch self {
        case .indefinite: return "Indefinitely"
        case .minutes(30): return "30 minutes"
        case .minutes(60): return "1 hour"
        case .minutes(120): return "2 hours"
        case .minutes(let minutes): return "\(minutes) minutes"
        }
    }

    func deadline(from now: Date) -> Date? {
        switch self {
        case .indefinite: return nil
        case .minutes(let minutes): return now.addingTimeInterval(TimeInterval(Self.clamp(minutes) * 60))
        }
    }
}

enum KeepAwakeOrigin: Equatable, Sendable {
    case manual
    case automatic
}

enum KeepAwakePause: Equatable, Sendable {
    case unplugged
    case lowBattery(below: Int)
    case thermal

    var label: String {
        switch self {
        case .unplugged: return "Paused · unplugged"
        case .lowBattery(let below): return "Paused · battery below \(below)%"
        case .thermal: return "Paused · palm rest is hot"
        }
    }
}

/// Battery and power facts CoolRest already sampled. The manager never polls hardware.
struct KeepAwakeConditions: Equatable, Sendable {
    var isExternalConnected: Bool
    var chargePercent: Int
    var hasBattery: Bool
    var temperatureC: Double
}

struct KeepAwakeSettings: Equatable, Sendable {
    var restoreIndefinite: Bool
    var onlyWhilePluggedIn: Bool
    var lowBatteryCutoffEnabled: Bool
    var lowBatteryPercent: Int
    var thermalProtection: Bool
    var autoWhenPluggedIn: Bool
    var showMenuBarIndicator: Bool
    var preferredSpan: KeepAwakeSpan

    static let fresh = KeepAwakeSettings(
        restoreIndefinite: true,
        onlyWhilePluggedIn: false,
        lowBatteryCutoffEnabled: false,
        lowBatteryPercent: 20,
        thermalProtection: false,
        autoWhenPluggedIn: false,
        showMenuBarIndicator: true,
        preferredSpan: .indefinite
    )
}

struct KeepAwakePersisted: Equatable, Sendable {
    var restoreManualIndefinite: Bool
    var autoSuppressed: Bool

    static let empty = KeepAwakePersisted(restoreManualIndefinite: false, autoSuppressed: false)
}

struct KeepAwakeAssertionError: Error, Equatable {
    var code: Int32
}

@MainActor
protocol IdleDisplayAsserting: AnyObject {
    var isHeld: Bool { get }
    func acquire() throws
    func release()
}

@MainActor
protocol KeepAwakeStoring: AnyObject {
    var settings: KeepAwakeSettings { get set }
    var persisted: KeepAwakePersisted { get set }
    func observe(_ handler: @escaping @MainActor () -> Void)
}

/// One display-idle assertion while a session is allowed to hold.
/// Prevents user-idle display sleep (and the idle system sleep that goes with it).
/// Lid close, the Apple menu, and other forced sleep still win.
@MainActor
final class IOKitIdleDisplayAssertion: IdleDisplayAsserting {
    private(set) var isHeld = false
    private var assertionID: IOPMAssertionID = 0

    func acquire() throws {
        if isHeld { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "CoolRest Keep Awake" as CFString,
            &id
        )
        guard result == kIOReturnSuccess else {
            throw KeepAwakeAssertionError(code: result)
        }
        assertionID = id
        isHeld = true
    }

    func release() {
        guard isHeld else { return }
        let result = IOPMAssertionRelease(assertionID)
        if result == kIOReturnSuccess || result == kIOReturnNotFound {
            assertionID = 0
            isHeld = false
        }
    }
}

@MainActor
final class UserDefaultsKeepAwakeStore: KeepAwakeStoring {
    private let defaults: UserDefaults
    private var observer: NSObjectProtocol?
    private var handler: (@MainActor () -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var settings: KeepAwakeSettings {
        get {
            KeepAwakeSettings(
                restoreIndefinite: defaults.bool(forKey: Preferences.keepAwakeRestoreIndefinite),
                onlyWhilePluggedIn: defaults.bool(forKey: Preferences.keepAwakeOnlyWhilePluggedIn),
                lowBatteryCutoffEnabled: defaults.bool(forKey: Preferences.keepAwakeLowBatteryEnabled),
                lowBatteryPercent: Self.cutoff(defaults.integer(forKey: Preferences.keepAwakeLowBatteryPercent)),
                thermalProtection: defaults.bool(forKey: Preferences.keepAwakeThermalProtection),
                autoWhenPluggedIn: defaults.bool(forKey: Preferences.keepAwakeAutoWhenPluggedIn),
                showMenuBarIndicator: defaults.bool(forKey: Preferences.keepAwakeShowMenuBarIndicator),
                preferredSpan: KeepAwakeSpan(storageValue: defaults.string(forKey: Preferences.keepAwakePreferredSpan) ?? "")
            )
        }
        set {
            setBool(newValue.restoreIndefinite, Preferences.keepAwakeRestoreIndefinite)
            setBool(newValue.onlyWhilePluggedIn, Preferences.keepAwakeOnlyWhilePluggedIn)
            setBool(newValue.lowBatteryCutoffEnabled, Preferences.keepAwakeLowBatteryEnabled)
            setInt(Self.cutoff(newValue.lowBatteryPercent), Preferences.keepAwakeLowBatteryPercent)
            setBool(newValue.thermalProtection, Preferences.keepAwakeThermalProtection)
            setBool(newValue.autoWhenPluggedIn, Preferences.keepAwakeAutoWhenPluggedIn)
            setBool(newValue.showMenuBarIndicator, Preferences.keepAwakeShowMenuBarIndicator)
            setString(newValue.preferredSpan.storageValue, Preferences.keepAwakePreferredSpan)
        }
    }

    var persisted: KeepAwakePersisted {
        get {
            KeepAwakePersisted(
                restoreManualIndefinite: defaults.bool(forKey: Preferences.keepAwakePersistedManualIndefinite),
                autoSuppressed: defaults.bool(forKey: Preferences.keepAwakeAutoSuppressed)
            )
        }
        set {
            setBool(newValue.restoreManualIndefinite, Preferences.keepAwakePersistedManualIndefinite)
            setBool(newValue.autoSuppressed, Preferences.keepAwakeAutoSuppressed)
        }
    }

    func observe(_ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handler?() }
        }
    }

    private func setBool(_ value: Bool, _ key: String) {
        if defaults.object(forKey: key) == nil || defaults.bool(forKey: key) != value {
            defaults.set(value, forKey: key)
        }
    }

    private func setInt(_ value: Int, _ key: String) {
        if defaults.object(forKey: key) == nil || defaults.integer(forKey: key) != value {
            defaults.set(value, forKey: key)
        }
    }

    private func setString(_ value: String, _ key: String) {
        if defaults.string(forKey: key) != value {
            defaults.set(value, forKey: key)
        }
    }

    private static func cutoff(_ percent: Int) -> Int { min(100, max(1, percent == 0 ? 20 : percent)) }
}

@MainActor
final class InMemoryKeepAwakeStore: KeepAwakeStoring {
    private var onChange: (@MainActor () -> Void)?

    var settings: KeepAwakeSettings {
        didSet { if settings != oldValue { onChange?() } }
    }

    var persisted: KeepAwakePersisted {
        didSet { if persisted != oldValue { onChange?() } }
    }

    init(settings: KeepAwakeSettings = .fresh, persisted: KeepAwakePersisted = .empty) {
        self.settings = settings
        self.persisted = persisted
    }

    func observe(_ handler: @escaping @MainActor () -> Void) {
        onChange = handler
    }
}

enum KeepAwakeTimers: Sendable {
    case live
    case manual
}

/// Arms the wall-clock deadline. The manager calls `arm` only when the deadline
/// changes, and again after wake or a clock step. Telemetry ticks do not.
@MainActor
protocol KeepAwakeExpiryScheduling: AnyObject {
    func arm(after delay: TimeInterval, fire: @escaping @MainActor () -> Void)
    func disarm()
}

/// Continuous sleep stalls while the Mac sleeps, so it is not a wall clock.
/// Wake and clock-change notifications disarm and arm again from the current time.
@MainActor
final class TaskKeepAwakeExpiry: KeepAwakeExpiryScheduling {
    private var task: Task<Void, Never>?

    func arm(after delay: TimeInterval, fire: @escaping @MainActor () -> Void) {
        disarm()
        task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay), clock: .continuous)
            guard !Task.isCancelled else { return }
            fire()
        }
    }

    func disarm() {
        task?.cancel()
        task = nil
    }
}

enum KeepAwakeCopy {
    static func remaining(until deadline: Date, now: Date) -> String {
        let seconds = max(0, Int(deadline.timeIntervalSince(now)))
        if seconds >= 3600 {
            let hours = seconds / 3600
            let minutes = (seconds % 3600) / 60
            return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
        }
        if seconds >= 60 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    static func detail(
        engaged: Bool,
        origin: KeepAwakeOrigin?,
        deadline: Date?,
        pause: KeepAwakePause?,
        failure: String?,
        preferred: KeepAwakeSpan,
        now: Date
    ) -> String {
        if let failure { return failure }
        if let pause {
            if let deadline, deadline > now {
                return "\(pause.label) · \(remaining(until: deadline, now: now)) left"
            }
            return pause.label
        }
        guard engaged else { return preferred.menuTitle }
        if let deadline { return "\(remaining(until: deadline, now: now)) remaining" }
        return origin == .automatic ? "On until unplugged" : "Display stays on"
    }
}

/// Owns Keep Awake for the life of the app. Callers start, stop, or hand over a
/// power snapshot. Assertion lifetime, timers, and power rules stay inside.
@MainActor
@Observable
final class KeepAwakeManager {
    private(set) var isEngaged = false
    private(set) var isHolding = false
    private(set) var origin: KeepAwakeOrigin?
    private(set) var deadline: Date?
    private(set) var pause: KeepAwakePause?
    private(set) var failureMessage: String?
    private(set) var preferredSpan: KeepAwakeSpan = .indefinite

    @ObservationIgnored private let assertion: any IdleDisplayAsserting
    @ObservationIgnored private let store: any KeepAwakeStoring
    @ObservationIgnored private let hotThreshold: () -> Double
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var lastConditions: KeepAwakeConditions?
    @ObservationIgnored private var wasExternal: Bool?
    @ObservationIgnored private var autoSuppressed = false
    @ObservationIgnored private var lastAppliedSettings: KeepAwakeSettings?
    @ObservationIgnored private var lastHot: Double?
    @ObservationIgnored private var applyingStoreWrite = false
    @ObservationIgnored private var didRestore = false
    /// True until the first `note`. The launch sample must not rewrite persisted flags.
    @ObservationIgnored private var plugPolicyPending = true
    /// Restored restricted session with no sample yet. An explicit start does not set this.
    @ObservationIgnored private var deferHoldForSample = false
    @ObservationIgnored private let expiry: (any KeepAwakeExpiryScheduling)?
    @ObservationIgnored private var scheduledDeadline: Date?
    @ObservationIgnored private var expiryIsArmed = false
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var clockObserver: NSObjectProtocol?

    init(
        assertion: any IdleDisplayAsserting = IOKitIdleDisplayAssertion(),
        store: any KeepAwakeStoring = UserDefaultsKeepAwakeStore(),
        timers: KeepAwakeTimers = .live,
        expiry: (any KeepAwakeExpiryScheduling)? = nil,
        hotThreshold: @escaping () -> Double = { Preferences.currentHotC },
        now: @escaping () -> Date = Date.init,
        installWakeHandler: Bool = true
    ) {
        self.assertion = assertion
        self.store = store
        if let expiry {
            self.expiry = expiry
        } else if timers == .live {
            self.expiry = TaskKeepAwakeExpiry()
        } else {
            self.expiry = nil
        }
        self.hotThreshold = hotThreshold
        self.now = now
        self.preferredSpan = store.settings.preferredSpan
        self.lastAppliedSettings = store.settings
        self.lastHot = hotThreshold()
        store.observe { [weak self] in
            guard let self, !self.applyingStoreWrite else { return }
            self.settingsChanged()
        }
        if installWakeHandler {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.systemTimeChanged() }
            }
            clockObserver = NotificationCenter.default.addObserver(
                forName: .NSSystemClockDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.systemTimeChanged() }
            }
        }
    }

    /// Restores a saved session and, when `conditions` is present, applies pause
    /// rules before any assertion. Does not treat that sample as a plug edge.
    func restoreOnLaunch(_ conditions: KeepAwakeConditions? = nil) {
        guard !didRestore else { return }
        didRestore = true
        autoSuppressed = store.persisted.autoSuppressed
        if store.settings.restoreIndefinite, store.persisted.restoreManualIndefinite {
            session = Session(origin: .manual, deadline: nil)
        }
        if let conditions {
            lastConditions = conditions
        }
        deferHoldForSample = session != nil && conditions == nil && Self.restrictionsApply(store.settings)
        reconcile(now: now())
    }

    /// Wake and clock changes. Rearms a timed session from the wall clock.
    func systemTimeChanged() {
        reconcile(now: now(), rearmExpiry: true)
    }

    func start(_ span: KeepAwakeSpan) {
        let now = now()
        deferHoldForSample = false
        writeSettings { $0.preferredSpan = span }
        session = Session(origin: .manual, deadline: span.deadline(from: now))
        failureMessage = nil
        reconcile(now: now)
    }

    func selectPreferred(_ span: KeepAwakeSpan) {
        let now = now()
        writeSettings { $0.preferredSpan = span }
        if session?.origin == .manual {
            session?.deadline = span.deadline(from: now)
            failureMessage = nil
        }
        reconcile(now: now)
    }

    func stop() {
        let suppressAutomatic = session?.origin == .automatic
        session = nil
        if suppressAutomatic { autoSuppressed = true }
        failureMessage = nil
        reconcile(now: now())
    }

    func toggle() {
        if session == nil {
            start(store.settings.preferredSpan)
        } else {
            stop()
        }
    }

    func note(_ conditions: KeepAwakeConditions) {
        lastConditions = conditions
        plugPolicyPending = false
        deferHoldForSample = false
        reconcile(now: now())
    }

    /// Releases the assertion. An indefinite manual session stays recorded when restore is on.
    func shutdown() {
        reconcile(now: now())
        expiry?.disarm()
        expiryIsArmed = false
        scheduledDeadline = nil
        assertion.release()
        publish()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let clockObserver {
            NotificationCenter.default.removeObserver(clockObserver)
            self.clockObserver = nil
        }
    }

    func detail(now: Date? = nil) -> String {
        KeepAwakeCopy.detail(
            engaged: isEngaged,
            origin: origin,
            deadline: deadline,
            pause: pause,
            failure: failureMessage,
            preferred: preferredSpan,
            now: now ?? self.now()
        )
    }

    private func settingsChanged() {
        let settings = store.settings
        let hot = hotThreshold()
        let settingsDiffer = settings != lastAppliedSettings
        guard settingsDiffer || lastHot != hot else { return }
        let previous = lastAppliedSettings
        if settingsDiffer {
            if previous?.autoWhenPluggedIn == true, !settings.autoWhenPluggedIn, session?.origin == .automatic {
                session = nil
            } else if settings.autoWhenPluggedIn, previous?.autoWhenPluggedIn != true, session == nil, !autoSuppressed,
                      lastConditions?.isExternalConnected == true {
                session = Session(origin: .automatic, deadline: nil)
            }
            if session?.origin == .manual, settings.preferredSpan != previous?.preferredSpan {
                session?.deadline = settings.preferredSpan.deadline(from: now())
            }
        }
        reconcile(now: now())
    }

    private func reconcile(now: Date, rearmExpiry: Bool = false) {
        let settings = store.settings
        lastAppliedSettings = settings
        lastHot = hotThreshold()
        if let deadline = session?.deadline, now >= deadline {
            session = nil
            failureMessage = nil
        }
        if !plugPolicyPending {
            updatePower(settings: settings)
        }
        syncAssertion(settings: settings)
        persist(settings: settings)
        publish()
        scheduleExpiry(now: now, rearm: rearmExpiry)
    }

    private func updatePower(settings: KeepAwakeSettings) {
        guard let conditions = lastConditions else { return }
        let plugged = conditions.isExternalConnected
        defer { wasExternal = plugged }
        if wasExternal == nil {
            if !plugged {
                autoSuppressed = false
            } else if session == nil, settings.autoWhenPluggedIn, !autoSuppressed {
                session = Session(origin: .automatic, deadline: nil)
            }
            return
        }
        guard wasExternal != plugged else { return }
        autoSuppressed = false
        if plugged {
            if session == nil, settings.autoWhenPluggedIn {
                session = Session(origin: .automatic, deadline: nil)
            }
        } else if session?.origin == .automatic {
            session = nil
        }
    }

    private func syncAssertion(settings: KeepAwakeSettings) {
        let blocked = currentPause(settings: settings)
        let wantHold = session != nil && blocked == nil && !awaitingRestrictedSample(settings)
        if wantHold {
            if !assertion.isHeld {
                do {
                    try assertion.acquire()
                    failureMessage = nil
                } catch {
                    failureMessage = "Couldn't keep the display awake"
                }
            } else {
                failureMessage = nil
            }
        } else if assertion.isHeld {
            assertion.release()
            failureMessage = assertion.isHeld ? "Couldn't release Keep Awake" : nil
        } else if failureMessage != "Couldn't release Keep Awake" {
            failureMessage = nil
        }
    }

    /// A restored restricted session stays released until a sample exists, so
    /// launch cannot acquire and then immediately drop the assertion.
    private func awaitingRestrictedSample(_ settings: KeepAwakeSettings) -> Bool {
        deferHoldForSample && lastConditions == nil && Self.restrictionsApply(settings)
    }

    private static func restrictionsApply(_ settings: KeepAwakeSettings) -> Bool {
        settings.thermalProtection || settings.onlyWhilePluggedIn || settings.lowBatteryCutoffEnabled
    }

    private func currentPause(settings: KeepAwakeSettings) -> KeepAwakePause? {
        guard session != nil, let conditions = lastConditions else { return nil }
        if settings.thermalProtection, conditions.temperatureC >= hotThreshold() {
            return .thermal
        }
        if session?.origin == .manual, settings.onlyWhilePluggedIn, !conditions.isExternalConnected {
            return .unplugged
        }
        let rawCutoff = settings.lowBatteryPercent
        let cutoff = min(100, max(1, rawCutoff == 0 ? 20 : rawCutoff))
        if settings.lowBatteryCutoffEnabled, conditions.hasBattery, !conditions.isExternalConnected,
           conditions.chargePercent < cutoff {
            return .lowBattery(below: cutoff)
        }
        return nil
    }

    private func persist(settings: KeepAwakeSettings) {
        let next = KeepAwakePersisted(
            restoreManualIndefinite: session?.origin == .manual && session?.deadline == nil && settings.restoreIndefinite,
            autoSuppressed: autoSuppressed
        )
        guard next != store.persisted else { return }
        applyingStoreWrite = true
        store.persisted = next
        applyingStoreWrite = false
    }

    private func publish() {
        isEngaged = session != nil
        isHolding = assertion.isHeld
        origin = session?.origin
        deadline = session?.deadline
        pause = currentPause(settings: store.settings)
        preferredSpan = store.settings.preferredSpan
    }

    private func scheduleExpiry(now: Date, rearm: Bool) {
        guard let expiry else { return }
        let deadline = session?.deadline
        if !rearm, scheduledDeadline == deadline, deadline == nil || expiryIsArmed {
            return
        }
        if expiryIsArmed || (rearm && scheduledDeadline != nil) {
            expiry.disarm()
        }
        expiryIsArmed = false
        scheduledDeadline = deadline
        guard let deadline else { return }
        let delay = deadline.timeIntervalSince(now)
        guard delay > 0 else { return }
        expiryIsArmed = true
        expiry.arm(after: delay) { [weak self] in
            guard let self else { return }
            self.expiryIsArmed = false
            self.reconcile(now: self.now())
        }
    }

    private func writeSettings(_ update: (inout KeepAwakeSettings) -> Void) {
        var next = store.settings
        update(&next)
        guard next != store.settings else { return }
        applyingStoreWrite = true
        store.settings = next
        applyingStoreWrite = false
    }

    private struct Session {
        var origin: KeepAwakeOrigin
        var deadline: Date?
    }

    /// Snapshot and preview hosts. Never talks to IOKit.
    static func preview() -> KeepAwakeManager {
        KeepAwakeManager(
            assertion: InactiveIdleDisplayAssertion(),
            store: InMemoryKeepAwakeStore(),
            timers: .manual,
            installWakeHandler: false
        )
    }
}

/// In-memory stand-in so screenshots and previews never create a power assertion.
@MainActor
final class InactiveIdleDisplayAssertion: IdleDisplayAsserting {
    private(set) var isHeld = false

    func acquire() throws { isHeld = true }
    func release() { isHeld = false }
}

/// Pushes samples the thermal monitor already took. No second timer.
@MainActor
final class KeepAwakeTelemetryLink {
    private var monitor: ThermalMonitor?
    private var manager: KeepAwakeManager?

    func connect(monitor: ThermalMonitor, manager: KeepAwakeManager) {
        self.monitor = monitor
        self.manager = manager
        let conditions = Self.conditions(from: monitor.battery)
        manager.restoreOnLaunch(conditions)
        manager.note(conditions)
        observe()
    }

    static func conditions(from battery: BatteryTelemetry) -> KeepAwakeConditions {
        KeepAwakeConditions(
            isExternalConnected: battery.isExternalConnected,
            chargePercent: battery.chargePercent,
            hasBattery: battery.hasBattery,
            temperatureC: battery.temperatureC
        )
    }

    private func observe() {
        guard let monitor else { return }
        withObservationTracking {
            _ = monitor.battery
        } onChange: {
            Task { @MainActor in
                self.push()
                self.observe()
            }
        }
    }

    private func push() {
        guard let monitor, let manager else { return }
        let battery = monitor.battery
        manager.note(Self.conditions(from: battery))
    }
}
