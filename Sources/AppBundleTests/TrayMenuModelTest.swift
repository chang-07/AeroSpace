@testable import AppBundle
import Combine
import Common
import Foundation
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

    @Test func testUpdateTrayText_invalidatesViewsWhenTextEditorToOpenConfigChanges() {
        let defaultResolver = textEditorToOpenConfigResolver
        defer {
            textEditorToOpenConfigResolver = defaultResolver
            updateTrayText()
        }
        textEditorToOpenConfigResolver = { URL(filePath: "/Applications/A.app") }
        updateTrayText()

        var changes = 0
        let subscription = TrayMenuModel.shared.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        updateTrayText()
        assertEquals(changes, 0)

        textEditorToOpenConfigResolver = { URL(filePath: "/Applications/B.app") }
        updateTrayText()
        assertEquals(changes, 1)
        assertEquals(TrayMenuModel.shared.textEditorToOpenConfig, URL(filePath: "/Applications/B.app"))

        updateTrayText()
        assertEquals(changes, 1)
    }

    @Test func testUpdateTrayText_model() {
        let zed = NamedTestApp(pid: 1, name: "Zed")
        let finder = NamedTestApp(pid: 2, name: "Finder")
        let a = Workspace.get(byName: "a")
        let b = Workspace.get(byName: "b")
        let c = Workspace.get(byName: "c")
        newWindow(1, zed, a.rootTilingContainer)
        newWindow(2, finder, a.rootTilingContainer)
        newWindow(3, zed, a.floatingWindowsContainer)
        newWindow(4, NamedTestApp(pid: 3, name: nil), a.rootTilingContainer)
        newWindow(5, NamedTestApp(pid: 4, name: ""), a.rootTilingContainer)
        newWindow(6, finder, c.rootTilingContainer).isFullscreen = true
        for (index, name) in ["Zed", "Xcode", "System Settings", "Activity Monitor"].enumerated() {
            newWindow(OpaqueWindowId(UInt64(10 + index)), NamedTestApp(pid: Int32(10 + index), name: name), Workspace.get(byName: "d").rootTilingContainer)
        }
        check(b.focusWorkspace())
        Workspace.garbageCollectUnusedWorkspaces()
        updateTrayText()

        let model = TrayMenuModel.shared
        assertEquals(model.trayText, "b")
        assertEquals(model.trayItems, [TrayItem(type: .workspace, name: "b", isActive: true, hasFullscreenWindows: false)])
        assertEquals(model.workspaces, [
            WorkspaceViewModel(name: "a", suffix: " - Finder, Zed", isFocused: false, isEffectivelyEmpty: false, isVisible: false, hasFullscreenWindows: false),
            WorkspaceViewModel(name: "b", suffix: " - " + mainMonitorInfo.name, isFocused: true, isEffectivelyEmpty: true, isVisible: true, hasFullscreenWindows: false),
            WorkspaceViewModel(name: "c", suffix: " - Finder", isFocused: false, isEffectivelyEmpty: false, isVisible: false, hasFullscreenWindows: true),
            WorkspaceViewModel(name: "d", suffix: " - Activity Monitor, System Settings, Xcode, …", isFocused: false, isEffectivelyEmpty: false, isVisible: false, hasFullscreenWindows: false),
        ])

        check(c.focusWorkspace())
        Workspace.garbageCollectUnusedWorkspaces()
        activeMode = "resize"
        defer { activeMode = mainModeId }
        updateTrayText()
        assertEquals(model.trayText, "(R) [c]")
        assertEquals(model.trayItems, [
            TrayItem(type: .mode, name: "R", isActive: true, hasFullscreenWindows: false),
            TrayItem(type: .workspace, name: "c", isActive: true, hasFullscreenWindows: true),
        ])
        assertEquals(model.workspaces.map(\.name), ["a", "c", "d"])
        assertEquals(model.workspaces.map(\.isFocused), [false, true, false])
        assertEquals(model.workspaces.map(\.isVisible), [false, true, false])
    }

    @Test func testUpdateTrayText_asksEveryAppForItsNameOncePerWorkspace() {
        let app = NamedTestApp(pid: 1, name: "Zed")
        let workspace = Workspace.get(byName: "a")
        for id in 1 ... 5 {
            newWindow(OpaqueWindowId(UInt64(id)), app, workspace.rootTilingContainer)
        }
        check(workspace.focusWorkspace())
        Workspace.garbageCollectUnusedWorkspaces()
        app.nameRequests = 0
        updateTrayText()
        assertEquals(app.nameRequests, 1)
        assertEquals(TrayMenuModel.shared.workspaces.map(\.suffix), [" - Zed"])
    }
}

@MainActor @discardableResult
private func newWindow(_ id: OpaqueWindowId, _ app: NamedTestApp, _ parent: NonLeafTreeNodeObject) -> Window {
    Window(id: id, app, lastFloatingSize: nil, parent: parent, adaptiveWeight: 1, index: INDEX_BIND_LAST)
}

private final class NamedTestApp: AbstractApp {
    let pid: Int32
    let rawAppBundleId: String? = nil
    let execPath: String? = nil
    let bundlePath: String? = nil
    private let _name: String?
    var nameRequests = 0
    var name: String? {
        nameRequests += 1
        return _name
    }

    init(pid: Int32, name: String?) {
        self.pid = pid
        self._name = name
    }

    @MainActor func getFocusedWindow(_ cm: CancellationMode) -> Window? { nil }
}
