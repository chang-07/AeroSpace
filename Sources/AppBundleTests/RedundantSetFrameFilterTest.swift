@testable import AppBundle
import CoreGraphics
import Testing

/// Mimics an app window on the other side of AX. Counts AX requests the way MacApp.setAxFrame issues them
private struct FakeAxWindow {
    var topLeft = Point(x: 500, y: 500)
    var size = CGSize(width: 300, height: 200)
    /// How the app reacts to "set size" request
    var constrainSize: (CGSize) -> CGSize = { $0 }
    /// How the app reacts to "set position" request
    var constrainTopLeft: (Point) -> Point = { $0 }
    var ignoresWrites = false
    var failsReads = false
    /// The job is cancelled after the first "set" request
    var cancelsWrites = false

    var filter = RedundantSetFrameFilter()
    let start = ContinuousClock.now
    /// The injected clock. Time doesn't advance on its own
    var elapsed: Duration = .zero
    var reads = 0
    var writes = 0
    var axRequests = 0
    var writeTimes: [Duration] = []

    mutating func setAxFrame(_ requestedTopLeft: Point?, _ requestedSize: CGSize?) {
        let isRedundant = filter.isRedundant(topLeft: requestedTopLeft, size: requestedSize, now: start + elapsed) { readTopLeft, readSize in
            reads += 1
            axRequests += 1
            return failsReads ? (nil, nil) : (readTopLeft ? topLeft : nil, readSize ? size : nil)
        }
        if isRedundant { return }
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
        filter.writeCompleted()
    }

    /// One layout pass at the current time. Then the clock advances
    mutating func pass(_ requestedTopLeft: Point?, _ requestedSize: CGSize?, then interval: Duration = .milliseconds(200)) {
        setAxFrame(requestedTopLeft, requestedSize)
        elapsed += interval
    }

    mutating func passes(_ count: Int, every interval: Duration = .milliseconds(200), _ requestedTopLeft: Point?, _ requestedSize: CGSize?) {
        for _ in 0 ..< count { pass(requestedTopLeft, requestedSize, then: interval) }
    }
}

private let settleTime = RedundantSetFrameFilter.settleTime
private let reassertInterval = RedundantSetFrameFilter.reassertInterval
/// E.g. Terminal.app rounds its size to the size of the character cell
private func roundToCell(_ size: CGSize) -> CGSize {
    CGSize(width: (size.width / 7).rounded(.down) * 7, height: (size.height / 17).rounded(.down) * 17)
}

struct RedundantSetFrameFilterTest {
    private let point = Point(x: 0, y: 30)
    private let size = CGSize(width: 720, height: 869)

    @Test func unchangedFrameIsNotWrittenAgain() {
        var window = FakeAxWindow()
        window.setAxFrame(point, size)
        #expect((window.reads, window.writes, window.axRequests) == (0, 1, 4))
        for _ in 0 ..< 100 { window.setAxFrame(point, size) }
        #expect((window.reads, window.writes, window.axRequests) == (100, 1, 104)) // It was 404 without the filter
        #expect((window.topLeft, window.size) == (point, size))
    }

    @Test func hiddenWindowIsNotMovedAgain() {
        var window = FakeAxWindow()
        for _ in 0 ..< 101 { window.setAxFrame(point, nil) }
        #expect((window.reads, window.writes, window.axRequests) == (100, 1, 102)) // It was 202 without the filter
        #expect(window.topLeft == point)
    }

    @Test func sizeOnlyRequest() {
        var window = FakeAxWindow()
        let topLeft = window.topLeft
        for _ in 0 ..< 3 { window.setAxFrame(nil, size) }
        #expect((window.reads, window.writes) == (2, 1))
        #expect((window.topLeft, window.size) == (topLeft, size))
    }

    @Test func emptyRequestIsNeverRedundant() {
        var window = FakeAxWindow()
        for _ in 0 ..< 3 { window.setAxFrame(nil, nil) }
        #expect((window.reads, window.writes) == (0, 3))
    }

    @Test func newRequestIsWrittenWithoutReading() {
        var window = FakeAxWindow()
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
        var window = FakeAxWindow()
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

    @Test func positionOnlyRequestIgnoresSize() {
        var window = FakeAxWindow()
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
        var window = FakeAxWindow()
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
        var window = FakeAxWindow()
        window.setAxFrame(point, size)
        window.failsReads = true
        for i in 2 ... 200 {
            window.setAxFrame(point, size)
            #expect(window.writes == i)
        }
    }

    // MARK: - Windows that answer the request with a different frame

    /// One layout pass per 200ms for 20 seconds (a status bar that polls)
    @Test func roundingWindowIsNotWrittenAgain() {
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        let rounded = roundToCell(size)
        #expect(rounded != size)
        window.passes(101, point, size)
        // Without the filter:               0 reads, 101 writes, 404 AX requests (303 of them are "set")
        // Before the answer was remembered: 6 reads, 101 writes, 410 AX requests (303 of them are "set")
        #expect((window.reads, window.writes, window.axRequests) == (99, 15, 159)) // 45 of them are "set"
        // Every pass of the first second, then every 2 seconds
        #expect(window.writeTimes == [0, 200, 400, 600, 800, 1000, 3000, 5000, 7000, 9000, 11000, 13000, 15000, 17000, 19000].map { .milliseconds($0) })
        #expect((window.topLeft, window.size) == (point, rounded)) // Position matches, size doesn't
    }

    /// E.g. a window of an invisible workspace that the app doesn't allow to move to the corner
    @Test func positionOnlyRequestWithDifferentAnswer() {
        var window = FakeAxWindow()
        window.constrainTopLeft = { Point(x: $0.x, y: min($0.y, 800)) }
        let corner = Point(x: 1439, y: 899)
        window.passes(101, corner, nil)
        // Without the filter: 0 reads, 101 writes, 202 AX requests
        #expect((window.reads, window.writes, window.axRequests) == (99, 15, 129))
        #expect(window.topLeft == Point(x: 1439, y: 800))
        window.size = CGSize(width: 1, height: 1) // Size is not a part of the request
        window.pass(corner, nil)
        #expect(window.writes == 15)
    }

    @Test func answerMayDifferInPositionAndSize() {
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.constrainTopLeft = { Point(x: $0.x + 3, y: $0.y) }
        window.passes(11, point, size)
        #expect(window.writes == 6)
        #expect((window.topLeft, window.size) == (Point(x: 3, y: 30), roundToCell(size)))
    }

    /// Within settleTime the window is written in every pass, however many passes there are
    @Test func answerIsNotTrustedBeforeSettleTime() {
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(1001, every: .milliseconds(1), point, size) // 0 ... 1000ms. The first read is at 1ms
        #expect(window.writes == 1001)
        window.passes(3, every: .milliseconds(1), point, size)
        #expect(window.writes == 1001)
    }

    // MARK: - The bound of the behaviour change

    /// A window that ignores the request looks the same as a window that rounds it. It must be retried
    @Test(arguments: [50, 200, 300, 700, 1999, 2000, 2001, 5000])
    func ignoredRequestIsRetriedWithBoundedDelay(passIntervalMs: Int) {
        let interval = Duration.milliseconds(passIntervalMs)
        var window = FakeAxWindow()
        let original = (window.topLeft, window.size)
        window.ignoresWrites = true
        window.passes(200, every: interval, point, size)
        #expect((window.topLeft, window.size) == original)
        // There is never more than reassertInterval between a write and the first pass that writes again
        for (prev, next) in zip(window.writeTimes, window.writeTimes.dropFirst()) {
            #expect(next - prev < reassertInterval + interval)
            #expect(next - prev == interval || next - prev >= reassertInterval)
        }
        if interval >= reassertInterval { #expect(window.writes == 200) } // Every pass writes. Like without the filter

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
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(11, point, size) // 0 ... 2 sec. The last write is at 1 sec
        #expect(window.writes == 6)
        window.elapsed = .seconds(1) + reassertInterval - .milliseconds(1)
        window.pass(point, size, then: .milliseconds(1))
        #expect(window.writes == 6)
        window.pass(point, size, then: .seconds(3600))
        #expect(window.writes == 7)
        window.pass(point, size, then: reassertInterval - .milliseconds(1)) // The first pass after a long idle writes
        #expect(window.writes == 8)
        window.passes(1000, every: .zero, point, size)
        #expect(window.writes == 8)
    }

    // MARK: - Everything else is written on every pass, as before

    @Test func movedOrResizedWindowWithAnswerIsWrittenInTheSamePass() {
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        let rounded = roundToCell(size)
        window.passes(11, point, size)
        #expect(window.writes == 6)

        window.topLeft = Point(x: 100, y: 100) // The user or the app moves the window
        window.pass(point, size)
        #expect(window.writes == 7)
        #expect((window.topLeft, window.size) == (point, rounded))

        // The answer has to be proven again: every pass writes for settleTime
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
        var window = FakeAxWindow()
        window.ignoresWrites = true
        for i in 1 ... 1024 {
            window.topLeft.x += 1
            window.pass(point, size, then: .milliseconds(50))
            #expect(window.writes == i)
        }
        #expect(window.reads == 10) // Passes number 2, 4, 8, 16, ..., 1024. The same as before
    }

    /// A frame that comes back between the reads is not the same as a frame that stays
    @Test func alternatingFrameIsWrittenOnEveryPass() {
        var window = FakeAxWindow()
        window.ignoresWrites = true
        for i in 1 ... 300 {
            window.topLeft.x = i % 2 == 0 ? 500 : 501
            window.pass(point, size, then: .milliseconds(100))
            #expect(window.writes == i)
        }
    }

    @Test func windowThatObeysLaterIsRegularWindow() {
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(11, point, size) // 0 ... 2 sec
        #expect(window.writes == 6)
        window.constrainSize = { $0 }
        window.passes(6, point, size) // 2.2 ... 3.2 sec. Reassert is at 3.0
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
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(11, point, size)
        #expect((window.reads, window.writes) == (9, 6))

        let otherSize = CGSize(width: 715, height: 869) // Rounded to the same frame
        #expect(roundToCell(otherSize) == roundToCell(size))
        window.pass(point, otherSize)
        #expect((window.reads, window.writes) == (9, 7)) // Written without reading
        window.pass(point, size)
        #expect((window.reads, window.writes) == (9, 8)) // The old request is a new request too

        // And the answer has to be proven from scratch
        window.passes(5, point, size)
        #expect(window.writes == 13)
        window.passes(5, point, size)
        #expect(window.writes == 13)
    }

    @Test func failedReadForgetsTheAnswer() {
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.passes(11, point, size)
        #expect(window.writes == 6)
        window.failsReads = true
        for i in 1 ... 100 {
            window.pass(point, size)
            #expect(window.writes == 6 + i)
        }
        #expect(window.reads == 9 + 6) // The reads back off: passes number 1, 3, 7, 15, 31, 63. The same as before
        window.failsReads = false
        window.passes(26, point, size) // The rest of the back off
        #expect((window.reads, window.writes) == (15, 132))
        // And the answer has to be proven from scratch: a read, 127 writes of the back off, a read
        window.passes(128, point, size)
        #expect((window.reads, window.writes) == (16, 132 + 128))
        window.passes(5, point, size)
        #expect((window.reads, window.writes) == (21, 132 + 128))
    }

    /// The job was cancelled in the middle of the write. The window didn't receive the whole request
    @Test func cancelledWriteProvesNothing() {
        var window = FakeAxWindow()
        window.constrainSize = roundToCell
        window.cancelsWrites = true
        for i in 1 ... 200 {
            window.pass(point, size)
            #expect(window.writes == i)
        }
        #expect(window.size == roundToCell(size)) // The frame was stable all the time
    }

    @Test func cancelledWriteForgetsTheAnswer() {
        var window = FakeAxWindow()
        window.topLeft = point // A cancelled write doesn't set the position. Keep the frame stable from the start
        window.constrainSize = roundToCell
        window.cancelsWrites = true
        window.passes(3, point, size)
        window.cancelsWrites = false
        window.passes(5, point, size) // settleTime starts from scratch
        #expect(window.writes == 8)
        window.passes(3, point, size)
        #expect(window.writes == 8)

        window.elapsed = .milliseconds(1400) + reassertInterval // The last write was at 1.4 sec
        #expect(window.writeTimes.last == .milliseconds(1400))
        window.cancelsWrites = true
        window.pass(point, size) // Cancelled reassert
        #expect(window.writes == 9)
        window.cancelsWrites = false
        window.passes(5, point, size)
        #expect(window.writes == 14)
        window.passes(3, point, size)
        #expect(window.writes == 14)
    }

    @Test func constantsAreSane() {
        #expect(settleTime >= .seconds(1))
        #expect(reassertInterval > settleTime)
        #expect(reassertInterval <= .seconds(2))
    }

    @Test func noTolerance() {
        var window = FakeAxWindow()
        window.setAxFrame(point, size)
        window.size.width += 0.5
        window.setAxFrame(point, size)
        #expect(window.writes == 2)
        #expect(window.size == size)
    }
}
