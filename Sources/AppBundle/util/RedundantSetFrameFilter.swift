import Common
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
/// - The read frame is the answer of the window to the same request (see below): the request is skipped, but only
///   once the request was written in the current `ReassertEpoch`
/// - Anything else (the user or the app moved/resized the window, the frame keeps changing, the read failed): the
///   request is written. The frame is re-read at exponentially growing intervals
///
/// ## The answer of the window
/// Some windows answer a request with a different frame. E.g. Terminal.app rounds the size to the character cell,
/// windows have min/max size. Writing the same request again gives the same frame again.
///
/// A frame is trusted as the answer to the request when all of these are true:
/// 1. Two reads, `settleTime` or more apart, returned exactly this frame (no tolerance). The time is measured from
///    the end of the first read to the start of the second one
/// 2. Every layout pass between these reads wrote the request, there was at least one such pass, and every write was
///    delivered: the job wasn't cancelled, and every "set" request returned success. A write that wasn't delivered
///    starts the `settleTime` again. Every other read between these reads returned this frame too. (Until the
///    answer is trusted, the passes write and read exactly like they did before the answer was remembered. The only
///    addition is the second read itself: at most one extra read per `settleTime` for a window that never settles)
/// 3. The request is still the same. Any other request forgets everything
/// 4. Every later read (there is one in every layout pass) returned this frame. Any other frame is written by the
///    very pass that read it, and the frame has to earn the trust from scratch
///
/// ## Behaviour change and its bound
/// A window that ignores the request for longer than `settleTime` (but would obey a later one) can't be told from
/// a window that answers with a different frame. Without the filter, such window received the request in every layout
/// pass. Now, it receives the request in the first layout pass of every `ReassertEpoch`, and the skipped passes
/// make sure that the next epoch has a layout pass: `SettledFramesReassert` schedules one refresh session
/// `TrailingReassert.grace` after the end of the last epoch that had a skipped write. So a skipped request is sent
/// again not later than `reassertInterval + TrailingReassert.grace` after the skip (plus the latency of the main run
/// loop), even if nothing else happens.
///
/// Limits of the bound: the trailing refresh session is a regular refresh session. Like any other refresh session
/// it writes only the frames that the layout still wants, and it's lost if a focus-follows-mouse session cancels it
/// (then the next layout pass, whenever it comes, writes the request). While AeroSpace is disabled, refresh sessions
/// don't run, so the caller must not allow to trust the answers (`mayTrustAnswer`).
///
/// Nothing else changes: a window that is still moving (animation, delayed application of the request) is never
/// trusted, because its reads differ. A window that is moved/resized by the user or by the app is written by the very
/// same pass that reads the unknown frame.
struct RedundantSetFrameFilter {
    /// For how long a window must keep answering the same request with the same frame before the answer is trusted.
    /// Longer than the animations and the delayed frame changes of apps (usually 0.2 - 0.5 sec). Within this time
    /// the request is written in every pass, as if the filter didn't exist
    static let settleTime: Duration = .seconds(1)
    /// The length of `ReassertEpoch`. It's the retry period for the windows that ignored the request, while layout
    /// passes keep coming. With one layout pass per 0.2 sec (a status bar that polls) the window gets 3 "set"
    /// requests per 2 seconds in place of 30. Bigger values save almost nothing, and delay the retry
    static let reassertInterval: Duration = .seconds(2)

    enum Decision: Equatable {
        /// The caller must send the request to the app, and then call `writeFinished`
        case write
        /// The request must not be sent to the app.
        ///
        /// `reassertAfter` is not nil if the request was skipped because of the answer of the window, and it's the
        /// first such skip of this window in the epoch. Then the caller must report the epoch to
        /// `SettledFramesReassert`. It's what makes the behaviour change bounded
        case skip(reassertAfter: ReassertEpoch?)
    }

    // periphery:ignore - Equatable
    private struct Frame: Equatable {
        let topLeft: Point?
        let size: CGSize?
    }

    private struct Answer {
        let frame: Frame
        /// The end of the first read that returned the frame, or the moment at which it became known that a later
        /// write wasn't delivered. Every write since this moment was delivered
        var since: ContinuousClock.Instant
    }

    private var lastRequest: Frame? = nil
    private var unexpectedReadsInRow: Int = 0
    private var writesBeforeNextRead: Int = 0
    /// The frame that the window had right before the request was written. Not trusted on its own. See the type doc
    private var answer: Answer? = nil
    /// The epoch of the last write
    private var writtenEpoch: ReassertEpoch? = nil
    /// The last epoch that was returned in `Decision.skip`
    private var reportedEpoch: ReassertEpoch? = nil
    private var isWriteInFlight: Bool = false

    /// - Parameter mayTrustAnswer: `false` if nothing guarantees a later layout pass (see the type doc). Then a
    ///   request is skipped only if the window has exactly the requested frame
    /// - Parameter now: Monotonic clock. It's called before and after the read
    /// - Parameter readFrame: Reads the current frame from the app. The closure must return `nil` in place of the
    ///   values that it failed to read. The closure is called at most once
    mutating func decide(
        topLeft: Point?,
        size: CGSize?,
        mayTrustAnswer: Bool,
        now: () -> ContinuousClock.Instant,
        readFrame: (_ readTopLeft: Bool, _ readSize: Bool) -> (topLeft: Point?, size: CGSize?),
    ) -> Decision {
        let passTime = now()
        if isWriteInFlight {
            // The previous write was cancelled, or the app didn't accept it. Maybe, the window didn't receive the
            // whole request. Then its frame proves nothing about the request, until the frame survives delivered
            // writes for settleTime again
            isWriteInFlight = false
            answer?.since = passTime
        }
        if topLeft == nil && size == nil { return .write }
        let request = Frame(topLeft: topLeft, size: size)
        if request != lastRequest {
            lastRequest = request
            unexpectedReadsInRow = 0
            writesBeforeNextRead = 0
            answer = nil
            return write(passTime)
        }
        // true if the read of this pass can make the answer trusted, or keep it trusted
        let canTrustAnswer = mayTrustAnswer && answer.map { passTime - $0.since >= Self.settleTime } ?? false
        if writesBeforeNextRead > 0 && !canTrustAnswer {
            writesBeforeNextRead -= 1
            return write(passTime)
        }
        let read = readFrame(topLeft != nil, size != nil)
        if (topLeft != nil && read.topLeft == nil) || (size != nil && read.size == nil) { // Failed read
            answer = nil
            return writeAndBackOffReads(passTime)
        }
        // The read is a synchronous request to the app, and it can take up to the AX messaging timeout
        let readTime = now()
        let current = Frame(topLeft: topLeft != nil ? read.topLeft : nil, size: size != nil ? read.size : nil)
        // Exact comparisons. Any tolerance would make it possible to skip a request that changes the frame
        if current == request {
            unexpectedReadsInRow = 0
            writesBeforeNextRead = 0
            answer = nil
            return .skip(reassertAfter: nil)
        }
        if answer?.frame != current {
            // The first read after the request, or the frame was changed since the previous read
            answer = Answer(frame: current, since: readTime)
            return writeAndBackOffReads(readTime)
        }
        // Not trusted yet. The same writes and the same schedule of reads as before the answer was remembered
        if !canTrustAnswer { return writeAndBackOffReads(readTime) }
        unexpectedReadsInRow = 0
        writesBeforeNextRead = 0
        let epoch = ReassertEpoch(at: readTime)
        if writtenEpoch != epoch { return write(readTime) } // The first layout pass of the epoch
        if reportedEpoch == epoch { return .skip(reassertAfter: nil) }
        reportedEpoch = epoch
        return .skip(reassertAfter: epoch)
    }

    /// The write that `decide` asked for is over, and the job wasn't cancelled in the middle of it
    /// - Parameter delivered: `true` if every "set" request of the write returned success
    mutating func writeFinished(delivered: Bool) {
        if delivered { isWriteInFlight = false }
    }

    private mutating func write(_ time: ContinuousClock.Instant) -> Decision {
        writtenEpoch = ReassertEpoch(at: time)
        isWriteInFlight = true
        return .write
    }

    private mutating func writeAndBackOffReads(_ time: ContinuousClock.Instant) -> Decision {
        unexpectedReadsInRow = min(unexpectedReadsInRow + 1, 10)
        writesBeforeNextRead = (1 << unexpectedReadsInRow) - 1
        return write(time)
    }
}

/// The time is cut into epochs of `RedundantSetFrameFilter.reassertInterval`. The epochs are the same for all
/// windows of all apps.
///
/// A window with a trusted answer is written by the first layout pass of an epoch, and it's skipped by the other
/// passes of the epoch. Because the epochs are shared, one layout pass in a new epoch writes all such windows, and
/// skips none of them. That's why the trailing refresh sessions of `SettledFramesReassert` come to an end (with
/// the time since the last write of each window in place of the shared epochs, two windows that were written at
/// different moments would keep one another awake forever)
struct ReassertEpoch: Hashable, Comparable, Sendable {
    /// The clock is continuous: it counts the time that the machine sleeps. The first pass after a wake-up writes
    static let origin: ContinuousClock.Instant = .now
    private let index: Int64

    init(at instant: ContinuousClock.Instant) {
        index = (instant - Self.origin).nanoseconds.floorDiv(RedundantSetFrameFilter.reassertInterval.nanoseconds)
    }

    /// The first moment that doesn't belong to the epoch
    var end: ContinuousClock.Instant { Self.origin + RedundantSetFrameFilter.reassertInterval * (index + 1) }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.index < rhs.index }
}

extension Duration {
    fileprivate var nanoseconds: Int64 { components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000 }
}

extension Int64 {
    fileprivate func floorDiv(_ divisor: Int64) -> Int64 {
        let quotient = self / divisor
        return self % divisor != 0 && (self < 0) != (divisor < 0) ? quotient - 1 : quotient
    }
}

/// Decides when the trailing refresh session must run. See `SettledFramesReassert`
struct TrailingReassert {
    /// How long the trailing refresh session waits for a regular layout pass after the end of the epoch.
    /// While regular layout passes keep coming (a status bar that polls 5 times per second, a burst of events),
    /// the second pass of the new epoch skips the write again and moves the trailing session to the end of that
    /// epoch. So the session runs only when the passes stop. The price is that the bound of the behaviour change is
    /// longer by this time
    static let grace: Duration = .milliseconds(500)

    /// The last epoch in which a write was skipped because of the answer of a window
    private var pendingEpoch: ReassertEpoch? = nil

    mutating func writeWasSkipped(in epoch: ReassertEpoch) {
        pendingEpoch = pendingEpoch.map { max($0, epoch) } ?? epoch
    }

    /// The moment at which the refresh session must run, unless `writeWasSkipped` moves it. `nil` if no session is due
    var deadline: ContinuousClock.Instant? { pendingEpoch.map { $0.end + Self.grace } }

    /// - Returns: `true` if the refresh session must run now. Then the session is not due any more
    mutating func takeDueSession(now: ContinuousClock.Instant) -> Bool {
        guard let deadline, now >= deadline else { return false }
        pendingEpoch = nil
        return true
    }
}

/// Makes the behaviour change of `RedundantSetFrameFilter` bounded in time.
///
/// A skipped write is fine if the window answers the request with a different frame, and it's a missed retry if the
/// window ignored the request and would obey now. Only a later write can tell. The filter writes in the first layout
/// pass of the next epoch, but layout passes are driven by events, and the skipped pass can be the last one.
/// So this type runs one refresh session after the end of the last epoch that had a skipped write.
///
/// The session is a regular refresh session: all the writes still come from layout passes, and the layout decides
/// which windows get which frame. If the pass of that session is the first pass of its epoch, it writes every window
/// that has a trusted answer, and skips none of them, so the session doesn't cause another session. If a regular
/// pass of the same epoch was earlier (and nothing came after it to move the session), the session skips the
/// windows, and causes one more session in the next epoch, which is the first pass there. So after the last event
/// there are one or two extra refresh sessions, and then AeroSpace is idle again
@MainActor
enum SettledFramesReassert {
    private static var schedule = TrailingReassert()
    private static var task: Task<(), Never>? = nil

    static func writeWasSkipped(in epoch: ReassertEpoch) {
        schedule.writeWasSkipped(in: epoch)
        if task != nil { return }
        task = Task.startUnstructured { @MainActor in
            while let deadline = schedule.deadline {
                if schedule.takeDueSession(now: .now) {
                    // A refresh session does nothing while AeroSpace is disabled. The last layout pass before that
                    // (the one that unhides the windows) doesn't skip writes: MacApp.setAxFrame
                    if TrayMenuModel.shared.isEnabled {
                        scheduleCancellableCompleteRefreshSession(.globalObserver("settledFramesReassert"))
                    }
                    continue
                }
                // Task.sleep fails only on cancellation, and nobody cancels this task
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { break }
            }
            task = nil
        }
    }
}
