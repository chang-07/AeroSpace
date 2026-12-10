import AppKit
import Common

private struct MonitorInfoImpl {
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let rect: Rect
    let visibleRect: Rect
    let isMain: Bool
}

extension MonitorInfoImpl: MonitorInfo {
    var height: CGFloat { rect.height }
    var width: CGFloat { rect.width }
}

/// Use it instead of NSScreen because it can be mocked in tests
protocol MonitorInfo: AeroAny {
    /// The index in NSScreen.screens array. 1-based index
    var monitorAppKitNsScreenScreensId: Int { get }
    var name: String { get }
    var rect: Rect { get }
    var visibleRect: Rect { get }
    var width: CGFloat { get }
    var height: CGFloat { get }
    var isMain: Bool { get }
}

final class LazyMonitorInfo: MonitorInfo {
    private let screen: NSScreen
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let width: CGFloat
    let height: CGFloat
    let isMain: Bool
    private var _rect: Rect?
    private var _visibleRect: Rect?

    init(monitorAppKitNsScreenScreensId: Int, isMain: Bool, _ screen: NSScreen) {
        self.monitorAppKitNsScreenScreensId = monitorAppKitNsScreenScreensId
        self.name = screen.localizedName
        self.width = screen.frame.width // Don't call rect because it would cause recursion during mainMonitor init
        self.height = screen.frame.height // Don't call rect because it would cause recursion during mainMonitor init
        self.screen = screen
        self.isMain = isMain
    }

    var rect: Rect {
        _rect ?? screen.rect.also { _rect = $0 }
    }

    var visibleRect: Rect {
        _visibleRect ?? screen.visibleRect.also { _visibleRect = $0 }
    }
}

/// - `visibleRect` is lazy because `NSScreen.visibleFrame` is slow (tens of microseconds per call),
///   while most of the callers need only `rect`
/// - Unlike in ``LazyMonitorInfo``, `rect` is eager because every caller needs it
private final class NsScreenMonitorInfo: MonitorInfo {
    private let screen: NSScreen
    private let mainMonitorHeight: CGFloat
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let rect: Rect
    let isMain: Bool
    private var _visibleRect: Rect?

    init(monitorAppKitNsScreenScreensId: Int, mainMonitorHeight: CGFloat, _ screen: NSScreen) {
        self.monitorAppKitNsScreenScreensId = monitorAppKitNsScreenScreensId
        self.name = screen.localizedName
        self.rect = screen.frame.withYAxisFlipped(mainMonitorHeight: mainMonitorHeight)
        self.isMain = screen.isMainScreen
        self.screen = screen
        self.mainMonitorHeight = mainMonitorHeight
    }

    var width: CGFloat { rect.width }
    var height: CGFloat { rect.height }

    var visibleRect: Rect {
        _visibleRect ?? screen.visibleFrame.withYAxisFlipped(mainMonitorHeight: mainMonitorHeight).also { _visibleRect = $0 }
    }
}

// Note to myself: Don't use NSScreen.main, it's garbage
// 1. The name is misleading, it's supposed to be called "focusedScreen"
// 2. It's inaccurate because NSScreen.main doesn't work correctly from NSWorkspace.didActivateApplicationNotification &
//    kAXFocusedWindowChangedNotification callbacks.
extension NSScreen {
    fileprivate var isMainScreen: Bool {
        frame.minX == 0 && frame.minY == 0
    }

    /// The property is a replacement for Apple's crazy ``frame``
    ///
    /// - For ``MacWindow.topLeftCorner``, (0, 0) is main screen top left corner, and positive y-axis goes down.
    /// - For ``frame``, (0, 0) is main screen bottom left corner, and positive y-axis goes up (which is crazy).
    ///
    /// The property "normalizes" ``frame``
    fileprivate var rect: Rect { frame.withYAxisFlipped }

    /// Same as ``rect`` but for ``visibleFrame``
    fileprivate var visibleRect: Rect { visibleFrame.withYAxisFlipped }
}

private let testMonitorInfoRect = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
private let testMonitorInfo = MonitorInfoImpl(
    monitorAppKitNsScreenScreensId: 1,
    name: "Test Monitor",
    rect: testMonitorInfoRect,
    visibleRect: testMonitorInfoRect,
    isMain: true,
)

/// Fallback: If main screen can't be found (e.g., during display reconfiguration),
/// return screens.first to avoid crash
private func findMainScreen(_ screens: [NSScreen]) -> (index: Int, value: NSScreen)? {
    screens.withIndex.singleOrNil(where: \.value.isMainScreen) ?? screens.first.map { (0, $0) }
}

var mainMonitorInfo: MonitorInfo {
    if isUnitTest { return testMonitorInfo }
    // Fallback: If there are no screens at all, return testMonitor to avoid crash
    guard let screen = findMainScreen(NSScreen.screens) else { return testMonitorInfo }
    return LazyMonitorInfo(monitorAppKitNsScreenScreensId: screen.index + 1, isMain: true, screen.value)
}

var globalUnsortedMonitorInfos: [MonitorInfo] {
    if isUnitTest { return [testMonitorInfo] }
    let screens = NSScreen.screens
    // The same value as mainMonitorInfo.height. Don't find the main screen once again for every screen
    guard let mainMonitorHeight = findMainScreen(screens)?.value.frame.height else { return [] } // No screens
    return screens.enumerated().map {
        NsScreenMonitorInfo(monitorAppKitNsScreenScreensId: $0.offset + 1, mainMonitorHeight: mainMonitorHeight, $0.element)
    }
}

var globalSortedMonitorInfos: [MonitorInfo] {
    globalUnsortedMonitorInfos.sortedBy([\.rect.minX, \.rect.minY])
}
