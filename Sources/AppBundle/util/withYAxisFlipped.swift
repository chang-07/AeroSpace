import Foundation

extension CGRect {
    var withYAxisFlipped: Rect { withYAxisFlipped(mainMonitorHeight: mainMonitorInfo.height) }

    func withYAxisFlipped(mainMonitorHeight: CGFloat) -> Rect {
        let rect = toRect()
        return rect.with(\.topLeftY, mainMonitorHeight - rect.topLeftY)
    }
}

extension Point {
    var withYAxisFlipped: Point {
        consuming get {
            self.y = mainMonitorInfo.height - self.y
            return self
        }
    }
}
