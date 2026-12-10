@testable import AppBundle
import Testing

struct RescanPolicyTest {
    private let t0 = ContinuousClock.now

    @Test func testFirstScanIsAlwaysNeeded() {
        let policy = RescanPolicy(maxScanAge: .seconds(1))
        #expect(policy.isScanNeeded(now: t0))
    }

    @Test func testCompleteScanIsReused() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        #expect(!policy.isScanNeeded(now: t0))
        #expect(!policy.isScanNeeded(now: t0 + .milliseconds(999)))
    }

    @Test func testScanExpires() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        #expect(policy.isScanNeeded(now: t0 + .seconds(1)))
        #expect(policy.isScanNeeded(now: t0 + .seconds(60)))
    }

    @Test func testInvalidation() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        policy.invalidate()
        #expect(policy.isScanNeeded(now: t0))

        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        #expect(!policy.isScanNeeded(now: t0))
    }

    @Test func testIncompleteScanIsRepeated() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        policy.scanFinished(policy.scanStarted(), isComplete: false, now: t0 + .milliseconds(100))
        #expect(policy.isScanNeeded(now: t0 + .milliseconds(100)))
    }

    @Test func testInvalidationInTheMiddleOfTheScanIsNotLost() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        let token = policy.scanStarted()
        policy.invalidate() // E.g. an app was launched while the scan was suspended
        policy.scanFinished(token, isComplete: true, now: t0)
        #expect(policy.isScanNeeded(now: t0))
    }

    @Test func testSkippedScanIsOwedUntilTheNextScan() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        #expect(!policy.isScanOwed)
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        #expect(!policy.isScanOwed)
        policy.scanSkipped()
        #expect(policy.isScanOwed)
        policy.scanFinished(policy.scanStarted(), isComplete: false, now: t0)
        #expect(!policy.isScanOwed)
    }

    @Test func testTimeUntilScanIsNeeded() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        #expect(policy.timeUntilScanIsNeeded(now: t0) == .zero)
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        #expect(policy.timeUntilScanIsNeeded(now: t0) == .seconds(1))
        #expect(policy.timeUntilScanIsNeeded(now: t0 + .milliseconds(400)) == .milliseconds(600))
        #expect(policy.timeUntilScanIsNeeded(now: t0 + .seconds(2)) == .zero)
        policy.invalidate()
        #expect(policy.timeUntilScanIsNeeded(now: t0 + .milliseconds(400)) == .zero)
    }

    // The trailing scan of RunningAppsScan: a scan was skipped, and the reused scan expired
    @Test func testTrailingScanThatFindsNothingPaysTheDebt() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        policy.scanSkipped()
        #expect(policy.isScanOwed)
        #expect(!policy.isScanNeeded(now: t0 + .milliseconds(999))) // The trailing scan must wait
        #expect(policy.timeUntilScanIsNeeded(now: t0 + .milliseconds(999)) == .milliseconds(1))

        let expiry = t0 + .seconds(1)
        #expect(policy.isScanNeeded(now: expiry))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: expiry)
        #expect(!policy.isScanOwed)
        #expect(!policy.isScanNeeded(now: expiry))
        #expect(policy.timeUntilScanIsNeeded(now: expiry) == policy.maxScanAge)
        // The trailing scan is reused for maxScanAge, and not longer
        #expect(!policy.isScanNeeded(now: expiry + .milliseconds(999)))
        #expect(policy.isScanNeeded(now: expiry + .seconds(1)))

        // The next skipped scan is owed again
        policy.scanSkipped()
        #expect(policy.isScanOwed)
    }

    @Test func testTrailingScanAfterInvalidation() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        policy.scanSkipped()
        policy.invalidate() // E.g. an app was terminated
        let now = t0 + .milliseconds(100)
        #expect(policy.isScanOwed)
        #expect(policy.isScanNeeded(now: now))
        #expect(policy.timeUntilScanIsNeeded(now: now) == .zero)

        policy.scanFinished(policy.scanStarted(), isComplete: true, now: now)
        #expect(!policy.isScanOwed)
        #expect(!policy.isScanNeeded(now: now))
        #expect(policy.timeUntilScanIsNeeded(now: now) == policy.maxScanAge)
    }

    @Test func testInvalidationInTheMiddleOfTheTrailingScanIsNotLost() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        policy.scanSkipped()
        let expiry = t0 + .seconds(1)
        let token = policy.scanStarted()
        policy.invalidate()
        policy.scanFinished(token, isComplete: true, now: expiry)
        #expect(policy.isScanNeeded(now: expiry))
        #expect(policy.timeUntilScanIsNeeded(now: expiry) == .zero)
    }

    // A refresh session was suspended in its scan, the trailing scan found nothing, and then the session finishes its
    // scan with its older token and its older time
    @Test func testOlderScanThatFinishesAfterTheTrailingScanIsOnlyMoreConservative() {
        let expiry = t0 + .seconds(1)
        let sessionNow = expiry - .milliseconds(300)

        var policy = RescanPolicy(maxScanAge: .seconds(1))
        let sessionToken = policy.scanStarted()
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: expiry) // Trailing scan
        policy.scanFinished(sessionToken, isComplete: true, now: sessionNow)
        #expect(policy.isScanNeeded(now: sessionNow + .seconds(1))) // Not expiry + 1s
        #expect(policy.timeUntilScanIsNeeded(now: expiry) == .milliseconds(700))

        policy = RescanPolicy(maxScanAge: .seconds(1))
        let incompleteSessionToken = policy.scanStarted()
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: expiry)
        policy.scanFinished(incompleteSessionToken, isComplete: false, now: sessionNow)
        #expect(policy.isScanNeeded(now: expiry))

        policy = RescanPolicy(maxScanAge: .seconds(1))
        let staleSessionToken = policy.scanStarted()
        policy.invalidate()
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: expiry)
        policy.scanFinished(staleSessionToken, isComplete: true, now: sessionNow)
        #expect(policy.isScanNeeded(now: expiry))
    }

    // The trailing scan of RunningAppsScan must tell "the reused scan expired" from "the reused scan was invalidated".
    // It asks isScanNeeded for the last moment at which it saw a valid scan
    @Test func testExpiredScanIsToldFromInvalidatedScan() {
        var policy = RescanPolicy(maxScanAge: .seconds(1))
        policy.scanFinished(policy.scanStarted(), isComplete: true, now: t0)
        policy.scanSkipped()
        let lastValid = t0 + .milliseconds(100)
        #expect(!policy.isScanNeeded(now: lastValid))
        let expiry = t0 + .seconds(1)

        // Only expired
        #expect(policy.isScanNeeded(now: expiry))
        #expect(!policy.isScanNeeded(now: lastValid))

        // A newer complete scan and a new skipped scan in the meantime: still only expired
        var renewed = policy
        renewed.scanFinished(renewed.scanStarted(), isComplete: true, now: t0 + .milliseconds(500))
        renewed.scanSkipped()
        #expect(renewed.isScanNeeded(now: t0 + .milliseconds(1500)))
        #expect(!renewed.isScanNeeded(now: lastValid))

        // Invalidated (before or after the expiry)
        var invalidated = policy
        invalidated.invalidate()
        #expect(invalidated.isScanNeeded(now: expiry))
        #expect(invalidated.isScanNeeded(now: lastValid))

        // A scan that started before the invalidation and finished after it doesn't hide the invalidation
        var stale = policy
        let token = stale.scanStarted()
        stale.invalidate()
        stale.scanFinished(token, isComplete: true, now: t0 + .milliseconds(900))
        stale.scanSkipped()
        #expect(stale.isScanNeeded(now: lastValid))

        // An incomplete scan
        var incomplete = policy
        incomplete.scanFinished(incomplete.scanStarted(), isComplete: false, now: t0 + .milliseconds(900))
        #expect(incomplete.isScanNeeded(now: lastValid))
    }

    // Must be the same condition as in the loop body of RunningAppsScan.registerNewRegularAppsIfNeeded
    @Test func testIsRegistrationNeededTruthTable() {
        for isRegular in [false, true] {
            for isRegistered in [false, true] {
                for isNeverRegistered in [false, true] {
                    let actual = RunningAppsScan.isRegistrationNeeded(
                        isRegular: isRegular,
                        isRegistered: isRegistered,
                        isNeverRegistered: isNeverRegistered,
                    )
                    #expect(actual == (isRegular && !isRegistered && !isNeverRegistered))
                }
            }
        }
        #expect(RunningAppsScan.isRegistrationNeeded(isRegular: true, isRegistered: false, isNeverRegistered: false))
    }

    @Test func testIsRegistrationNeededIsLazy() {
        var log: [String] = []
        func record(_ name: String, _ value: Bool) -> Bool {
            log.append(name)
            return value
        }
        // Not regular: nothing else is read
        _ = RunningAppsScan.isRegistrationNeeded(
            isRegular: false,
            isRegistered: record("isRegistered", false),
            isNeverRegistered: record("isNeverRegistered", false),
        )
        #expect(log == [])
        // Registered: isNeverRegistered (bundleIdentifier) is not read
        _ = RunningAppsScan.isRegistrationNeeded(
            isRegular: true,
            isRegistered: record("isRegistered", true),
            isNeverRegistered: record("isNeverRegistered", false),
        )
        #expect(log == ["isRegistered"])
        log = []
        _ = RunningAppsScan.isRegistrationNeeded(
            isRegular: true,
            isRegistered: record("isRegistered", false),
            isNeverRegistered: record("isNeverRegistered", true),
        )
        #expect(log == ["isRegistered", "isNeverRegistered"])
    }
}
