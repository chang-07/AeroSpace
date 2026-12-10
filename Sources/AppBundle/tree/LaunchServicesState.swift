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
/// - `hasExited == false` doesn't prove that the process is alive (the event is delivered asynchronously, and in
///   the pid reuse case it never comes). ``LaunchServicesStateReconcile`` bounds that case in time
@MainActor final class ProcessExitWatcher {
    private let source: any DispatchSourceProcess
    private(set) var hasExited = false

    init(pid: pid_t) {
        source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.hasExited = true
                self?.source.cancel() // The event is one-shot
            }
        }
        source.resume()
    }

    /// The handler is not called after the cancellation. It's safe to cancel more than once
    func cancel() { source.cancel() }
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
/// - If a stale value was used, and nothing else happens: a trailing reconcile re-reads all apps at the moment
///   the cache expires. If any value changed, it schedules a refresh session. So the model is corrected at most
///   `maxAge` after the stale read, without waiting for an event that may never come. If nothing changed, no
///   refresh session runs
///
/// KVO on `NSRunningApplication` is deliberately not used. See ``RunningAppsScan``
@MainActor enum LaunchServicesStateReconcile {
    static let maxAge: Duration = .seconds(1)
    private static var policy = RescanPolicy(maxScanAge: maxAge)
    private static var trailingReconcile: Task<(), Never>? = nil

    /// The next ``ensureFresh()`` reads the state of all apps from LaunchServices
    static func invalidate() { policy.invalidate() }

    /// Call it before every read of a cached value. It has no suspension points
    static func ensureFresh() {
        let now = ContinuousClock.now
        if policy.isScanNeeded(now: now) {
            readAllApps(now: now)
        } else {
            policy.scanSkipped()
            scheduleTrailingReconcileIfNeeded()
        }
    }

    /// - Returns: true if the state of any app changed
    @discardableResult
    private static func readAllApps(now: ContinuousClock.Instant) -> Bool {
        let token = policy.scanStarted()
        var isChanged = false
        for app in MacApp.allAppsMap.values where app.readLaunchServicesState() {
            isChanged = true
        }
        // No suspension points since `token`
        policy.scanFinished(token, isComplete: true, now: now)
        return isChanged
    }

    private static func scheduleTrailingReconcileIfNeeded() {
        if trailingReconcile != nil { return }
        trailingReconcile = Task.startUnstructured { @MainActor in
            // isScanOwed: a cached value was used after the last read of all apps
            while policy.isScanOwed {
                let now = ContinuousClock.now
                if policy.isScanNeeded(now: now) {
                    if readAllApps(now: now) {
                        scheduleCancellableCompleteRefreshSession(.globalObserver("launchServicesStateReconcile"))
                    }
                    break
                }
                // Task.sleep fails only on cancellation, and nobody cancels this task
                try? await Task.sleep(for: policy.timeUntilScanIsNeeded(now: now))
            }
            trailingReconcile = nil
        }
    }
}
