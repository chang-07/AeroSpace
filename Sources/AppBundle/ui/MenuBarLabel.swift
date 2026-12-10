import Common
import Foundation
import SwiftUI

@MainActor
struct MenuBarLabel: View {
    @Environment(\.colorScheme) var menuColorScheme: ColorScheme
    @EnvironmentObject var viewModel: TrayMenuModel
    let color: Color?
    let style: MenuBarStyle?

    private var finalColor: Color {
        return color ?? (menuColorScheme == .dark ? Color.white : Color.black)
    }

    init(style: MenuBarStyle? = nil, color: Color? = nil) {
        self.style = style
        self.color = color
    }

    var body: some View {
        if #available(macOS 14, *) { // https://github.com/nikitabobko/AeroSpace/issues/1122
            let snapshot = MenuBarLabelSnapshot(
                style: style ?? viewModel.experimentalUISettings.displayStyle,
                color: finalColor,
                viewModel,
            )
            switch renderMenuBarLabel(snapshot, slot: style.map { .stylePreview($0) } ?? .menuBar) {
                // Using scale: 1 results in a blurry image for unknown reasons
                case let cgImage?: Image(cgImage, scale: 2, label: Text(viewModel.trayText))

                // In case image can't be rendered fallback to plain text
                case nil: Text(viewModel.trayText)
            }
        } else { // #macos13 and lower
            Text(viewModel.trayText)
        }
    }
}

/// Everything that the image of the menu bar label depends on, and nothing else.
/// TrayMenuModel changes more often than the label does (e.g. the list of apps in the workspaces menu)
struct MenuBarLabelSnapshot: Hashable {
    let style: MenuBarStyle
    let color: Color
    let lastReloadConfigContainedWarnings: Bool
    /// Text styles only
    let trayText: String
    /// .squares and .i3: all tray items. .i3Ordered: the mode item
    let trayItems: [TrayItem]
    /// .i3: not visible non-empty workspaces. .i3Ordered: all workspaces that are visible or non-empty
    let workspaces: [WorkspaceItem]

    struct WorkspaceItem: Hashable {
        let item: TrayItem
        let isVisible: Bool
    }

    @MainActor init(style: MenuBarStyle, color: Color, _ model: TrayMenuModel) {
        self.style = style
        self.color = color
        lastReloadConfigContainedWarnings = model.lastReloadConfigContainedWarnings
        switch style {
            case .monospacedText, .systemText:
                trayText = model.trayText
                trayItems = []
                workspaces = []
            case .squares:
                trayText = ""
                trayItems = model.trayItems
                workspaces = []
            case .i3:
                trayText = ""
                trayItems = model.trayItems
                workspaces = model.workspaces.filter { !$0.isEffectivelyEmpty && !$0.isVisible }.map {
                    let item = TrayItem(type: .workspace, name: $0.name, isActive: false, hasFullscreenWindows: $0.hasFullscreenWindows)
                    return WorkspaceItem(item: item, isVisible: false)
                }
            case .i3Ordered:
                trayText = ""
                trayItems = model.trayItems.first { $0.type == .mode }.map { [$0] } ?? []
                workspaces = model.workspaces.filter { !$0.isEffectivelyEmpty || $0.isVisible }.map {
                    let item = TrayItem(
                        type: .workspace,
                        name: $0.name,
                        isActive: $0.isFocused,
                        hasFullscreenWindows: $0.hasFullscreenWindows,
                    )
                    return WorkspaceItem(item: item, isVisible: $0.isVisible)
                }
        }
    }
}

/// MenuBarLabel instances that must not share the remembered image
enum MenuBarLabelSlot: Hashable {
    case menuBar
    /// The icons in "Experimental UI Settings" menu
    case stylePreview(MenuBarStyle)
}

@MainActor private var renderedMenuBarLabels: [MenuBarLabelSlot: (snapshot: MenuBarLabelSnapshot, image: CGImage)] = [:]

/// Performance: rendering takes about a millisecond of the main thread, and a new image makes SwiftUI update the status item.
/// Reuse the previous image if nothing that the label shows has changed.
/// Only the last image is remembered on purpose. Things that are not in the snapshot (like system-wide text settings)
/// can affect the rendering. That way a stale image doesn't survive the next change of the label
@MainActor func renderMenuBarLabel(_ snapshot: MenuBarLabelSnapshot, slot: MenuBarLabelSlot) -> CGImage? {
    if let last = renderedMenuBarLabels[slot], last.snapshot == snapshot { return last.image }
    let image = ImageRenderer(content: MenuBarLabelContent(snapshot: snapshot)).cgImage
    renderedMenuBarLabels[slot] = image.map { (snapshot, $0) }
    return image
}

@MainActor
private struct MenuBarLabelContent: View {
    let snapshot: MenuBarLabelSnapshot

    let hStackSpacing = CGFloat(6)
    let itemSize = CGFloat(40)
    let itemBorderSize = CGFloat(3)
    let itemCornerRadius = CGFloat(6)

    private var finalColor: Color { snapshot.color }

    var body: some View {
        return HStack(spacing: hStackSpacing) {
            if snapshot.lastReloadConfigContainedWarnings {
                Image(systemName: "exclamationmark.triangle.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(finalColor)
                    .frame(width: itemSize, height: itemSize)
            }
            switch snapshot.style {
                case .monospacedText: getText(for: .monospaced)
                case .systemText: getText(for: .default)
                case .squares: squares
                case .i3:
                    squares
                    if !snapshot.workspaces.isEmpty {
                        otherWorkspaces(with: snapshot.workspaces)
                    }
                case .i3Ordered:
                    if let modeItem = snapshot.trayItems.first {
                        itemView(for: modeItem)
                        modeSeparator(with: .monospaced)
                    }
                    ForEach(snapshot.workspaces, id: \.item.name) { workspace in
                        itemView(for: workspace.item)
                            .opacity(workspace.isVisible ? 1 : 0.5)
                    }
            }
        }
    }

    private func getText(for design: Font.Design) -> some View {
        Text(snapshot.trayText)
            .font(.system(.largeTitle, design: design))
            .foregroundStyle(finalColor)
    }

    private var squares: some View {
        ForEach(snapshot.trayItems, id: \.id) { item in
            itemView(for: item)
            if item.type == .mode {
                modeSeparator(with: .monospaced)
            }
        }
    }

    private func otherWorkspaces(with otherWorkspaces: [MenuBarLabelSnapshot.WorkspaceItem]) -> some View {
        Group {
            Text("|")
                .font(.system(.largeTitle))
                .foregroundStyle(finalColor)
                .bold()
                .padding(.bottom, 6)
            ForEach(otherWorkspaces, id: \.item.name) { workspace in
                itemView(for: workspace.item)
            }
        }
        .opacity(0.6)
    }

    private func modeSeparator(with design: Font.Design) -> some View {
        Text(":")
            .font(.system(.largeTitle, design: design))
            .foregroundStyle(finalColor)
            .bold()
    }

    @ViewBuilder
    fileprivate func itemView(for item: TrayItem) -> some View {
        let view = itemSubView(for: item)
        if item.hasFullscreenWindows {
            let strokeStyle = StrokeStyle(lineWidth: 2, lineCap: .square, lineJoin: .miter, miterLimit: 10, dash: [10, 5], dashPhase: 3)
            view
                .padding(4)
                .overlay {
                    RoundedRectangle(cornerRadius: itemCornerRadius, style: .continuous)
                        .strokeBorder(finalColor, style: strokeStyle)
                }
        } else {
            view
        }
    }

    @ViewBuilder
    fileprivate func itemSubView(for item: TrayItem) -> some View {
        // If workspace name contains emojis we use the plain emoji in text to avoid visibility issues scaling the emoji to fit the squares
        if item.name.containsEmoji() {
            Text(item.name)
                .font(.system(.largeTitle))
                .foregroundStyle(finalColor)
                .frame(height: itemSize)
        } else {
            if let imageName = item.systemImageName {
                Image(systemName: imageName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(finalColor)
                    .frame(width: itemSize, height: itemSize)
            } else {
                let text = Text(item.name)
                    .font(.system(.largeTitle))
                    .bold()
                    .padding(.horizontal, itemBorderSize * 2)
                    .frame(height: itemSize)
                if item.isActive {
                    ZStack {
                        text.background {
                            RoundedRectangle(cornerRadius: itemCornerRadius, style: .circular)
                        }
                        text.blendMode(.destinationOut)
                    }
                    .compositingGroup()
                    .foregroundStyle(finalColor)
                    .frame(height: itemSize)
                } else {
                    text.background {
                        RoundedRectangle(cornerRadius: itemCornerRadius, style: .continuous)
                            .strokeBorder(lineWidth: itemBorderSize)
                    }
                    .foregroundStyle(finalColor)
                    .frame(height: itemSize)
                }
            }
        }
    }
}

extension String {
    fileprivate func containsEmoji() -> Bool {
        unicodeScalars.contains { $0.properties.isEmoji && $0.properties.isEmojiPresentation }
    }
}
