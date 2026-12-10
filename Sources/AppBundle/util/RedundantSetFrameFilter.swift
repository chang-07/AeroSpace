import CoreGraphics

/// Decides if a "set frame" AX request can be skipped, because the window already has the requested frame.
///
/// The layout pass re-asserts the frame of every window on every refresh. It's a feature (apps and users move windows
/// behind our back, apps ignore AX requests), but most of the time the window already has the requested frame, and
/// the pass costs up to four AX requests per window (which are processed by the main thread of the app).
///
/// The filter never trusts its own memory of what the frame is: a request is skipped only when the frame which is
/// freshly read from the app equals to the requested one. The memory is only used to decide if it's worth reading:
/// - A request which differs from the previous one is always written without reading (the window most probably has a
///   different frame. Don't make window moving, resizing with mouse, and workspace switching slower)
/// - A window that keeps not having the requested frame (apps that round the size, min size constraints, etc.) is
///   written without reading, as if the filter didn't exist. The frame is re-read at exponentially growing intervals
struct RedundantSetFrameFilter {
    // periphery:ignore - Equatable
    private struct Request: Equatable {
        let topLeft: Point?
        let size: CGSize?
    }

    private var lastRequest: Request? = nil
    private var failedReadsInRow: Int = 0
    private var writesBeforeNextRead: Int = 0

    /// - Parameter readFrame: Reads the current frame from the app. The closure must return `nil` in place of the
    ///   values that it failed to read. The closure is called at most once
    /// - Returns: `true` if the window already has the requested frame, and the request must not be sent to the app
    mutating func isRedundant(
        topLeft: Point?,
        size: CGSize?,
        readFrame: (_ readTopLeft: Bool, _ readSize: Bool) -> (topLeft: Point?, size: CGSize?),
    ) -> Bool {
        if topLeft == nil && size == nil { return false }
        let request = Request(topLeft: topLeft, size: size)
        if request != lastRequest {
            lastRequest = request
            failedReadsInRow = 0
            writesBeforeNextRead = 0
            return false
        }
        if writesBeforeNextRead > 0 {
            writesBeforeNextRead -= 1
            return false
        }
        let current = readFrame(topLeft != nil, size != nil)
        // Exact comparison. Any tolerance would make it possible to skip a request that changes the frame
        if (topLeft == nil || current.topLeft == topLeft) && (size == nil || current.size == size) {
            failedReadsInRow = 0
            return true
        }
        failedReadsInRow = min(failedReadsInRow + 1, 10)
        writesBeforeNextRead = (1 << failedReadsInRow) - 1
        return false
    }
}
