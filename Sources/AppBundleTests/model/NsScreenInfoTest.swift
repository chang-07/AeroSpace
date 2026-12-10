import AppKit
import Common
import Testing

@MainActor
struct NsScreenInfoTest {
    @Test func testSameAsNsScreen() {
        let info = getNsScreenInfo()
        assertEquals(info.count, NSScreen.screens.count)
        assertEquals(info.haveSeparateSpaces, NSScreen.screensHaveSeparateSpaces)
    }
}
