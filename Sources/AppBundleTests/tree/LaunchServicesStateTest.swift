import AppKit
@testable import AppBundle
import Foundation
import Testing

struct LaunchServicesAppStateCacheTest {
    @Test func testInitialStateIsAliveVisibleAndUnnamed() {
        let cache = LaunchServicesAppStateCache()
        #expect(cache.state == LaunchServicesAppState(isTerminated: false, isHidden: false, localizedName: nil))
    }

    @Test func testUpdateStoresTheStateAndReportsChanges() {
        var cache = LaunchServicesAppStateCache()
        let state = LaunchServicesAppState(isTerminated: false, isHidden: true, localizedName: "Foo")
        let isFirstChange = cache.update(state)
        #expect(isFirstChange)
        #expect(cache.state == state)
        let isSecondChange = cache.update(state)
        #expect(!isSecondChange) // The same state is not a change
        #expect(cache.state == state)
    }

    @Test func testEveryPropertyIsAChange() {
        let base = LaunchServicesAppState(isTerminated: false, isHidden: false, localizedName: "Foo")
        var changes: [LaunchServicesAppState] = [base, base, base, base]
        changes[0].isTerminated = true
        changes[1].isHidden = true
        changes[2].localizedName = "Bar"
        changes[3].localizedName = nil
        for change in changes {
            var cache = LaunchServicesAppStateCache()
            cache.update(base)
            let isChange = cache.update(change)
            #expect(isChange)
            #expect(cache.state == change)
        }
    }

    @Test func testHiddenStateFollowsTheLastRead() {
        var cache = LaunchServicesAppStateCache()
        let isHideChange = cache.update(LaunchServicesAppState(isHidden: true))
        #expect(isHideChange)
        #expect(cache.state.isHidden)
        let isUnhideChange = cache.update(LaunchServicesAppState(isHidden: false))
        #expect(isUnhideChange)
        #expect(!cache.state.isHidden)
    }

    @Test func testTerminatedAppIsNeverResurrected() {
        var cache = LaunchServicesAppStateCache()
        let isTerminationChange = cache.update(LaunchServicesAppState(isTerminated: true, localizedName: "Foo"))
        #expect(isTerminationChange)
        let isResurrectionChange = cache.update(LaunchServicesAppState(isTerminated: false, localizedName: "Foo"))
        #expect(!isResurrectionChange)
        #expect(cache.state.isTerminated)
        // The other properties are still updated
        let isHiddenChange = cache.update(LaunchServicesAppState(isTerminated: false, isHidden: true, localizedName: "Foo"))
        #expect(isHiddenChange)
        #expect(cache.state == LaunchServicesAppState(isTerminated: true, isHidden: true, localizedName: "Foo"))
    }

    @Test func testCachedNameIsNotReadAgain() {
        var cache = LaunchServicesAppStateCache()
        cache.update(LaunchServicesAppState(localizedName: "Foo"))
        var reads = 0
        let name = cache.name { reads += 1; return "Bar" }
        #expect(name == "Foo")
        #expect(reads == 0)
    }

    @Test func testMissingNameIsReadOnEveryCallUntilItExists() {
        for missing in [nil, ""] as [String?] {
            var cache = LaunchServicesAppStateCache()
            cache.update(LaunchServicesAppState(localizedName: missing))
            var reads = 0
            let stillNil = cache.name { reads += 1; return nil }
            #expect(stillNil == nil)
            let stillEmpty = cache.name { reads += 1; return "" }
            #expect(stillEmpty?.isEmpty == true)
            #expect(reads == 2)
            let firstName = cache.name { reads += 1; return "Foo" }
            #expect(firstName == "Foo")
            #expect(reads == 3)
            #expect(cache.state.localizedName == "Foo")
            let cachedName = cache.name { reads += 1; return "Bar" }
            #expect(cachedName == "Foo")
            #expect(reads == 3)
        }
    }

    @Test func testNameReadIsVisibleToTheNextUpdateAsNoChange() {
        var cache = LaunchServicesAppStateCache()
        cache.update(LaunchServicesAppState(localizedName: nil))
        _ = cache.name { "Foo" }
        let isFooChange = cache.update(LaunchServicesAppState(localizedName: "Foo"))
        #expect(!isFooChange)
        let isBarChange = cache.update(LaunchServicesAppState(localizedName: "Bar"))
        #expect(isBarChange)
        let name = cache.name { "Baz" }
        #expect(name == "Bar")
    }
}

/// `readAll` of the tests counts the reads, and reports the change that the test has prepared
struct LaunchServicesReconcilePolicyTest {
    private let t0 = ContinuousClock.now
    private func ms(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

    private struct Apps {
        var reads = 0
        var isChangePending = false
        mutating func readAll() -> Bool {
            reads += 1
            defer { isChangePending = false }
            return isChangePending
        }
    }

    @Test func testFirstCachedReadIsARead() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        #expect(apps.reads == 1)
        #expect(!policy.isTrailingWorkPending)
    }

    @Test func testReadIsReusedForMaxAgeOnly() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(999)) { apps.readAll() }
        #expect(apps.reads == 1)
        #expect(policy.isTrailingWorkPending) // Somebody has to check the values that were reused
        policy.beforeCachedRead(now: ms(1000)) { apps.readAll() }
        #expect(apps.reads == 2)
        #expect(!policy.isTrailingWorkPending)
        policy.beforeCachedRead(now: ms(1999)) { apps.readAll() }
        #expect(apps.reads == 2)
        policy.beforeCachedRead(now: ms(2000)) { apps.readAll() }
        #expect(apps.reads == 3)
    }

    @Test func testInvalidationForcesTheNextRead() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.invalidate()
        policy.beforeCachedRead(now: ms(1)) { apps.readAll() }
        #expect(apps.reads == 2)
        policy.beforeCachedRead(now: ms(2)) { apps.readAll() }
        #expect(apps.reads == 2) // Only one read per invalidation
    }

    @Test func testTrailingTaskReadsWhenTheCacheExpiresAndSchedulesNoSessionWithoutChange() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(300)) { apps.readAll() }
        let sleep = policy.trailingStep(now: ms(300)) { apps.readAll() }
        #expect(sleep == .sleep(.milliseconds(700)))
        #expect(apps.reads == 1)
        let done = policy.trailingStep(now: ms(1000)) { apps.readAll() }
        #expect(done == .done)
        #expect(apps.reads == 2)
        #expect(!policy.isTrailingWorkPending)
        #expect(policy.correctionDeadline == nil)
    }

    @Test func testTrailingTaskSchedulesOneSessionForAChange() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(300)) { apps.readAll() }
        apps.isChangePending = true
        let schedule = policy.trailingStep(now: ms(1000)) { apps.readAll() }
        #expect(schedule == .scheduleRefreshSession)
        let done = policy.trailingStep(now: ms(1000)) { apps.readAll() }
        #expect(done == .done)
        #expect(apps.reads == 2)
        #expect(!policy.isTrailingWorkPending)
    }

    @Test func testTrailingTaskWithoutCachedReadDoesNothing() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        apps.isChangePending = true
        let done = policy.trailingStep(now: ms(5000)) { apps.readAll() }
        #expect(done == .done)
        #expect(apps.reads == 1) // No cached read => nobody is owed a read
    }

    /// The defect of the first version: a getter did the read that the trailing task was waiting for, and the
    /// change was lost (no refresh session)
    @Test func testChangeThatIsFoundByAGetterAfterACachedReadIsNotAbsorbed() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() } // Heavy session H0 reads all apps
        apps.isChangePending = true // An app is hidden. No notification
        policy.beforeCachedRead(now: ms(900)) { apps.readAll() } // Heavy session H1 uses the stale value
        #expect(apps.reads == 1)
        let sleep = policy.trailingStep(now: ms(900)) { apps.readAll() }
        #expect(sleep == .sleep(.milliseconds(100)))
        // A light session of focus-follows-mouse reads the app names before the trailing task wakes up
        policy.beforeCachedRead(now: ms(1001)) { apps.readAll() }
        #expect(apps.reads == 2)
        #expect(policy.isTrailingWorkPending)
        #expect(policy.correctionDeadline == ms(1001))
        let schedule = policy.trailingStep(now: ms(1002)) { apps.readAll() }
        #expect(schedule == .scheduleRefreshSession)
        let done = policy.trailingStep(now: ms(1002)) { apps.readAll() }
        #expect(done == .done)
        #expect(apps.reads == 2)
    }

    @Test func testChangeWithoutCachedReadNeedsNoCorrection() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        apps.isChangePending = true
        // Nobody used the old value after the read at t0. The reader gets the new value
        policy.beforeCachedRead(now: ms(1500)) { apps.readAll() }
        #expect(apps.reads == 2)
        #expect(policy.correctionDeadline == nil)
        #expect(!policy.isTrailingWorkPending)
        // The same after an invalidation
        apps.isChangePending = true
        policy.invalidate()
        policy.beforeCachedRead(now: ms(1600)) { apps.readAll() }
        #expect(apps.reads == 3)
        #expect(policy.correctionDeadline == nil)
    }

    /// NSWorkspace notification: the refresh session of the notification applies the change. No additional session
    @Test func testHeavySessionThatStartsAfterTheReadAndFinishesCancelsTheCorrection() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(200)) { apps.readAll() }
        apps.isChangePending = true
        policy.invalidate() // didHideApplicationNotification
        policy.heavySessionStarted(now: ms(310)) { apps.readAll() }
        #expect(apps.reads == 2)
        // The correction is due when the previous read expires
        #expect(policy.correctionDeadline == ms(1000))
        policy.beforeCachedRead(now: ms(320)) { apps.readAll() } // The session uses the new values
        let sleep = policy.trailingStep(now: ms(330)) { apps.readAll() }
        #expect(sleep == .sleep(.milliseconds(670)))
        policy.heavySessionFinished()
        #expect(policy.correctionDeadline == nil)
        // The trailing task only does the read that is owed for the cached read at 320ms
        let sleepAgain = policy.trailingStep(now: ms(1000)) { apps.readAll() }
        #expect(sleepAgain == .sleep(.milliseconds(310)))
        let done = policy.trailingStep(now: ms(1310)) { apps.readAll() }
        #expect(done == .done)
        #expect(apps.reads == 3)
    }

    @Test func testHeavySessionThatNeverFinishesDoesNotCancelTheCorrection() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(200)) { apps.readAll() }
        apps.isChangePending = true
        policy.invalidate()
        policy.heavySessionStarted(now: ms(310)) { apps.readAll() }
        // The session is cancelled by a light session of focus-follows-mouse. No heavySessionFinished
        let early = policy.trailingStep(now: ms(999)) { apps.readAll() }
        #expect(early == .sleep(.milliseconds(1)))
        let schedule = policy.trailingStep(now: ms(1000)) { apps.readAll() }
        #expect(schedule == .scheduleRefreshSession)
        let done = policy.trailingStep(now: ms(1000)) { apps.readAll() }
        #expect(done == .done)
    }

    @Test func testHeavySessionThatUsedTheStaleValueItselfDoesNotCancelTheCorrection() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.heavySessionStarted(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(10)) { apps.readAll() } // gc of dead apps uses the cached values
        apps.isChangePending = true
        policy.invalidate()
        policy.beforeCachedRead(now: ms(20)) { apps.readAll() } // normalizeLayoutReason of the same session
        #expect(apps.reads == 2)
        policy.heavySessionFinished()
        #expect(policy.correctionDeadline == ms(1000))
        // The next heavy session applies the change
        policy.heavySessionStarted(now: ms(30)) { apps.readAll() }
        #expect(policy.correctionDeadline == ms(1000))
        policy.heavySessionFinished()
        #expect(policy.correctionDeadline == nil)
        #expect(apps.reads == 2)
    }

    @Test func testFinishWithoutStartDoesNotCancelTheCorrection() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.heavySessionStarted(now: t0) { apps.readAll() } // This session is cancelled later
        policy.beforeCachedRead(now: ms(10)) { apps.readAll() }
        apps.isChangePending = true
        policy.invalidate()
        policy.beforeCachedRead(now: ms(20)) { apps.readAll() }
        policy.heavySessionFinished()
        policy.heavySessionFinished()
        #expect(policy.correctionDeadline == ms(1000))
    }

    /// The bound is strict: when the previous read is expired, the correction is not delayed, also if a heavy
    /// session is in flight
    @Test func testCorrectionIsDueAtOnceWhenThePreviousReadIsExpired() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(900)) { apps.readAll() }
        apps.isChangePending = true
        policy.heavySessionStarted(now: ms(1200)) { apps.readAll() }
        #expect(policy.correctionDeadline == ms(1200))
        let schedule = policy.trailingStep(now: ms(1200)) { apps.readAll() }
        #expect(schedule == .scheduleRefreshSession)
    }

    @Test func testSecondChangeKeepsTheEarlierDeadline() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        policy.beforeCachedRead(now: ms(100)) { apps.readAll() }
        apps.isChangePending = true
        policy.invalidate()
        policy.beforeCachedRead(now: ms(200)) { apps.readAll() } // deadline: 1000ms
        policy.beforeCachedRead(now: ms(300)) { apps.readAll() }
        apps.isChangePending = true
        policy.invalidate()
        policy.beforeCachedRead(now: ms(400)) { apps.readAll() } // Its own deadline would be 1200ms
        #expect(apps.reads == 3)
        #expect(policy.correctionDeadline == ms(1000))
        let schedule = policy.trailingStep(now: ms(1000)) { apps.readAll() }
        #expect(schedule == .scheduleRefreshSession)
        #expect(policy.correctionDeadline == nil)
    }

    @Test func testTrailingTaskNeverSleepsForZeroTime() {
        var policy = LaunchServicesReconcilePolicy(maxAge: .seconds(1))
        var apps = Apps()
        policy.beforeCachedRead(now: t0) { apps.readAll() }
        var now = t0
        var sessions = 0
        // Random-free model of the trailing task with a getter that keeps using the cache
        for _ in 0 ..< 200 {
            policy.beforeCachedRead(now: now) { apps.readAll() }
            apps.isChangePending = true
            switch policy.trailingStep(now: now, readAll: { apps.readAll() }) {
                case .sleep(let duration):
                    #expect(duration > .zero)
                    now += min(duration, .milliseconds(130))
                case .scheduleRefreshSession: sessions += 1
                case .done: now += .milliseconds(130)
            }
        }
        #expect(sessions > 0)
        #expect(sessions <= apps.reads)
    }
}

struct LaunchServicesNotificationsTest {
    @Test func testNotificationsThatInvalidateTheCachedState() {
        #expect(GlobalObserver.isLaunchServicesStateChangedBy(NSWorkspace.didLaunchApplicationNotification))
        #expect(GlobalObserver.isLaunchServicesStateChangedBy(NSWorkspace.didTerminateApplicationNotification))
        #expect(GlobalObserver.isLaunchServicesStateChangedBy(NSWorkspace.didHideApplicationNotification))
        #expect(GlobalObserver.isLaunchServicesStateChangedBy(NSWorkspace.didUnhideApplicationNotification))
        #expect(!GlobalObserver.isLaunchServicesStateChangedBy(NSWorkspace.didActivateApplicationNotification))
        #expect(!GlobalObserver.isLaunchServicesStateChangedBy(NSWorkspace.activeSpaceDidChangeNotification))
    }
}

/// The tests use real child processes without windows (/bin/sleep, /usr/bin/true)
@MainActor
struct ProcessExitWatcherTest {
    private func spawn(_ path: String, _ args: [String] = []) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = args
        try process.run()
        return process
    }

    private func waitForExitEvent(_ watcher: ProcessExitWatcher, _ timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !watcher.hasExited && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        return watcher.hasExited
    }

    @Test func testAliveProcessHasNotExited() async throws {
        let process = try spawn("/bin/sleep", ["60"])
        defer { process.terminate() }
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        #expect(try await !waitForExitEvent(watcher, .milliseconds(200)))
        watcher.cancel()
    }

    @Test func testExitOfTheProcessIsReported() async throws {
        let process = try spawn("/bin/sleep", ["60"])
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        #expect(!watcher.hasExited)
        kill(process.processIdentifier, SIGKILL)
        #expect(try await waitForExitEvent(watcher, .seconds(10)))
        watcher.cancel() // Cancellation after the event is safe
        #expect(watcher.hasExited)
    }

    @Test func testProcessThatIsAlreadyDeadIsReported() async throws {
        let process = try spawn("/usr/bin/true")
        process.waitUntilExit()
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        #expect(try await waitForExitEvent(watcher, .seconds(10)))
    }

    /// A process source for these pids is a crash. `NSRunningApplication.processIdentifier` can be -1
    @Test func testInvalidPidIsNotWatched() async throws {
        for pid in [0, -1, pid_t.min] as [pid_t] {
            let watcher = ProcessExitWatcher(pid: pid)
            #expect(try await !waitForExitEvent(watcher, .milliseconds(50)))
            watcher.cancel()
            watcher.cancel()
            #expect(!watcher.hasExited)
        }
    }

    @Test func testCancelledWatcherReportsNothing() async throws {
        let process = try spawn("/bin/sleep", ["60"])
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        watcher.cancel()
        watcher.cancel()
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        #expect(try await !waitForExitEvent(watcher, .milliseconds(300)))
    }
}
