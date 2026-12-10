@testable import AppBundle
import CoreGraphics
import Testing

/// Mimics an app window on the other side of AX. Counts AX requests the way MacApp.setAxFrame issues them
private struct FakeAxWindow {
    var topLeft = Point(x: 500, y: 500)
    var size = CGSize(width: 300, height: 200)
    /// How the app reacts to "set size" request
    var constrainSize: (CGSize) -> CGSize = { $0 }
    var ignoresWrites = false
    var failsReads = false

    var filter = RedundantSetFrameFilter()
    var reads = 0
    var writes = 0
    var axRequests = 0

    mutating func setAxFrame(_ requestedTopLeft: Point?, _ requestedSize: CGSize?) {
        let isRedundant = filter.isRedundant(topLeft: requestedTopLeft, size: requestedSize) { readTopLeft, readSize in
            reads += 1
            axRequests += 1
            return failsReads ? (nil, nil) : (readTopLeft ? topLeft : nil, readSize ? size : nil)
        }
        if isRedundant { return }
        writes += 1
        axRequests += 1 // disableAnimations
        if let requestedSize {
            axRequests += requestedTopLeft != nil ? 2 : 1
            if !ignoresWrites { size = constrainSize(requestedSize) }
        }
        if let requestedTopLeft {
            axRequests += 1
            if !ignoresWrites { topLeft = requestedTopLeft }
        }
    }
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

    /// The window must receive the request on every pass until it obeys. Exactly like it was without the filter
    @Test func ignoredRequestIsRepeatedOnEveryPass() {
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

    /// E.g. Terminal.app rounds its size to the size of the character cell
    @Test func windowThatNeverConformsCostsAlmostTheSameAsWithoutFilter() {
        var window = FakeAxWindow()
        window.constrainSize = { CGSize(width: ($0.width / 7).rounded(.down) * 7, height: $0.height) }
        let passes = 1024
        for i in 1 ... passes {
            window.setAxFrame(point, size)
            #expect(window.writes == i)
        }
        #expect(window.reads == 10) // Passes number 2, 4, 8, 16, ..., 1024
        #expect(window.axRequests == passes * 4 + 10)

        // The filter recovers once the window conforms
        window.constrainSize = { $0 }
        for _ in 0 ..< 2048 { window.setAxFrame(point, size) }
        #expect(window.size == size)
        let writes = window.writes
        for _ in 0 ..< 10 { window.setAxFrame(point, size) }
        #expect(window.writes == writes)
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
