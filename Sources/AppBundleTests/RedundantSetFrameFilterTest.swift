@testable import AppBundle
import CoreGraphics
import Testing

/// The injected clock starts at the beginning of an epoch
private let start = ReassertEpoch.origin + RedundantSetFrameFilter.reassertInterval * 1000
private let settleTime = RedundantSetFrameFilter.settleTime
private let reassertInterval = RedundantSetFrameFilter.reassertInterval
private let grace = TrailingReassert.grace
private func ms(_ value: Int) -> Duration { .milliseconds(value) }
/// E.g. Terminal.app rounds its size to the size of the character cell
private func roundToCell(_ size: CGSize) -> CGSize {
    CGSize(width: (size.width / 7).rounded(.down) * 7, height: (size.height / 17).rounded(.down) * 17)
}

/// Mimics an app window on the other side of AX. Counts AX requests the way MacApp.setAxFrame issues them
private final class FakeAxWindow {
    var topLeft = Point(x: 500, y: 500)
    var size = CGSize(width: 300, height: 200)
    /// How the app reacts to "set size" request
    var constrainSize: (CGSize) -> CGSize = { $0 }
    /// How the app reacts to "set position" request
    var constrainTopLeft: (Point) -> Point = { $0 }
    var ignoresWrites = false
    /// "set" requests return an error
    var failsWrites = false
    var failsReads = false
    /// The job is cancelled after the first "set" request
    var cancelsWrites = false
    /// How long the app processes the read
    var readDuration: Duration = .zero
    /// `false` mimics disabled AeroSpace
    var mayTrustAnswer = true

    var filter = RedundantSetFrameFilter()
    /// The injected clock. Time doesn't advance on its own
    var elapsed: Duration = .zero
    var reads = 0
    var writes = 0
    var axRequests = 0
    var writeTimes: [Duration] = []
    /// What MacApp.setAxFrame reports to SettledFramesReassert
    var reports: [ReassertEpoch] = []

    func setAxFrame(_ requestedTopLeft: Point?, _ requestedSize: CGSize?) {
        let decision = filter.decide(
            topLeft: requestedTopLeft,
            size: requestedSize,
            mayTrustAnswer: mayTrustAnswer,
            now: { start + self.elapsed },
        ) { readTopLeft, readSize in
            reads += 1
            axRequests += 1
            elapsed += readDuration
            return failsReads ? (nil, nil) : (readTopLeft ? topLeft : nil, readSize ? size : nil)
        }
        switch decision {
            case .write: break
            case .skip(let reassertAfter):
                if let reassertAfter { reports.append(reassertAfter) }
                return
        }
        writes += 1
        writeTimes.append(elapsed)
        axRequests += 1 // disableAnimations
        if let requestedSize {
            axRequests += 1
            if !ignoresWrites { size = constrainSize(requestedSize) }
            if cancelsWrites { return }
        }
        if let requestedTopLeft {
            axRequests += 1
            if !ignoresWrites { topLeft = constrainTopLeft(requestedTopLeft) }
            if cancelsWrites { return }
        }
        if let requestedSize, requestedTopLeft != nil {
            axRequests += 1
            if !ignoresWrites { size = constrainSize(requestedSize) }
        }
        filter.writeFinished(delivered: !failsWrites)
    }

    /// One layout pass at the current time. Then the clock advances
    func pass(_ requestedTopLeft: Point?, _ requestedSize: CGSize?, then interval: Duration = ms(200)) {
        setAxFrame(requestedTopLeft, requestedSize)
        elapsed += interval
    }

    func passes(_ count: Int, every interval: Duration = ms(200), _ requestedTopLeft: Point?, _ requestedSize: CGSize?) {
        for _ in 0 ..< count { pass(requestedTopLeft, requestedSize, then: interval) }
    }
}

/// Mimics the main actor side: layout passes over all windows that are driven by events, and the trailing refresh
/// session of SettledFramesReassert
private final class FakeLayout {
    let windows: [FakeAxWindow]
    let topLeft: Point?
    let size: CGSize?
    var schedule = TrailingReassert()
    var now: Duration = .zero
    var trailingSessions: [Duration] = []
    var passTimes: [Duration] = []
    var beforePass: (Duration) -> () = { _ in }

    init(_ windows: [FakeAxWindow], _ topLeft: Point?, _ size: CGSize?) {
        self.windows = windows
        self.topLeft = topLeft
        self.size = size
    }

    /// A layout pass that is caused by an event
    func pass(at time: Duration) {
        idle(until: time)
        layoutPass(at: time)
    }

    func passes(_ times: [Duration]) { times.forEach(pass(at:)) }

    /// Nothing happens until `time` (exclusive), except for the trailing refresh sessions
    func idle(until time: Duration) {
        while let deadline = schedule.deadline, deadline < start + time {
            if trailingSessions.count >= 1000 { // Don't let a broken schedule hang the tests
                Issue.record("The trailing sessions never end")
                break
            }
            let isDueTooEarly = schedule.takeDueSession(now: deadline - ms(1))
            let isDue = schedule.takeDueSession(now: deadline)
            #expect((isDueTooEarly, isDue) == (false, true))
            trailingSessions.append(deadline - start)
            layoutPass(at: deadline - start)
        }
        now = time
    }

    private func layoutPass(at time: Duration) {
        #expect(time >= now)
        now = time
        passTimes.append(time)
        beforePass(time)
        for window in windows {
            window.elapsed = time
            window.setAxFrame(topLeft, size)
            window.reports.forEach { schedule.writeWasSkipped(in: $0) }
            window.reports = []
        }
    }
}

private struct Lcg {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
}

struct RedundantSetFrameFilterTest {
    private let point = Point(x: 0, y: 30)
    private let size = CGSize(width: 720, height: 869)

    @Test func unchangedFrameIsNotWrittenAgain() {
        let window = FakeAxWindow()
        window.setAxFrame(point, size)
        #expect((window.reads, window.writes, window.axRequests) == (0, 1, 4))
        for _ in 0 ..< 100 { window.setAxFrame(point, size) }
        #expect((window.reads, window.writes, window.axRequests) == (100, 1, 104)) // It was 404 without the filter
        #expect((window.topLeft, window.size) == (point, size))
        #expect(window.reports.isEmpty)
    }

    @Test func hiddenWindowIsNotMovedAgain() {
        let window = FakeAxWindow()
        for _ in 0 ..< 101 { window.setAxFrame(point, nil) }
        #expect((window.reads, window.writes, window.axRequests) == (100, 1, 102)) // It was 202 without the filter
        #expect(window.topLeft == point)
    }

    @Test func sizeOnlyRequest() {
        let window = FakeAxWindow()
        let topLeft = window.topLeft
        for _ in 0 ..< 3 { window.setAxFrame(nil, size) }
        #expect((window.reads, window.writes) == (2, 1))
        #expect((window.topLeft, window.size) == (topLeft, size))
    }

    @Test func emptyRequestIsNeverRedundant() {
        let window = FakeAxWindow()
        for _ in 0 ..< 3 { window.setAxFrame(nil, nil) }
        #expect((window.reads, window.writes) == (0, 3))
    }

    @Test func newRequestIsWrittenWithoutReading() {
        let window = FakeAxWindow()
        for i in 0 ..< 50 { // E.g. resize with mouse
            window.setAxFrame(point, CGSize(width: 100 + CGFloat(i), height: 100))
        }
        #expect((window.reads, window.writes, window.axRequests) == (0, 50, 200))
        window.setAxFrame(point, nil) // Different set of attributes is a different request
        #expect((window.reads, window.writes) == (0, 51))
        window.setAxFrame(nil, CGSize(width: 149, height: 100))
        #expect((window.reads, window.writes) == (0, 52))
    }

    @Test func frameChangedBehindOurBackIsReasserted() {
        let window = FakeAxWindow()
        for _ in 0 ..< 3 { window.setAxFrame(point, size) }
        #expect(window.writes == 1)

        window.topLeft = Point(x: 100, y: 100) // The user or the app moves the window
        window.setAxFrame(point, size)
        #expect(window.writes == 2)
        #expect((window.topLeft, window.size) == (point, size))

        // One more write is the back off for the windows that never conform
        for _ in 0 ..< 10 { window.setAxFrame(point, size) }
        #expect(window.writes == 3)

        window.size = CGSize(width: 720, height: 868) // The user or the app resizes the window
        window.setAxFrame(point, size)
        #expect(window.writes == 4)
        #expect((window.topLeft, window.size) == (point, size))
    }

    /// The same as the previous test, but with a real clock: the window that obeys is not written for settleTime
    @Test func movedWindowThatObeysIsWrittenTwice() {
        let window = FakeAxWindow()
        window.passes(20, point, size)
        #expect((window.reads, window.writes) == (19, 1))
        window.topLeft = Point(x: 100, y: 100)
        window.passes(20, point, size)
        #expect((window.reads, window.writes) == (38, 3)) // The same numbers as before the answer was remembered
        window.topLeft = Point(x: 100, y: 100) // The back off starts from scratch
        window.passes(20, point, size)
        #expect((window.reads, window.writes) == (57, 5))
        #expect(window.reports.isEmpty)
    }

    @Test func positionOnlyRequestIgnoresSize() {
        let window = FakeAxWindow()
        for _ in 0 ..< 3 { window.setAxFrame(point, nil) }
        window.size = CGSize(width: 1, height: 1)
        window.setAxFrame(point, nil)
        #expect(window.writes == 1)
        window.topLeft.x += 1
        window.setAxFrame(point, nil)
        #expect(window.writes == 2)
        #expect(window.topLeft == point)
    }

    /// The clock doesn't advance: nothing is trusted within settleTime. Exactly like it was without the filter
    @Test func ignoredRequestIsRepeatedOnEveryPassWithinSettleTime() {
        let window = FakeAxWindow()
        window.ignoresWrites = true
        for i in 1 ... 200 {
            window.setAxFrame(point, size)
            #expect(window.writes == i)
        }
        window.ignoresWrites = false
        window.setAxFrame(point, size)
        #expect((window.topLeft, window.size) == (point, size))
    }

    @Test func failedReadIsNotRedundant() {
        let window = FakeAxWindow()
        window.setAxFrame(point, size)
        window.failsReads = true
        for i in 2 ... 200 {
            window.setAxFrame(point, size)
            #expect(window.writes == i)
        }
    }

    @Test func noTolerance() {
        let window = FakeAxWindow()
        window.setAxFrame(point, size)
        window.size.width += 0.5
        window.setAxFrame(point, size)
        #expect(window.writes == 2)
        #expect(window.size == size)
    }

    // MARK: - Windows that answer the request with a different frame

    /// One layout pass per 200ms for 20 seconds (a status bar that polls)
    @Test func roundingWindowIsNotWrittenAgain() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        let rounded = roundToCell(size)
        #expect(rounded != size)
        window.passes(101, point, size)
        // Without the filter:               0 reads, 101 writes, 404 AX requests (303 of them are "set")
        // Before the answer was remembered: 6 reads, 101 writes, 410 AX requests (303 of them are "set")
        #expect((window.reads, window.writes, window.axRequests) == (97, 16, 161)) // 48 of them are "set"
        // Every pass of the first second, then the first pass of every epoch
        #expect(window.writeTimes == [0, 200, 400, 600, 800, 1000, 2000, 4000, 6000, 8000, 10000, 12000, 14000, 16000, 18000, 20000].map(ms))
        #expect((window.topLeft, window.size) == (point, rounded)) // Position matches, size doesn't
        // One report per epoch that has a skipped write
        #expect(window.reports == (0 ..< 10).map { ReassertEpoch(at: start + reassertInterval * $0) })
    }

    /// E.g. a window of an invisible workspace that the app doesn't allow to move to the corner
    @Test func positionOnlyRequestWithDifferentAnswer() {
        let window = FakeAxWindow()
        window.constrainTopLeft = { Point(x: $0.x, y: min($0.y, 800)) }
        let corner = Point(x: 1439, y: 899)
        window.passes(101, corner, nil)
        // Without the filter:               0 reads, 101 writes, 202 AX requests
        // Before the answer was remembered: 6 reads, 101 writes, 208 AX requests
        #expect((window.reads, window.writes, window.axRequests) == (97, 16, 129))
        #expect(window.topLeft == Point(x: 1439, y: 800))
        window.size = CGSize(width: 1, height: 1) // Size is not a part of the request
        window.pass(corner, nil)
        #expect(window.writes == 16)
    }

    @Test func answerMayDifferInPositionAndSize() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.constrainTopLeft = { Point(x: $0.x + 3, y: $0.y) }
        window.passes(10, point, size)
        #expect(window.writes == 6)
        #expect((window.topLeft, window.size) == (Point(x: 3, y: 30), roundToCell(size)))
    }

    /// Within settleTime the window is written in every pass, however many passes there are.
    /// And it's read exactly when it was read before the answer was remembered
    @Test func answerIsNotTrustedBeforeSettleTime() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(1001, every: ms(1), point, size) // 0 ... 1000ms. The first read is at 1ms
        #expect((window.reads, window.writes) == (9, 1001)) // Passes number 1, 3, 7, 15, ..., 511
        window.passes(3, every: ms(1), point, size)
        #expect((window.reads, window.writes) == (12, 1001))
    }

    /// 10 passes in 0.5 sec with the same request (e.g. a burst of events): not a single extra AX request
    @Test func burstWithinSettleTimeCostsTheSameAsBefore() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(10, every: ms(50), point, size)
        #expect((window.reads, window.writes, window.axRequests) == (3, 10, 43)) // Reads: passes number 1, 3, 7
    }

    @Test func disabledAeroSpaceDoesNotTrustAnswers() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.mayTrustAnswer = false
        window.passes(101, point, size)
        #expect((window.reads, window.writes, window.axRequests) == (6, 101, 410)) // As before the answer was remembered
        #expect(window.reports.isEmpty)
        window.mayTrustAnswer = true // The answer was observed all this time, and the last write is at 20 sec
        window.elapsed = .seconds(21)
        window.passes(2, point, size)
        #expect(window.writes == 101)
        #expect(window.reports.count == 1)

        window.mayTrustAnswer = false
        window.constrainSize = { $0 }
        window.passes(10, point, size)
        #expect(window.writes == 103) // The window that has the requested frame is skipped as always
    }

    // MARK: - The bound of the behaviour change

    @Test func epochs() {
        let epoch = ReassertEpoch(at: start)
        #expect(ReassertEpoch(at: start + reassertInterval - .nanoseconds(1)) == epoch)
        #expect(ReassertEpoch(at: start + reassertInterval) > epoch)
        #expect(ReassertEpoch(at: start - .nanoseconds(1)) < epoch)
        #expect(epoch.end == start + reassertInterval)
        #expect(ReassertEpoch(at: epoch.end).end == start + reassertInterval * 2)
        // Before the origin
        #expect(ReassertEpoch(at: ReassertEpoch.origin - .nanoseconds(1)).end == ReassertEpoch.origin)
        #expect(ReassertEpoch(at: ReassertEpoch.origin - reassertInterval).end == ReassertEpoch.origin)
        #expect(ReassertEpoch(at: ReassertEpoch.origin).end == ReassertEpoch.origin + reassertInterval)
    }

    @Test func trailingReassertSchedule() {
        var schedule = TrailingReassert()
        #expect(schedule.deadline == nil)
        let isDue1 = schedule.takeDueSession(now: start + .seconds(3600))
        #expect(!isDue1)
        let epoch = ReassertEpoch(at: start + ms(1900))
        let nextEpoch = ReassertEpoch(at: start + ms(2000))
        schedule.writeWasSkipped(in: epoch)
        #expect(schedule.deadline == start + reassertInterval + grace)
        schedule.writeWasSkipped(in: nextEpoch) // A later pass moves the session
        #expect(schedule.deadline == start + reassertInterval * 2 + grace)
        schedule.writeWasSkipped(in: epoch) // A late report doesn't move it back
        #expect(schedule.deadline == start + reassertInterval * 2 + grace)
        let isDue2 = schedule.takeDueSession(now: start + reassertInterval * 2 + grace - .nanoseconds(1))
        #expect(!isDue2)
        #expect(schedule.deadline != nil)
        let isDue3 = schedule.takeDueSession(now: start + reassertInterval * 2 + grace)
        #expect(isDue3)
        #expect(schedule.deadline == nil) // One session
        let isDue4 = schedule.takeDueSession(now: start + .seconds(3600))
        #expect(!isDue4)
    }

    /// A window that ignores the request looks the same as a window that rounds it. It must be retried
    @Test(arguments: [50, 200, 300, 700, 1999, 2000, 2001, 5000])
    func ignoredRequestIsRetriedInEveryEpoch(passIntervalMs: Int) {
        let interval = ms(passIntervalMs)
        let window = FakeAxWindow()
        let original = (window.topLeft, window.size)
        window.ignoresWrites = true
        var skipped: [Duration] = []
        for _ in 0 ..< 200 {
            let writes = window.writes
            let time = window.elapsed
            window.pass(point, size, then: interval)
            if window.writes == writes { skipped.append(time) }
        }
        #expect((window.topLeft, window.size) == original)
        if interval >= reassertInterval { #expect(skipped.isEmpty) } // Every pass writes. Like without the filter
        if interval <= settleTime { #expect(skipped.count > 50) }
        // A pass is skipped only if an earlier pass of the same epoch wrote
        for time in skipped {
            let lastWrite = window.writeTimes.last { $0 < time }!
            #expect(ReassertEpoch(at: start + lastWrite) == ReassertEpoch(at: start + time))
        }
        for (prev, next) in zip(window.writeTimes, window.writeTimes.dropFirst()) {
            #expect(next - prev < reassertInterval + interval)
        }

        // The app starts to obey right after a pass. The worst moment
        window.ignoresWrites = false
        let obeysSince = window.elapsed - interval
        var obeyed = obeysSince
        for _ in 0 ..< 200 where (window.topLeft, window.size) != (point, size) {
            obeyed = window.elapsed
            window.pass(point, size, then: interval)
        }
        #expect((window.topLeft, window.size) == (point, size))
        #expect(obeyed - obeysSince < reassertInterval + interval)

        // And then it's a regular window that has the requested frame
        let writes = window.writes
        window.passes(100, every: interval, point, size)
        #expect(window.writes == writes)
    }

    @Test func reassertIsDrivenByTimeNotByPassCount() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(10, point, size) // 0 ... 1.8 sec. The last write is at 1 sec
        #expect(window.writes == 6)
        window.elapsed = reassertInterval - ms(1)
        window.pass(point, size, then: ms(1))
        #expect(window.writes == 6)
        window.pass(point, size, then: .seconds(3600)) // The first pass of the next epoch
        #expect(window.writes == 7)
        window.pass(point, size, then: .zero) // The first pass after a long idle writes
        #expect(window.writes == 8)
        window.passes(1000, every: .zero, point, size)
        #expect(window.writes == 8)
        #expect(window.reports.count == 2) // Not a report per skipped pass
    }

    /// The scenario of the review. The last pass of a burst is skipped, and nothing else happens
    @Test func skippedPassIsFollowedByTrailingSession() {
        let window = FakeAxWindow()
        window.ignoresWrites = true
        let layout = FakeLayout([window], point, size)
        layout.passes([0, 20, 40].map(ms)) // The app is busy, and it ignores the requests of this burst
        #expect(window.writes == 3)
        window.ignoresWrites = false
        layout.pass(at: ms(1200)) // Before the answer was remembered, this pass fixed the frame
        #expect(window.writes == 3)
        #expect(layout.schedule.deadline == start + reassertInterval + grace)
        layout.idle(until: .seconds(3600))
        #expect(layout.trailingSessions == [reassertInterval + grace])
        #expect(window.writeTimes.last == reassertInterval + grace)
        #expect((window.topLeft, window.size) == (point, size))
        #expect(layout.schedule.deadline == nil) // Idle again
    }

    /// The scenario of the review. After an idle period only the first pass of a burst writes
    @Test func burstAfterIdleIsFollowedByTrailingSession() {
        let window = FakeAxWindow()
        window.ignoresWrites = true
        let layout = FakeLayout([window], point, size)
        layout.passes(stride(from: 0, through: 3000, by: 200).map(ms))
        #expect(window.writeTimes == [0, 200, 400, 600, 800, 1000, 2000].map(ms))
        #expect(layout.trailingSessions.isEmpty) // The passes of the next epoch came in time
        layout.idle(until: .seconds(63))
        #expect(layout.trailingSessions == [ms(4500)])
        #expect(window.writeTimes.last == ms(4500))

        layout.pass(at: .seconds(63)) // The first pass after the idle period writes. The app ignores it
        #expect(window.writeTimes.last == .seconds(63))
        window.ignoresWrites = false
        layout.passes([ms(63050), ms(63100)])
        #expect(window.writeTimes.last == .seconds(63)) // Both are skipped. Before, the pass at 63.05 fixed the frame
        #expect(window.size != size)
        layout.idle(until: .seconds(3600))
        #expect(layout.trailingSessions == [ms(4500), ms(64500)])
        #expect((window.topLeft, window.size) == (point, size))
        #expect(layout.schedule.deadline == nil)
    }

    /// Passes that keep coming move the trailing session. It runs once, when the passes stop
    @Test func pacedPassesNeedNoTrailingSessionUntilTheyStop() {
        let rounding = FakeAxWindow()
        rounding.constrainSize = roundToCell
        let exact = FakeAxWindow()
        let layout = FakeLayout([rounding, exact], point, size)
        layout.passes(stride(from: 0, through: 19800, by: 200).map(ms))
        #expect(layout.trailingSessions.isEmpty)
        #expect(rounding.writes == 15)
        layout.idle(until: .seconds(3600))
        #expect(layout.trailingSessions == [ms(20500)])
        #expect(rounding.writes == 16)
        #expect(exact.writes == 1)
        #expect(layout.schedule.deadline == nil)
    }

    @Test func noTrailingSessionWithoutSkippedAnswer() {
        let rounding = FakeAxWindow()
        rounding.constrainSize = roundToCell
        let exact = FakeAxWindow()
        let layout = FakeLayout([rounding, exact], point, size)
        // Every pass is the first pass of its epoch: the rounding window is written like before the answer was remembered
        layout.passes(stride(from: 0, through: 60000, by: 2000).map(ms))
        #expect((rounding.writes, exact.writes) == (31, 1))
        #expect(layout.schedule.deadline == nil)

        // Windows that have the requested frame never need the session
        let other = FakeLayout([FakeAxWindow(), FakeAxWindow()], point, size)
        other.passes(stride(from: 0, through: 20000, by: 50).map(ms))
        #expect(other.schedule.deadline == nil)
    }

    /// The price of the bound. Bursts of passes (50ms apart) that are separated by idle periods, a settled window that
    /// rounds the size. AX requests per burst before the answer was remembered: 4 per pass (3 of them are "set")
    @Test(arguments: [1, 2, 3, 10])
    func costOfIsolatedBursts(passesInBurst: Int) {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        let layout = FakeLayout([window], point, size)
        layout.passes(stride(from: 0, through: 1800, by: 200).map(ms))
        layout.idle(until: .seconds(10))
        #expect((window.reads, window.writes, layout.trailingSessions.count) == (7, 7, 1))
        for burst in 1 ... 3 {
            layout.passes((0 ..< passesInBurst).map { .seconds(10 * burst) + ms(50 * $0) })
        }
        layout.idle(until: .seconds(3600))
        // The first pass of a burst writes. The other passes only read. If there are other passes, one trailing
        // refresh session follows, and it writes once more
        let trailing = passesInBurst > 1 ? 1 : 0
        #expect(window.reads - 7 == 3 * (passesInBurst + trailing)) // 1 pass: 1 read. 2: 3. 3: 4. 10: 11
        #expect(window.writes - 7 == 3 * (1 + trailing)) // 1 pass: 1 write (3 "set"). More passes: 2 writes (6 "set")
        #expect(layout.trailingSessions.count - 1 == 3 * trailing)
        #expect(layout.schedule.deadline == nil)
    }

    /// Windows that were written at different moments must not keep one another (and the main thread) awake
    @Test func trailingSessionDoesNotCauseAnotherSession() {
        let windows = (0 ..< 5).map { _ in FakeAxWindow() }
        windows.forEach { $0.constrainSize = roundToCell }
        let layout = FakeLayout(windows, point, size)
        // Different answers at different moments
        layout.beforePass = { time in
            for (i, window) in windows.enumerated() where time == ms(3000 + 700 * i) {
                window.size = CGSize(width: 7 * CGFloat(i + 1), height: 17) // The app resizes the window
            }
        }
        layout.passes(stride(from: 0, through: 9900, by: 100).map(ms))
        #expect(layout.trailingSessions.isEmpty)
        layout.idle(until: .seconds(3600))
        #expect(layout.trailingSessions == [ms(10500)])
        for window in windows {
            #expect(window.writeTimes.last == ms(10500))
            #expect(window.size == roundToCell(size))
        }
        #expect(layout.schedule.deadline == nil)
    }

    /// The trailing session is not the first pass of its epoch. Then one more session follows, and no more
    @Test func trailingSessionAfterRegularPassOfTheSameEpoch() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        let layout = FakeLayout([window], point, size)
        layout.passes(stride(from: 0, through: 1800, by: 200).map(ms))
        layout.pass(at: ms(2100)) // It writes, and reports nothing. The session of the previous epoch is still due
        #expect(window.writeTimes.last == ms(2100))
        layout.idle(until: .seconds(3600))
        #expect(layout.trailingSessions == [ms(2500), ms(4500)])
        #expect(window.writeTimes.last == ms(4500))
        #expect(layout.schedule.deadline == nil)
    }

    /// Random passes, and an app that ignores the requests until a random moment.
    /// Before the answer was remembered, the frame was fixed by the first pass after that moment
    @Test func ignoredRequestIsRetriedWithBoundedDelayWhateverThePasses() {
        var random = Lcg(state: 42)
        var late = 0
        for _ in 0 ..< 500 {
            let window = FakeAxWindow()
            window.ignoresWrites = true
            let layout = FakeLayout([window], point, size)
            var eventPasses: [Duration] = []
            var time = 0
            for _ in 0 ..< 1 + random.next(40) {
                eventPasses.append(ms(time))
                time += [1 + random.next(50), 50 + random.next(450), 500 + random.next(3000)][random.next(3)]
            }
            let obeysSince = ms(random.next(time + 1000))
            var fixedAt: Duration? = nil
            layout.beforePass = { window.ignoresWrites = $0 < obeysSince }
            for pass in eventPasses {
                layout.pass(at: pass)
                if fixedAt == nil && window.size == size { fixedAt = window.writeTimes.last }
            }
            layout.idle(until: .seconds(3600))
            if fixedAt == nil && window.size == size { fixedAt = window.writeTimes.last }

            #expect(layout.schedule.deadline == nil)
            #expect(layout.trailingSessions.count { $0 > eventPasses.last! } <= 2)
            guard let fixedBefore = eventPasses.first(where: { $0 >= obeysSince }) else { continue }
            guard let fixedAt else {
                Issue.record("The frame was never fixed. Passes: \(eventPasses), obeys since: \(obeysSince)")
                continue
            }
            // A trailing session can fix the frame even before the first regular pass
            #expect(fixedAt - fixedBefore <= reassertInterval + grace)
            if fixedAt > fixedBefore { late += 1 }
        }
        #expect(late > 50) // The test does test the behaviour change
    }

    // MARK: - Everything else is written on every pass, as before

    @Test func movedOrResizedWindowWithAnswerIsWrittenInTheSamePass() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        let rounded = roundToCell(size)
        window.passes(10, point, size)
        #expect(window.writes == 6)

        window.topLeft = Point(x: 100, y: 100) // The user or the app moves the window
        window.pass(point, size)
        #expect(window.writes == 7)
        #expect((window.topLeft, window.size) == (point, rounded))

        // The answer has to be proven again: every pass writes for settleTime since the first read that follows
        // the write (2.4 sec)
        window.passes(6, point, size)
        #expect(window.writes == 13)
        window.passes(3, point, size)
        #expect(window.writes == 13)

        window.size = CGSize(width: rounded.width, height: rounded.height - 17) // The user or the app resizes the window
        window.pass(point, size)
        #expect(window.writes == 14)
        #expect((window.topLeft, window.size) == (point, rounded))
    }

    /// Animation, or an app that applies the request step by step: every read returns another frame
    @Test func windowWithChangingFrameIsWrittenOnEveryPass() {
        let window = FakeAxWindow()
        window.ignoresWrites = true
        for i in 1 ... 1024 {
            window.topLeft.x += 1
            window.pass(point, size, then: ms(50))
            #expect(window.writes == i)
        }
        // Before the answer was remembered: 10 reads (passes number 2, 4, 8, 16, ..., 1024).
        // Now: plus at most one read per settleTime
        #expect(window.reads >= 10)
        #expect(window.reads <= 10 + Int(window.elapsed / settleTime))
        #expect(window.reports.isEmpty)
    }

    /// A frame that comes back between the reads is not the same as a frame that stays. But the reads are as sparse
    /// as they were before the answer was remembered, until the answer is trusted. The worst case: two reads that
    /// are settleTime apart see the same frame, one pass is skipped, and the next pass reads another frame and writes
    @Test func alternatingFrameIsNeverSkippedTwiceInRow() {
        let window = FakeAxWindow()
        window.ignoresWrites = true
        var skippedInRow = 0
        for i in 1 ... 300 {
            window.topLeft.x = i % 2 == 0 ? 500 : 501
            let writes = window.writes
            window.pass(point, size, then: ms(100))
            skippedInRow = window.writes == writes ? skippedInRow + 1 : 0
            #expect(skippedInRow <= 1)
        }
        #expect(window.writes >= 270)
    }

    @Test func windowThatObeysLaterIsRegularWindow() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(10, point, size) // 0 ... 1.8 sec
        #expect(window.writes == 6)
        window.constrainSize = { $0 }
        window.passes(2, point, size) // The first pass of the next epoch
        #expect(window.writes == 7)
        #expect(window.size == size)

        // The answer is forgotten. The same rounded frame is an unknown frame now, even right after the reassert
        window.size = roundToCell(size)
        window.pass(point, size)
        #expect(window.writes == 8)
        #expect(window.size == size)

        window.passes(100, point, size)
        #expect(window.writes == 9) // The back off. Then no periodic writes for the windows that have the requested frame
    }

    @Test func newRequestForgetsTheAnswer() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(10, point, size)
        #expect((window.reads, window.writes) == (6, 6))

        let otherSize = CGSize(width: 715, height: 869) // Rounded to the same frame
        #expect(roundToCell(otherSize) == roundToCell(size))
        window.pass(point, otherSize)
        #expect((window.reads, window.writes) == (6, 7)) // Written without reading
        window.pass(point, size)
        #expect((window.reads, window.writes) == (6, 8)) // The old request is a new request too

        // And the answer has to be proven from scratch
        window.passes(5, point, size) // 2.4 ... 3.2 sec
        #expect(window.writes == 13)
        window.passes(3, point, size)
        #expect(window.writes == 13)
    }

    @Test func failedReadForgetsTheAnswer() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(10, point, size)
        #expect((window.reads, window.writes) == (6, 6))
        window.failsReads = true
        for i in 1 ... 100 {
            window.pass(point, size)
            #expect(window.writes == 6 + i)
        }
        #expect(window.reads == 6 + 6) // The reads back off: passes number 1, 3, 7, 15, 31, 63. The same as before
        window.failsReads = false
        window.passes(26, point, size) // The rest of the back off
        #expect((window.reads, window.writes) == (12, 132))
        // And the answer has to be proven from scratch: a read, settleTime of writes, a read
        window.passes(5, point, size)
        #expect((window.reads, window.writes) == (13, 137))
        window.passes(3, point, size)
        #expect((window.reads, window.writes) == (16, 137))
    }

    /// The job was cancelled in the middle of the write. The window didn't receive the whole request
    @Test func cancelledWriteProvesNothing() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.cancelsWrites = true
        for i in 1 ... 200 {
            window.pass(point, size)
            #expect(window.writes == i)
        }
        #expect(window.size == roundToCell(size)) // The frame was stable all the time
        #expect(window.reads == 7) // Passes number 2, 4, 8, ..., 128. The same as before the answer was remembered
    }

    @Test func cancelledWriteStartsSettleTimeAgain() {
        let window = FakeAxWindow()
        window.topLeft = point // A cancelled write doesn't set the position. Keep the frame stable from the start
        window.constrainSize = roundToCell
        window.cancelsWrites = true
        window.passes(3, point, size) // 0 ... 0.4 sec
        window.cancelsWrites = false
        window.passes(5, point, size) // 0.6 ... 1.4 sec. settleTime starts at 0.6 sec
        #expect(window.writes == 8)
        window.passes(2, point, size)
        #expect(window.writes == 8)

        #expect(window.elapsed == reassertInterval)
        window.cancelsWrites = true
        window.pass(point, size) // Cancelled reassert
        #expect(window.writes == 9)
        window.cancelsWrites = false
        window.passes(5, point, size) // 2.2 ... 3.0 sec. settleTime starts at 2.2 sec
        #expect(window.writes == 14)
        window.passes(3, point, size)
        #expect(window.writes == 14)
    }

    /// The trust comes back settleTime after the last cancelled write, however many writes were cancelled
    @Test(arguments: [1, 10, 40, 500])
    func manyCancelledWritesDoNotDelayTheTrust(cancelledWrites: Int) {
        let window = FakeAxWindow()
        window.topLeft = point
        window.constrainSize = roundToCell
        window.passes(10, point, size)
        #expect(window.writes == 6)
        window.cancelsWrites = true
        window.passes(cancelledWrites, point, size)
        // The first of these passes can be skipped, and the next one can be the first pass of an epoch
        #expect(window.writes >= 6 + cancelledWrites - 1)
        window.cancelsWrites = false
        let writes = window.writes
        window.passes(100, point, size)
        // settleTime of writes (6 passes), and the first passes of 9 epochs
        #expect(window.writes - writes <= 6 + 9)
        #expect(window.writeTimes.suffix(9).allSatisfy { ReassertEpoch(at: start + $0).end == start + $0 + reassertInterval })
    }

    /// "set" requests that return an error are not delivered writes
    @Test func undeliveredWriteProvesNothing() {
        let window = FakeAxWindow()
        window.ignoresWrites = true
        window.failsWrites = true
        window.passes(101, point, size)
        #expect((window.reads, window.writes, window.axRequests) == (6, 101, 410)) // As before the answer was remembered
        window.failsWrites = false
        window.passes(5, point, size)
        #expect(window.writes == 106)
        let reads = window.reads
        window.passes(2, point, size) // 21.2 and 21.4 sec
        #expect((window.reads, window.writes) == (reads + 2, 106))
    }

    /// settleTime is the time between the end of the first read and the start of the second one
    @Test func slowReadIsNotSettleTime() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.readDuration = ms(900)
        window.pass(point, size, then: .zero)
        window.pass(point, size, then: .zero) // The read ends at 0.9 sec
        window.pass(point, size, then: ms(100)) // Back off
        #expect((window.elapsed, window.reads, window.writes) == (ms(1000), 1, 3))
        window.pass(point, size, then: .zero) // The read starts at 1.0 sec, and it ends at 1.9 sec
        #expect((window.elapsed, window.reads, window.writes) == (ms(1900), 2, 4))
        window.readDuration = .zero
        window.pass(point, size) // 1 sec after the end of the first read
        #expect((window.reads, window.writes) == (3, 4))
    }

    /// The epoch is the epoch of the end of the read
    @Test func slowReadThatEndsInNextEpochIsFollowedByWrite() {
        let window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(10, point, size)
        #expect(window.writes == 6)
        window.elapsed = reassertInterval - ms(50)
        window.readDuration = ms(100)
        window.pass(point, size)
        #expect(window.writes == 7)
    }

    @Test func constantsAreSane() {
        #expect(settleTime >= .seconds(1))
        #expect(reassertInterval > settleTime)
        #expect(reassertInterval + grace <= ms(2500))
        #expect(grace >= ms(400)) // Two passes of a status bar that polls 5 times per second
    }
}
