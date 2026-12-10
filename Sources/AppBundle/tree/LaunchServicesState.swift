import AppKit
import Common

/// The time-varying properties of `NSRunningApplication` that are read in every refresh session
struct LaunchServicesAppState: Equatable {
    var isTerminated: Bool = false
    var isHidden: Bool = false
    var localizedName: String? = nil
}

/// Pure bookkeeping of the last ``LaunchServicesAppState`` that was read for one app
struct LaunchServicesAppStateCache {
    private(set) var state = LaunchServicesAppState()

    /// - Returns: true if the new state differs from the cached state
    @discardableResult
    mutating func update(_ new: LaunchServicesAppState) -> Bool {
        var new = new
        // A terminated app never runs again. Don't let a later read resurrect it
        new.isTerminated = new.isTerminated || state.isTerminated
        let isChanged = new != state
        state = new
        return isChanged
    }

    /// The cached name. An app without a name (nil or empty. Mostly, an app in the middle of its launch) is asked
    /// for its name on every call, until it has one
    mutating func name(readNow: () -> String?) -> String? {
        if let name = state.localizedName, !name.isEmpty { return name }
        state.localizedName = readNow()
        return state.localizedName
    }
}

/// Exact signal of the process death that doesn't need LaunchServices: a kernel process event (kqueue EVFILT_PROC,
/// NOTE_EXIT) delivered on the main queue. It works for every process, also for the apps that post no NSWorkspace
/// notifications.
///
/// - If the process is already dead when the watcher is created, the event is delivered at once (measured)
/// - `hasExited == true` always means that the process that owned the pid when the app was registered is dead:
///   either the watcher was attached to that process, or that process had died before (and the pid was reused)
/// - `hasExited == false` doesn't prove that the process is alive (the event is delivered asynchronously, in the pid
///   reuse case it never comes, and there is no event for an invalid pid). ``LaunchServicesStateReconcile`` bounds
///   those cases in time
@MainActor final class ProcessExitWatcher {
    /// nil for an invalid pid
    private let source: (any DispatchSourceProcess)?
    private(set) var hasExited = false

    init(pid: pid_t) {
        // `NSRunningApplication.processIdentifier` is -1 for an app without a process. A process source for such
        // pid is a crash (measured: pid 0 aborts in dispatch_source_create, a negative pid traps in the conversion
        // to an unsigned integer). The cached `isTerminated` covers such app
        guard pid > 0 else {
            source = nil
            return
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        self.source = source
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.hasExited = true
                self?.source?.cancel() // The event is one-shot
            }
        }
        source.resume()
    }

    /// The handler is not called after the cancellation. It's safe to cancel more than once
    func cancel() { source?.cancel() }
}

/// Pure bookkeeping of ``LaunchServicesStateReconcile``: when to read the state of all apps again, and when a
/// refresh session is owed because somebody used a cached value that turned out to be stale.
///
/// Definitions:
/// - "read": one pass that reads the state of all apps from LaunchServices and stores it in the caches
/// - "cached read": somebody used the cached values without a read (the last read is younger than `maxAge`)
/// - "heavy session": `runHeavyCompleteRefreshSession`. It is the only user of `isTerminated` and `isHidden`, and
///   it also publishes the app names. It applies everything that was read before its first cached read
///
/// A correction (one refresh session) is owed if a read finds a change, and there were cached reads since the
/// previous read: one of them may have used the old value when it was already wrong. Whoever does that read (a
/// getter in any session, or the trailing task), the change is never absorbed silently.
/// The correction is not needed any more if a heavy session that started after that read gets to its end.
/// Otherwise, the correction is due at the moment when the previous read expires (`maxAge` after it). All the
/// cached reads of the stale value happened after the previous read, so the correction is scheduled at most `maxAge`
/// after any of them.
struct LaunchServicesReconcilePolicy {
    private var scan: RescanPolicy
    private var lastRead: ContinuousClock.Instant? = nil
    /// non-nil if the correction is owed
    private(set) var correctionDeadline: ContinuousClock.Instant? = nil
    /// true if a heavy session has started, and no read has found a stale use since then
    private var isHeavySessionApplyingAllChanges = false

    init(maxAge: Duration) { scan = RescanPolicy(maxScanAge: maxAge) }

    /// The next cached read becomes a read
    mutating func invalidate() { scan.invalidate() }

    /// true if the trailing task has something to wait for
    var isTrailingWorkPending: Bool { scan.isScanOwed || correctionDeadline != nil }

    /// Call it before every use of a cached value.
    /// - Parameter readAll: reads the state of all apps. Returns true if the state of any app changed
    mutating func beforeCachedRead(now: ContinuousClock.Instant, readAll: () -> Bool) {
        if scan.isScanNeeded(now: now) {
            read(now: now, readAll: readAll)
        } else {
            scan.scanSkipped()
        }
    }

    /// Call it when a heavy session is about to use the cached values for the first time
    mutating func heavySessionStarted(now: ContinuousClock.Instant, readAll: () -> Bool) {
        beforeCachedRead(now: now, readAll: readAll)
        // From now on, the session uses only the values that are in the caches right now, or newer values
        isHeavySessionApplyingAllChanges = true
    }

    /// Call it when a heavy session has used the cached values for the last time.
    /// Precondition: the same session called ``heavySessionStarted(now:readAll:)`` before
    mutating func heavySessionFinished() {
        if isHeavySessionApplyingAllChanges { correctionDeadline = nil }
        isHeavySessionApplyingAllChanges = false
    }

    enum TrailingStep: Equatable {
        /// Call ``trailingStep(now:readAll:)`` again after the sleep
        case sleep(Duration)
        /// Schedule a refresh session, and call ``trailingStep(now:readAll:)`` again
        case scheduleRefreshSession
        /// Nothing is pending. The trailing task can end
        case done
    }

    /// One step of the trailing task. The task must run while ``isTrailingWorkPending`` is true
    mutating func trailingStep(now: ContinuousClock.Instant, readAll: () -> Bool) -> TrailingStep {
        // isScanOwed: there was a cached read after the last read. The trailing task does the read that nobody
        // else did
        if scan.isScanOwed && scan.isScanNeeded(now: now) {
            read(now: now, readAll: readAll)
        }
        if let deadline = correctionDeadline, now >= deadline {
            correctionDeadline = nil
            return .scheduleRefreshSession
        }
        var wakeUpIn: [Duration] = []
        if let correctionDeadline { wakeUpIn.append(correctionDeadline - now) }
        if scan.isScanOwed { wakeUpIn.append(scan.timeUntilScanIsNeeded(now: now)) }
        return wakeUpIn.min().map { .sleep($0) } ?? .done
    }

    private mutating func read(now: ContinuousClock.Instant, readAll: () -> Bool) {
        let wasCachedReadSinceLastRead = scan.isScanOwed
        let expiryOfPrevRead = lastRead.map { $0 + scan.maxScanAge }
        let token = scan.scanStarted()
        let isChanged = readAll()
        // The read has no suspension points
        scan.scanFinished(token, isComplete: true, now: now)
        lastRead = now
        if isChanged && wasCachedReadSinceLastRead {
            // The previous read is expired => the correction is due now.
            // The previous read is invalidated (NSWorkspace notification) => the refresh session of the notification
            // normally applies the change before the deadline, and no additional session runs
            let deadline = max(now, expiryOfPrevRead ?? now)
            correctionDeadline = min(correctionDeadline ?? deadline, deadline)
            // The heavy session in flight (if any) may have used the stale value
            isHeavySessionApplyingAllChanges = false
        }
    }
}

/// Keeps the cached ``LaunchServicesAppState`` of every registered `MacApp` fresh.
///
/// Performance: the first read of `isTerminated`, `isHidden` or `localizedName` of a `NSRunningApplication` in a
/// main run loop turn is a synchronous XPC round trip to launchservicesd (~0.25ms per app on Apple M2; the three
/// properties together cost one round trip). Every refresh session used to read `isTerminated` of every registered
/// app twice (in two run loop turns), `isHidden` of every app that has windows, and `localizedName` of every app
/// that has windows (the tray menu). Refresh sessions come in bursts.
///
/// Now, one read of the three properties of every registered app is reused for `maxAge`.
///
/// BEHAVIOUR CHANGE AND ITS BOUND. A cached value can be older than the value that the old code would have read:
/// - At most by `maxAge`. Every read of a cached value (``ensureFresh()``) re-reads all apps if the last read is
///   older than `maxAge`
/// - Not at all after NSWorkspace launch, terminate, hide and unhide notifications: they invalidate the cache
///   (GlobalObserver), so the refresh session of the notification reads the values from LaunchServices, as before
/// - Not at all for the process death: ``ProcessExitWatcher`` reports it without LaunchServices. The cached
///   `isTerminated` only covers what the watcher can miss
/// - If a cached value was used, and nothing else happens: a trailing task re-reads all apps at the moment the
///   cache expires. If nothing changed, no refresh session runs
/// - If any re-read (by the trailing task, or by a getter in any session) finds a change after a cached value was
///   used, a correction is owed: one refresh session, scheduled at most `maxAge` after the use of the stale value
///   (``LaunchServicesReconcilePolicy``). The correction is dropped only if a heavy refresh session that started
///   after the re-read has got to its end meanwhile (it has applied the change already; it is the normal case after
///   NSWorkspace notifications). So no session keeps a stale result until an event that may never come.
///   Like every refresh session (AX notifications, ``RunningAppsScan``), the correction session cancels and
///   replaces a refresh session in flight, and it has no optimistic pre-layout. If it is cancelled itself by a
///   light session of focus-follows-mouse, it is not repeated (the same is true for every refresh session)
///
/// KVO on `NSRunningApplication` is deliberately not used. See ``RunningAppsScan``
@MainActor enum LaunchServicesStateReconcile {
    static let maxAge: Duration = .seconds(1)
    private static var policy = LaunchServicesReconcilePolicy(maxAge: maxAge)
    private static var trailingTask: Task<(), Never>? = nil

    /// The next ``ensureFresh()`` reads the state of all apps from LaunchServices
    static func invalidate() { policy.invalidate() }

    /// Call it before every read of a cached value. It has no suspension points
    static func ensureFresh() {
        policy.beforeCachedRead(now: .now, readAll: readAllApps)
        startTrailingTaskIfNeeded()
    }

    /// Call it at the start of the gc of dead apps in a heavy refresh session (before its first read of a cached
    /// value). It has no suspension points
    static func heavySessionStarted() {
        policy.heavySessionStarted(now: .now, readAll: readAllApps)
        startTrailingTaskIfNeeded()
    }

    /// Call it in the same heavy refresh session after its last read of a cached value (normalizeLayoutReason)
    static func heavySessionFinished() { policy.heavySessionFinished() }

    /// - Returns: true if the state of any app changed
    private static func readAllApps() -> Bool {
        var isChanged = false
        for app in MacApp.allAppsMap.values where app.readLaunchServicesState() {
            isChanged = true
        }
        return isChanged
    }

    private static func startTrailingTaskIfNeeded() {
        if trailingTask != nil || !policy.isTrailingWorkPending { return }
        trailingTask = Task.startUnstructured { @MainActor in
            loop: while true {
                switch policy.trailingStep(now: .now, readAll: readAllApps) {
                    case .sleep(let duration):
                        // Task.sleep fails only on cancellation, and nobody cancels this task
                        try? await Task.sleep(for: duration)
                    case .scheduleRefreshSession:
                        scheduleCancellableCompleteRefreshSession(.globalObserver("launchServicesStateReconcile"))
                    case .done:
                        break loop
                }
            }
            // No suspension points since `.done`: whoever makes new work pending starts a new task
            trailingTask = nil
        }
    }
}
