import CoreGraphics

/// Decides if a "set frame" AX request can be skipped, because the request can't change the frame of the window.
///
/// The layout pass re-asserts the frame of every window on every refresh. It's a feature (apps and users move windows
/// behind our back, apps ignore AX requests), but most of the time the window already has the requested frame, and
/// the pass costs up to four AX requests per window (which are processed by the main thread of the app).
///
/// The filter never trusts its own memory of what the frame is: a request is skipped only after the frame is freshly
/// read from the app. The memory is only used to decide if it's worth reading, and what the read frame means:
/// - A request which differs from the previous one is always written without reading (the window most probably has a
///   different frame. Don't make window moving, resizing with mouse, and workspace switching slower)
/// - The read frame equals to the request (exact comparison): the request is skipped. It can't change anything
/// - The read frame is the answer of the window to the same request (see below): the request is skipped, but not
///   for longer than `reassertInterval`
/// - Anything else (the user or the app moved/resized the window, the frame keeps changing, the read failed): the
///   request is written. The frame is re-read at exponentially growing intervals
///
/// ## The answer of the window
/// Some windows answer a request with a different frame. E.g. Terminal.app rounds the size to the character cell,
/// windows have min/max size. Writing the same request again gives the same frame again.
///
/// A frame is trusted as the answer to the request when all of these are true:
/// 1. Every read of at least the last `settleTime` returned exactly this frame (no tolerance), and nothing else
/// 2. Every layout pass in that time wrote the request, and every write was completed (not cancelled).
///    So the window received the request at least once while it had this frame, and it kept the frame
/// 3. The request is still the same. Any other request forgets everything
///
/// ## Behaviour change and its bound
/// A window that ignores the request for longer than `settleTime` (but would obey a later one) can't be told from
/// a window that answers with a different frame. Without the filter, such window received the request in every layout
/// pass. Now, it receives the request in the first layout pass that runs `reassertInterval` or more after the
/// previous write. The filter has no timer: like before, nothing is written without a layout pass.
///
/// Nothing else changes: a window that is still moving (animation, delayed application of the request) is never
/// trusted, because its reads differ. A window that is moved/resized by the user or by the app is written by the very
/// same pass that reads the unknown frame.
struct RedundantSetFrameFilter {
    /// For how long a window must keep answering the same request with the same frame before the answer is trusted.
    /// Longer than the animations and the delayed frame changes of apps (usually 0.2 - 0.5 sec). Within this time
    /// the request is written in every pass, as if the filter didn't exist
    static let settleTime: Duration = .seconds(1)
    /// The longest time without a write for a window with the trusted answer, while layout passes keep coming.
    /// It's the retry period for the windows that ignored the request. With one layout pass per 0.2 sec (a status
    /// bar that polls) the window gets 3 "set" requests per 2 seconds in place of 30. Bigger values save almost
    /// nothing, and delay the retry
    static let reassertInterval: Duration = .seconds(2)

    // periphery:ignore - Equatable
    private struct Frame: Equatable {
        let topLeft: Point?
        let size: CGSize?
    }

    private struct Answer {
        let frame: Frame
        /// The moment of the first read in the row of reads that returned the frame
        let since: ContinuousClock.Instant
    }

    private var lastRequest: Frame? = nil
    private var unexpectedReadsInRow: Int = 0
    private var writesBeforeNextRead: Int = 0
    /// The frame that the window had right before the request was written. Not trusted yet. See the type doc
    private var answer: Answer? = nil
    private var lastWrite: ContinuousClock.Instant? = nil
    private var isWriteInFlight: Bool = false

    /// - Parameter now: Monotonic time of the call
    /// - Parameter readFrame: Reads the current frame from the app. The closure must return `nil` in place of the
    ///   values that it failed to read. The closure is called at most once
    /// - Returns: `true` if the request must not be sent to the app. If `false`, the caller must send the request
    ///   and call `writeCompleted` after the app received the whole request
    mutating func isRedundant(
        topLeft: Point?,
        size: CGSize?,
        now: ContinuousClock.Instant,
        readFrame: (_ readTopLeft: Bool, _ readSize: Bool) -> (topLeft: Point?, size: CGSize?),
    ) -> Bool {
        if isWriteInFlight {
            // The previous write was cancelled. Maybe, the window didn't receive the whole request. Then the frame
            // that we read now is not an answer to the request
            isWriteInFlight = false
            answer = nil
        }
        if topLeft == nil && size == nil { return false }
        let request = Frame(topLeft: topLeft, size: size)
        if request != lastRequest {
            lastRequest = request
            unexpectedReadsInRow = 0
            writesBeforeNextRead = 0
            answer = nil
            return write(now)
        }
        if writesBeforeNextRead > 0 {
            writesBeforeNextRead -= 1
            return write(now)
        }
        let read = readFrame(topLeft != nil, size != nil)
        if (topLeft != nil && read.topLeft == nil) || (size != nil && read.size == nil) { // Failed read
            answer = nil
            return writeAndBackOffReads(now)
        }
        let current = Frame(topLeft: topLeft != nil ? read.topLeft : nil, size: size != nil ? read.size : nil)
        // Exact comparisons. Any tolerance would make it possible to skip a request that changes the frame
        if current == request {
            unexpectedReadsInRow = 0
            answer = nil
            return true
        }
        guard let answer, answer.frame == current else {
            // The first read after the request, or the frame was changed since the previous read
            answer = Answer(frame: current, since: now)
            return writeAndBackOffReads(now)
        }
        unexpectedReadsInRow = 0
        if let lastWrite, now - answer.since >= Self.settleTime, now - lastWrite < Self.reassertInterval {
            return true
        }
        return write(now)
    }

    /// The app received the whole request that `isRedundant` didn't allow to skip
    mutating func writeCompleted() {
        isWriteInFlight = false
    }

    private mutating func write(_ now: ContinuousClock.Instant) -> Bool {
        lastWrite = now
        isWriteInFlight = true
        return false
    }

    private mutating func writeAndBackOffReads(_ now: ContinuousClock.Instant) -> Bool {
        unexpectedReadsInRow = min(unexpectedReadsInRow + 1, 10)
        writesBeforeNextRead = (1 << unexpectedReadsInRow) - 1
        return write(now)
    }
}
