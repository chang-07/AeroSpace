import AppKit
import Common

/// Pure bookkeeping that decides if the expensive scan of all running apps can be skipped.
///
/// The scan is skipped only if a complete scan was done less than `maxScanAge` ago, and nothing has invalidated it
/// since then.
struct RescanPolicy {
    private var generation: UInt64 = 0
    private var validGeneration: UInt64? = nil
    private var lastCompleteScan: ContinuousClock.Instant? = nil
    /// true if a scan was skipped after the last complete scan. Somebody has to do the skipped scan later
    private(set) var isScanOwed: Bool = false
    /// The maximum time for which the changes that don't invalidate the scan explicitly stay undetected
    let maxScanAge: Duration

    init(maxScanAge: Duration) { self.maxScanAge = maxScanAge }

    mutating func invalidate() { generation &+= 1 }

    func isScanNeeded(now: ContinuousClock.Instant) -> Bool {
        guard let lastCompleteScan, validGeneration == generation else { return true }
        return now - lastCompleteScan >= maxScanAge
    }

    /// Call it when the scan is skipped because ``isScanNeeded(now:)`` returned false
    mutating func scanSkipped() { isScanOwed = true }

    /// Time until ``isScanNeeded(now:)`` starts to return true on its own
    func timeUntilScanIsNeeded(now: ContinuousClock.Instant) -> Duration {
        guard let lastCompleteScan, !isScanNeeded(now: now) else { return .zero }
        return maxScanAge - (now - lastCompleteScan)
    }

    /// Call it before the scan starts. Pass the result to ``scanFinished(_:isComplete:now:)``
    func scanStarted() -> ScanToken { ScanToken(generation: generation) }

    /// - Parameter isComplete: false if the scan must be repeated (e.g. an app wasn't ready to be registered)
    mutating func scanFinished(_ token: ScanToken, isComplete: Bool, now: ContinuousClock.Instant) {
        // If invalidation happened in the middle of the scan (the scan has suspension points) then
        // token.generation != generation and the next isScanNeeded returns true
        validGeneration = isComplete ? token.generation : nil
        lastCompleteScan = isComplete ? now : nil
        isScanOwed = false
    }

    struct ScanToken {
        fileprivate let generation: UInt64
    }
}

/// Registers newly appeared regular apps.
///
/// Performance: the scan requires `activationPolicy` of every running app. `NSWorkspace.runningApplications` returns
/// fresh `NSRunningApplication` instances on every call, and the first access to a property of every fresh instance
/// is a synchronous XPC round trip to launchservicesd (~0.25ms per app on Apple M2, ~100 apps on a typical machine
/// => more than 20ms of blocked main thread). The scan used to run in every refresh session, and refresh sessions
/// come in bursts (every key binding, every CLI request, every AX notification).
///
/// Now, the result of a complete scan is reused for `maxScanAge`, unless an app is launched or terminated meanwhile
/// (NSWorkspace notifications, see GlobalObserver).
///
/// The only change that a reused scan can miss is a not yet registered app that changes its activation policy to
/// regular without being launched, focused or terminated. Such change is picked up at most `maxScanAge` later: if a
/// scan was skipped, a trailing scan is scheduled for the moment when the reused scan expires. (Before, such change
/// was picked up by the next refresh session, whenever it happened to come.)
///
/// The trailing step is only a scan, it is not a refresh session: it reads the running apps and registers nothing.
/// A refresh session is scheduled only if the trailing scan finds an app that waits for registration (the session
/// then repeats the scan and registers the app), or if the server is disabled (the session does nothing then).
/// If the trailing scan finds nothing, it is recorded as a complete scan, and no refresh session runs.
/// The trailing scan replaces only a scan that is needed because the reused scan expired. If the reused scan was
/// invalidated (an app was launched or terminated), a refresh session is scheduled and does the scan.
///
/// KVO on `NSRunningApplication.activationPolicy` is deliberately not used. Releasing the observed instances races
/// with LaunchServices notifications that are already scheduled for them (EXC_BAD_ACCESS in AppKit
/// `runningApplicationNotificationCallback` was observed under CPU pressure).
@MainActor enum RunningAppsScan {
    private static var policy = RescanPolicy(maxScanAge: .milliseconds(500))
    private static var trailingRescan: Task<(), Never>? = nil

    static func invalidate() { policy.invalidate() }

    static func registerNewRegularAppsIfNeeded() async throws {
        let now = ContinuousClock.now
        if !policy.isScanNeeded(now: now) {
            policy.scanSkipped()
            scheduleTrailingRescanIfNeeded()
            return
        }

        let token = policy.scanStarted()
        var isComplete = true
        for nsApp in NSWorkspace.shared.runningApplications {
            try checkCancellation(.cancellable)
            if nsApp.activationPolicy == .regular {
                if try await MacApp.getOrRegister(nsApp) == nil && !MacApp.isNeverRegistered(nsApp) {
                    isComplete = false // Retry in the next refresh session
                }
            }
        }
        policy.scanFinished(token, isComplete: isComplete, now: now)
    }

    private static func scheduleTrailingRescanIfNeeded() {
        if trailingRescan != nil { return }
        trailingRescan = Task.startUnstructured { @MainActor in
            // The last moment at which this task saw that the reused scan is valid
            var lastValid: ContinuousClock.Instant? = nil
            while policy.isScanOwed {
                let now = ContinuousClock.now
                if policy.isScanNeeded(now: now) {
                    // true if the only reason for the scan is the age of the reused scan. After an invalidation
                    // (an app was launched or terminated) the scan belongs to a refresh session, as before
                    let isOnlyExpired = lastValid.map { !policy.isScanNeeded(now: $0) } ?? false
                    let token = policy.scanStarted()
                    if !TrayMenuModel.shared.isEnabled || !isOnlyExpired || isRegistrationPending() {
                        // The refresh session repeats the scan and registers the apps
                        scheduleCancellableCompleteRefreshSession(.globalObserver("runningAppsRescan"))
                    } else {
                        // The scan of a refresh session would have nothing to do. No suspension points since `token`
                        policy.scanFinished(token, isComplete: true, now: now)
                    }
                    break
                }
                lastValid = now
                // Task.sleep fails only on cancellation, and nobody cancels this task
                try? await Task.sleep(for: policy.timeUntilScanIsNeeded(now: now))
            }
            trailingRescan = nil
        }
    }

    /// true if ``registerNewRegularAppsIfNeeded()`` would try to register an app right now.
    /// Read-only: it doesn't register apps, and it has no suspension points
    private static func isRegistrationPending() -> Bool {
        for nsApp in NSWorkspace.shared.runningApplications {
            // Don't compare NSRunningApplication instances (==, isEqual). It's a remote call
            let isPending = isRegistrationNeeded(
                isRegular: nsApp.activationPolicy == .regular,
                isRegistered: MacApp.allAppsMap[nsApp.processIdentifier] != nil,
                isNeverRegistered: MacApp.isNeverRegistered(nsApp),
            )
            if isPending { return true }
        }
        return false
    }

    /// The condition under which the loop body of ``registerNewRegularAppsIfNeeded()`` has an effect for an app:
    /// `MacApp.getOrRegister` neither returns an already registered app, nor refuses the app by design.
    ///
    /// The order of evaluation matters for performance: `isNeverRegistered` (bundleIdentifier) is evaluated only for
    /// regular apps that are not registered
    nonisolated static func isRegistrationNeeded(
        isRegular: Bool,
        isRegistered: @autoclosure () -> Bool,
        isNeverRegistered: @autoclosure () -> Bool,
    ) -> Bool {
        isRegular && !isRegistered() && !isNeverRegistered()
    }
}
