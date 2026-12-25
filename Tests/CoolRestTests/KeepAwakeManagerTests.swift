import Foundation
import Testing
@testable import CoolRest

@MainActor
@Suite("Keep Awake")
struct KeepAwakeManagerTests {
    @Test("Fresh settings leave Keep Awake off")
    func freshDefaultsAreOff() {
        let settings = KeepAwakeSettings.fresh
        #expect(settings.restoreIndefinite)
        #expect(!settings.onlyWhilePluggedIn)
        #expect(!settings.lowBatteryCutoffEnabled)
        #expect(settings.lowBatteryPercent == 20)
        #expect(!settings.thermalProtection)
        #expect(!settings.autoWhenPluggedIn)
        #expect(settings.showMenuBarIndicator)
        #expect(settings.preferredSpan == .indefinite)

        let rig = KeepAwakeRig()
        #expect(!rig.manager.isEngaged)
        #expect(!rig.manager.isHolding)
        #expect(rig.assertion.acquireCount == 0)
        #expect(rig.store.persisted == .empty)
    }

    @Test("Start holds one assertion and a second start does not create another")
    func singleAssertionAcrossRestarts() {
        let rig = KeepAwakeRig()
        rig.manager.start(.indefinite)
        #expect(rig.manager.isEngaged)
        #expect(rig.manager.isHolding)
        #expect(rig.manager.origin == .manual)
        #expect(rig.assertion.acquireCount == 1)

        rig.manager.start(.indefinite)
        rig.manager.toggle()
        #expect(rig.assertion.acquireCount == 1)
        #expect(!rig.manager.isEngaged)
        #expect(!rig.assertion.isHeld)

        rig.manager.stop()
        #expect(rig.assertion.releaseCount == 1)
        #expect(rig.assertion.acquireCount == 1)
    }

    @Test("Pause releases and resume creates one new assertion")
    func pauseThenResume() {
        let rig = KeepAwakeRig(settings: hotSettings())
        rig.manager.start(.indefinite)
        rig.note(temp: 41)
        #expect(rig.manager.pause == .thermal)
        #expect(!rig.manager.isHolding)
        #expect(rig.manager.isEngaged)
        #expect(rig.assertion.releaseCount == 1)

        rig.note(temp: 40.9)
        #expect(rig.manager.pause == nil)
        #expect(rig.manager.isHolding)
        #expect(rig.assertion.acquireCount == 2)
        #expect(rig.assertion.releaseCount == 1)
    }

    @Test("A failed acquire stays engaged without holding, then clears on success")
    func acquireFailureThenRetry() {
        let rig = KeepAwakeRig()
        rig.assertion.failAcquire = true
        rig.manager.start(.indefinite)
        #expect(rig.manager.isEngaged)
        #expect(!rig.manager.isHolding)
        #expect(rig.manager.failureMessage == "Couldn't keep the display awake")
        #expect(rig.assertion.acquireCount == 1)

        rig.note()
        #expect(rig.assertion.acquireCount == 2)
        #expect(!rig.manager.isHolding)

        rig.assertion.failAcquire = false
        rig.note()
        #expect(rig.manager.isHolding)
        #expect(rig.manager.failureMessage == nil)
        #expect(rig.assertion.acquireCount == 3)
    }

    @Test("A failed release stays visible while stopped and retries on the next sample")
    func releaseFailure() {
        let rig = KeepAwakeRig()
        rig.manager.start(.indefinite)
        rig.assertion.failRelease = true
        rig.manager.stop()
        #expect(!rig.manager.isEngaged)
        #expect(rig.assertion.isHeld)
        #expect(rig.assertion.releaseCount == 1)
        #expect(rig.manager.failureMessage == "Couldn't release Keep Awake")
        #expect(rig.manager.detail() == "Couldn't release Keep Awake")

        rig.note()
        #expect(rig.assertion.releaseCount == 2)
        #expect(rig.assertion.isHeld)
        #expect(rig.manager.detail() == "Couldn't release Keep Awake")

        rig.assertion.failRelease = false
        rig.note()
        #expect(!rig.assertion.isHeld)
        #expect(rig.manager.failureMessage == nil)
        #expect(rig.manager.detail() == "Indefinitely")
    }

    @Test("A failed release while paused stays visible and retries on the next sample")
    func releaseFailureWhilePaused() {
        let rig = KeepAwakeRig(settings: hotSettings())
        rig.manager.start(.indefinite)
        rig.assertion.failRelease = true
        rig.note(temp: 50)
        #expect(rig.manager.pause == .thermal)
        #expect(rig.manager.isHolding)
        #expect(rig.manager.detail() == "Couldn't release Keep Awake")

        rig.note(temp: 50)
        #expect(rig.assertion.releaseCount == 2)
        #expect(rig.manager.detail() == "Couldn't release Keep Awake")

        rig.assertion.failRelease = false
        rig.note(temp: 50)
        #expect(!rig.manager.isHolding)
        #expect(rig.manager.pause == .thermal)
        #expect(rig.manager.failureMessage == nil)
        #expect(rig.manager.detail().hasPrefix("Paused"))
    }

    @Test("Choosing a duration while off only stores it")
    func selectPreferredWhileOff() {
        let rig = KeepAwakeRig()
        rig.manager.selectPreferred(.minutes(30))
        #expect(!rig.manager.isEngaged)
        #expect(rig.assertion.acquireCount == 0)
        #expect(rig.manager.preferredSpan == .minutes(30))
        #expect(rig.manager.detail() == "30 minutes")

        rig.manager.toggle()
        #expect(rig.manager.deadline == rig.clock.date.addingTimeInterval(30 * 60))
        #expect(rig.assertion.acquireCount == 1)
    }

    @Test("Restarting the same timed span resets the deadline without a second assertion")
    func restartResetsDeadline() {
        let rig = KeepAwakeRig()
        rig.manager.start(.minutes(30))
        let first = rig.manager.deadline
        #expect(rig.manager.detail() == "30m remaining")
        rig.clock.date = rig.clock.date.addingTimeInterval(60)
        rig.manager.start(.minutes(30))
        #expect(rig.assertion.acquireCount == 1)
        #expect(rig.manager.deadline == rig.clock.date.addingTimeInterval(30 * 60))
        #expect(rig.manager.deadline != first)
    }

    @Test("A timed session expires on the wall clock even while paused")
    func expiresWhilePaused() {
        let rig = KeepAwakeRig(settings: hotSettings())
        rig.manager.start(.minutes(30))
        let deadline = rig.manager.deadline
        rig.note(temp: 50)
        #expect(rig.manager.pause == .thermal)
        #expect(rig.manager.deadline == deadline)
        #expect(rig.manager.detail().contains("left"))

        rig.clock.date = deadline!.addingTimeInterval(1)
        rig.note(temp: 50)
        #expect(!rig.manager.isEngaged)
        #expect(!rig.assertion.isHeld)
        #expect(rig.manager.pause == nil)
    }

    @Test("Plugging in starts an automatic session and unplugging ends it")
    func autoPlugEdges() {
        let rig = KeepAwakeRig(settings: autoSettings())
        rig.note(external: true)
        #expect(rig.manager.origin == .automatic)
        #expect(rig.manager.isHolding)
        #expect(rig.manager.detail() == "On until unplugged")

        rig.note(external: false)
        #expect(!rig.manager.isEngaged)
        #expect(!rig.assertion.isHeld)
        #expect(!rig.store.persisted.autoSuppressed)
    }

    @Test("The first plugged sample starts auto, and stopping it waits for the next plug-in")
    func autoSuppression() {
        let rig = KeepAwakeRig(settings: autoSettings())
        rig.note(external: false)
        #expect(!rig.manager.isEngaged)

        rig.note(external: true)
        rig.manager.stop()
        #expect(!rig.manager.isEngaged)
        #expect(rig.store.persisted.autoSuppressed)
        rig.note(external: true)
        #expect(!rig.manager.isEngaged)

        rig.note(external: false)
        rig.note(external: true)
        #expect(rig.manager.origin == .automatic)
        #expect(!rig.store.persisted.autoSuppressed)
    }

    @Test("Stopping a manual session while plugged does not start auto")
    func manualStopDoesNotStartAuto() {
        let rig = KeepAwakeRig(settings: autoSettings())
        rig.note(external: true)
        rig.manager.start(.indefinite)
        #expect(rig.manager.origin == .manual)
        rig.manager.stop()
        rig.note(external: true)
        #expect(!rig.manager.isEngaged)
        #expect(!rig.store.persisted.autoSuppressed)
    }

    @Test("Turning auto on while plugged starts it, and turning it off ends it without suppressing")
    func autoSettingLive() {
        let rig = KeepAwakeRig()
        rig.note(external: true)
        #expect(!rig.manager.isEngaged)

        rig.update { $0.autoWhenPluggedIn = true }
        #expect(rig.manager.origin == .automatic)

        rig.update { $0.autoWhenPluggedIn = false }
        #expect(!rig.manager.isEngaged)
        #expect(!rig.store.persisted.autoSuppressed)

        rig.update { $0.autoWhenPluggedIn = true }
        #expect(rig.manager.origin == .automatic)
    }

    @Test("A manual session survives unplug unless only-while-plugged is on")
    func manualUnplugRules() {
        let rig = KeepAwakeRig()
        rig.manager.start(.indefinite)
        rig.note(external: true)
        rig.note(external: false)
        #expect(rig.manager.isHolding)
        #expect(rig.manager.pause == nil)

        rig.update { $0.onlyWhilePluggedIn = true }
        #expect(rig.manager.pause == .unplugged)
        #expect(!rig.manager.isHolding)
        #expect(rig.manager.isEngaged)

        rig.note(external: true)
        #expect(rig.manager.pause == nil)
        #expect(rig.manager.isHolding)
    }

    @Test("Low battery pauses only on battery power, and the cutoff itself does not")
    func lowBatteryCutoff() {
        let rig = KeepAwakeRig(settings: batterySettings())
        rig.manager.start(.indefinite)
        rig.note(external: false, charge: 19)
        #expect(rig.manager.pause == .lowBattery(below: 20))
        #expect(!rig.manager.isHolding)

        rig.note(external: false, charge: 20)
        #expect(rig.manager.pause == nil)
        #expect(rig.manager.isHolding)

        rig.note(external: true, charge: 5)
        #expect(rig.manager.pause == nil)

        rig.note(external: false, charge: 0, battery: false)
        #expect(rig.manager.pause == nil)
        #expect(rig.manager.isHolding)
    }

    @Test("Heat pauses at the hot threshold, including while plugged, and a lower threshold applies live")
    func thermalProtection() {
        let rig = KeepAwakeRig(settings: hotSettings())
        rig.manager.start(.indefinite)
        rig.note(external: true, temp: 41)
        #expect(rig.manager.pause == .thermal)
        rig.note(external: true, temp: 40.9)
        #expect(rig.manager.isHolding)

        rig.hot.value = 39
        rig.note(external: true, temp: 40)
        #expect(rig.manager.pause == .thermal)
    }

    @Test("Heat wins over unplug, which wins over low battery")
    func pausePriority() {
        var settings = hotSettings()
        settings.onlyWhilePluggedIn = true
        settings.lowBatteryCutoffEnabled = true
        let rig = KeepAwakeRig(settings: settings)
        rig.manager.start(.indefinite)
        rig.note(external: false, charge: 10, temp: 50)
        #expect(rig.manager.pause == .thermal)

        rig.note(external: false, charge: 10, temp: 30)
        #expect(rig.manager.pause == .unplugged)

        rig.update { $0.onlyWhilePluggedIn = false }
        #expect(rig.manager.pause == .lowBattery(below: 20))
    }

    @Test("Changing the preferred span during a manual session recomputes the deadline")
    func preferredSpanAppliesLive() {
        let rig = KeepAwakeRig()
        rig.manager.start(.indefinite)
        rig.clock.date = rig.clock.date.addingTimeInterval(15)
        rig.update { $0.preferredSpan = .minutes(15) }
        #expect(rig.manager.deadline == rig.clock.date.addingTimeInterval(15 * 60))
        #expect(rig.assertion.acquireCount == 1)
        #expect(rig.manager.origin == .manual)
    }

    @Test("Indefinite manual sessions restore; timed sessions and a suppressed plug do not")
    func persistenceAndShutdown() {
        let store = InMemoryKeepAwakeStore(settings: autoSettings())
        let first = KeepAwakeRig(store: store)
        first.manager.start(.indefinite)
        #expect(store.persisted.restoreManualIndefinite)
        first.manager.shutdown()
        #expect(!first.assertion.isHeld)
        #expect(store.persisted.restoreManualIndefinite)

        let restored = KeepAwakeRig(store: store)
        restored.manager.restoreOnLaunch()
        #expect(restored.manager.isEngaged)
        #expect(restored.manager.isHolding)
        #expect(restored.manager.deadline == nil)
        restored.manager.shutdown()

        let timed = KeepAwakeRig(store: store)
        timed.manager.start(.minutes(30))
        #expect(!store.persisted.restoreManualIndefinite)
        timed.manager.shutdown()
        let afterTimed = KeepAwakeRig(store: store)
        afterTimed.manager.restoreOnLaunch()
        #expect(!afterTimed.manager.isEngaged)

        let suppressed = KeepAwakeRig(store: store)
        suppressed.manager.restoreOnLaunch()
        suppressed.note(external: true)
        suppressed.manager.stop()
        #expect(store.persisted.autoSuppressed)
        suppressed.manager.shutdown()

        let nextLaunch = KeepAwakeRig(store: store)
        nextLaunch.manager.restoreOnLaunch()
        nextLaunch.note(external: true)
        #expect(!nextLaunch.manager.isEngaged)
        nextLaunch.note(external: false)
        nextLaunch.note(external: true)
        #expect(nextLaunch.manager.origin == .automatic)
    }

    @Test("Quit while suppressed, then unplugged before the next launch, allows the following plug-in")
    func suppressionClearsWhenLaunchFindsBattery() {
        let store = InMemoryKeepAwakeStore(
            settings: autoSettings(),
            persisted: KeepAwakePersisted(restoreManualIndefinite: false, autoSuppressed: true)
        )
        let rig = KeepAwakeRig(store: store)
        rig.manager.restoreOnLaunch()
        rig.note(external: false)
        #expect(!store.persisted.autoSuppressed)
        rig.note(external: true)
        #expect(rig.manager.origin == .automatic)
    }

    @Test("Span storage clamps to 1...1440 minutes")
    func spanStorage() {
        #expect(KeepAwakeSpan(storageValue: "m:0") == .minutes(1))
        #expect(KeepAwakeSpan(storageValue: "m:1441") == .minutes(1440))
        #expect(KeepAwakeSpan(storageValue: "nope") == .indefinite)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(KeepAwakeSpan.minutes(45).deadline(from: now) == now.addingTimeInterval(45 * 60))
    }

    @Test("Restore applies the launch sample before any assertion and leaves persisted flags")
    func restoreUsesInitialConditionsWithoutClobbering() {
        var settings = hotSettings()
        settings.onlyWhilePluggedIn = true
        settings.autoWhenPluggedIn = true
        let persisted = KeepAwakePersisted(restoreManualIndefinite: true, autoSuppressed: true)
        let store = InMemoryKeepAwakeStore(settings: settings, persisted: persisted)
        let rig = KeepAwakeRig(store: store)
        rig.manager.restoreOnLaunch(KeepAwakeConditions(
            isExternalConnected: false,
            chargePercent: 15,
            hasBattery: true,
            temperatureC: 48
        ))
        #expect(rig.manager.isEngaged)
        #expect(!rig.manager.isHolding)
        #expect(rig.manager.pause == .thermal)
        #expect(rig.assertion.acquireCount == 0)
        #expect(rig.assertion.releaseCount == 0)
        #expect(store.persisted == persisted)

        rig.note(external: false, charge: 15, temp: 30)
        #expect(rig.manager.pause == .unplugged)
        #expect(rig.assertion.acquireCount == 0)
        #expect(!store.persisted.autoSuppressed)
        #expect(store.persisted.restoreManualIndefinite)
    }

    @Test("A restricted restore does not acquire until a sample arrives")
    func restrictedRestoreWaitsForSample() {
        let store = InMemoryKeepAwakeStore(
            settings: hotSettings(),
            persisted: KeepAwakePersisted(restoreManualIndefinite: true, autoSuppressed: false)
        )
        let rig = KeepAwakeRig(store: store)
        rig.manager.restoreOnLaunch()
        #expect(rig.manager.isEngaged)
        #expect(!rig.manager.isHolding)
        #expect(rig.assertion.acquireCount == 0)
        #expect(store.persisted.restoreManualIndefinite)

        rig.note(temp: 30)
        #expect(rig.manager.isHolding)
        #expect(rig.assertion.acquireCount == 1)
        #expect(rig.manager.pause == nil)
    }

    @Test("The expiry timer arms once per deadline and rearms when the clock jumps")
    func expiryArmsOnceAndRearmsOnTimeShift() {
        let expiry = RecordingExpiry()
        let rig = KeepAwakeRig(expiry: expiry)
        rig.manager.start(.minutes(30))
        #expect(expiry.arms.count == 1)
        #expect(expiry.arms[0] == 1_800)
        #expect(expiry.disarms == 0)

        rig.note()
        rig.clock.date = rig.clock.date.addingTimeInterval(5)
        rig.note()
        #expect(expiry.arms.count == 1)
        #expect(expiry.disarms == 0)

        rig.manager.systemTimeChanged()
        #expect(expiry.disarms == 1)
        #expect(expiry.arms.count == 2)
        #expect(expiry.arms[1] == 1_795)

        rig.clock.date = rig.manager.deadline!.addingTimeInterval(1)
        expiry.fire?()
        #expect(!rig.manager.isEngaged)
        #expect(!rig.assertion.isHeld)
        #expect(rig.manager.deadline == nil)
    }

    @Test("Preview never starts engaged")
    func previewIsIdle() {
        let preview = KeepAwakeManager.preview()
        #expect(!preview.isEngaged)
        #expect(!preview.isHolding)
        #expect(preview.detail() == "Indefinitely")
    }
}

@MainActor
private final class TestClock {
    var date: Date
    init(_ date: Date) { self.date = date }
}

@MainActor
private final class HotBox {
    var value: Double
    init(_ value: Double) { self.value = value }
}

@MainActor
private final class FakeIdleDisplayAssertion: IdleDisplayAsserting {
    private(set) var isHeld = false
    private(set) var acquireCount = 0
    private(set) var releaseCount = 0
    var failAcquire = false
    var failRelease = false

    func acquire() throws {
        acquireCount += 1
        if failAcquire { throw KeepAwakeAssertionError(code: 1) }
        isHeld = true
    }

    func release() {
        releaseCount += 1
        if failRelease { return }
        isHeld = false
    }
}

@MainActor
private struct KeepAwakeRig {
    let clock: TestClock
    let assertion: FakeIdleDisplayAssertion
    let store: InMemoryKeepAwakeStore
    let hot: HotBox
    let manager: KeepAwakeManager

    init(
        settings: KeepAwakeSettings = .fresh,
        persisted: KeepAwakePersisted = .empty,
        store existingStore: InMemoryKeepAwakeStore? = nil,
        expiry: (any KeepAwakeExpiryScheduling)? = nil
    ) {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let assertion = FakeIdleDisplayAssertion()
        let store = existingStore ?? InMemoryKeepAwakeStore(settings: settings, persisted: persisted)
        let hot = HotBox(41)
        self.clock = clock
        self.assertion = assertion
        self.store = store
        self.hot = hot
        self.manager = KeepAwakeManager(
            assertion: assertion,
            store: store,
            timers: .manual,
            expiry: expiry,
            hotThreshold: { hot.value },
            now: { clock.date },
            installWakeHandler: false
        )
    }

    func note(external: Bool = true, charge: Int = 80, battery: Bool = true, temp: Double = 30) {
        manager.note(KeepAwakeConditions(
            isExternalConnected: external,
            chargePercent: charge,
            hasBattery: battery,
            temperatureC: temp
        ))
    }

    func update(_ change: (inout KeepAwakeSettings) -> Void) {
        var next = store.settings
        change(&next)
        store.settings = next
    }
}

private func hotSettings() -> KeepAwakeSettings {
    var settings = KeepAwakeSettings.fresh
    settings.thermalProtection = true
    return settings
}

private func autoSettings() -> KeepAwakeSettings {
    var settings = KeepAwakeSettings.fresh
    settings.autoWhenPluggedIn = true
    return settings
}

@MainActor
private final class RecordingExpiry: KeepAwakeExpiryScheduling {
    private(set) var arms: [TimeInterval] = []
    private(set) var disarms = 0
    var fire: (@MainActor () -> Void)?

    func arm(after delay: TimeInterval, fire: @escaping @MainActor () -> Void) {
        arms.append(delay)
        self.fire = fire
    }

    func disarm() {
        disarms += 1
        fire = nil
    }
}

private func batterySettings() -> KeepAwakeSettings {
    var settings = KeepAwakeSettings.fresh
    settings.lowBatteryCutoffEnabled = true
    settings.lowBatteryPercent = 20
    return settings
}
