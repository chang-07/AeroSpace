@testable import AppBundle
import Combine
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct TrayMenuModelTest {
    init() { setUpWorkspacesForTests() }

    @Test func testUpdateTrayText_doesntInvalidateViewsIfNothingChanged() {
        let workspace = Workspace.get(byName: "a")
        TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        check(workspace.focusWorkspace())
        updateTrayText()

        var changes = 0
        let subscription = TrayMenuModel.shared.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        updateTrayText()
        updateTrayText()
        assertEquals(changes, 0)

        check(Workspace.get(byName: "b").focusWorkspace())
        updateTrayText()
        #expect(changes > 0)
        assertEquals(TrayMenuModel.shared.trayText, "b")
        assertEquals(TrayMenuModel.shared.workspaces.filter(\.isFocused).map(\.name), ["b"])
        assertEquals(TrayMenuModel.shared.workspaces.filter { !$0.isEffectivelyEmpty }.map(\.name), ["a"])
        assertEquals(TrayMenuModel.shared.trayItems.map(\.name), ["b"])

        let changesAfterFocus = changes
        updateTrayText()
        assertEquals(changes, changesAfterFocus)
    }
}
