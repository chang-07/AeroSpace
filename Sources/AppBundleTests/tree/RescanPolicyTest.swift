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
}
