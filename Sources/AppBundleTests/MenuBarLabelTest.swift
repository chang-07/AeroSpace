@testable import AppBundle
import Common
import SwiftUI
import Testing

@MainActor
@Suite(.serializedGlobally)
struct MenuBarLabelTest {
    private let model = TrayMenuModel.shared

    init() {
        setUpWorkspacesForTests()
        model.trayText = "(R) [1] │ *web"
        model.trayItems = [
            TrayItem(type: .mode, name: "R", isActive: true, hasFullscreenWindows: false),
            TrayItem(type: .workspace, name: "1", isActive: false, hasFullscreenWindows: true),
            TrayItem(type: .workspace, name: "web", isActive: true, hasFullscreenWindows: false),
        ]
        model.workspaces = [
            workspace("1", isVisible: true, hasFullscreenWindows: true),
            workspace("2", hasFullscreenWindows: true),
            workspace("3", isEffectivelyEmpty: true),
            workspace("web", isFocused: true, isEffectivelyEmpty: true, isVisible: true),
        ]
    }

    private func workspace(
        _ name: String,
        suffix: String = "",
        isFocused: Bool = false,
        isEffectivelyEmpty: Bool = false,
        isVisible: Bool = false,
        hasFullscreenWindows: Bool = false,
    ) -> WorkspaceViewModel {
        WorkspaceViewModel(
            name: name,
            suffix: suffix,
            isFocused: isFocused,
            isEffectivelyEmpty: isEffectivelyEmpty,
            isVisible: isVisible,
            hasFullscreenWindows: hasFullscreenWindows,
        )
    }

    private func snapshot(_ style: MenuBarStyle, _ color: Color = .black) -> MenuBarLabelSnapshot {
        MenuBarLabelSnapshot(style: style, color: color, model)
    }

    @Test func testSnapshot_workspaces() {
        assertEquals(snapshot(.monospacedText).trayText, model.trayText)
        assertEquals(snapshot(.squares).trayItems, model.trayItems)
        assertEquals(snapshot(.squares).workspaces, [])

        assertEquals(snapshot(.i3).trayItems, model.trayItems)
        assertEquals(snapshot(.i3).workspaces, [
            .init(item: TrayItem(type: .workspace, name: "2", isActive: false, hasFullscreenWindows: true), isVisible: false),
        ])

        assertEquals(snapshot(.i3Ordered).trayItems, [TrayItem(type: .mode, name: "R", isActive: true, hasFullscreenWindows: false)])
        assertEquals(snapshot(.i3Ordered).workspaces, [
            .init(item: TrayItem(type: .workspace, name: "1", isActive: false, hasFullscreenWindows: true), isVisible: true),
            .init(item: TrayItem(type: .workspace, name: "2", isActive: false, hasFullscreenWindows: true), isVisible: false),
            .init(item: TrayItem(type: .workspace, name: "web", isActive: true, hasFullscreenWindows: false), isVisible: true),
        ])
    }

    @Test func testSnapshot_changesOnlyWhenTheLabelChanges() {
        for style in MenuBarStyle.allCases {
            let before = snapshot(style)
            assertEquals(snapshot(style), before)
            assertNotEquals(snapshot(style, .white), before)

            // The list of apps is shown only in the workspaces menu
            let workspaces = model.workspaces
            model.workspaces = workspaces.map { workspace($0.name, suffix: " - Finder", isFocused: $0.isFocused, isEffectivelyEmpty: $0.isEffectivelyEmpty, isVisible: $0.isVisible, hasFullscreenWindows: $0.hasFullscreenWindows) }
            assertEquals(snapshot(style), before)
            // Empty invisible workspaces aren't shown in any style
            model.workspaces = workspaces + [workspace("4", isEffectivelyEmpty: true)]
            assertEquals(snapshot(style), before)

            model.workspaces = workspaces + [workspace("4")]
            assertEquals(snapshot(style) == before, style != .i3 && style != .i3Ordered)
            model.workspaces = workspaces

            let trayText = model.trayText
            model.trayText = "2"
            assertEquals(snapshot(style) == before, style != .monospacedText && style != .systemText)
            model.trayText = trayText

            let trayItems = model.trayItems
            model.trayItems = Array(trayItems.dropLast())
            assertEquals(snapshot(style) == before, style != .squares && style != .i3)
            model.trayItems = Array(trayItems.dropFirst())
            assertEquals(snapshot(style) == before, style != .squares && style != .i3 && style != .i3Ordered)
            model.trayItems = trayItems

            model.lastReloadConfigContainedWarnings = true
            assertNotEquals(snapshot(style), before)
            model.lastReloadConfigContainedWarnings = false
            assertEquals(snapshot(style), before)
        }
    }

    @Test func testRenderMenuBarLabel_rendersOnlyWhenTheLabelChanges() throws {
        for style in MenuBarStyle.allCases {
            let slot = MenuBarLabelSlot.stylePreview(style)
            let otherSlot = MenuBarLabelSlot.menuBar
            // ImageRenderer can fail without a window server. MenuBarLabel falls back to the plain text then
            guard let image = renderMenuBarLabel(snapshot(style), slot: slot) else { return }
            #expect(renderMenuBarLabel(snapshot(style), slot: slot) === image)

            let white = try #require(renderMenuBarLabel(snapshot(style, .white), slot: otherSlot))
            #expect(white !== image)
            #expect(renderMenuBarLabel(snapshot(style), slot: slot) === image)
            #expect(renderMenuBarLabel(snapshot(style, .white), slot: otherSlot) === white)

            model.lastReloadConfigContainedWarnings = true
            defer { model.lastReloadConfigContainedWarnings = false }
            let withWarning = try #require(renderMenuBarLabel(snapshot(style), slot: slot))
            #expect(withWarning !== image)
            #expect(withWarning.width > image.width)
            #expect(renderMenuBarLabel(snapshot(style), slot: slot) === withWarning)
        }
    }
}
