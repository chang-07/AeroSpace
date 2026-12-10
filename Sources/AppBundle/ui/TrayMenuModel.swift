import AppKit
import Common

public final class TrayMenuModel: ObservableObject {
    @MainActor public static let shared = TrayMenuModel()

    private init() {}

    @Published var trayText: String = ""
    @Published var trayItems: [TrayItem] = []
    /// Is "layouting" enabled
    @Published var isEnabled: Bool = true
    @Published var workspaces: [WorkspaceViewModel] = []
    /// The menu shows the editor in the title of the "Open config" button. The property is not read by the views:
    /// its only purpose is to invalidate the menu when the editor changes (the menu is no longer invalidated in
    /// every refresh session)
    @Published var textEditorToOpenConfig: URL? = nil
    @Published var experimentalUISettings: ExperimentalUISettings = ExperimentalUISettings()
    @Published var sponsorshipMessage: String = sponsorshipPrompts.randomElement().orDie()
    @Published var lastReloadConfigContainedWarnings: Bool = false
    @Published var axPermissionStatus: AxPermissionStatus = .waitingWithPrompt
}

enum AxPermissionStatus: Equatable {
    case granted
    case waiting
    case waitingWithPrompt
}

@MainActor func updateTrayText() {
    let sortedMonitors = globalSortedMonitorInfos
    let focusedWorkspace = globalFocus.workspace
    let modeLetter = activeMode?.takeIf { $0 != mainModeId }?.first.map { $0.uppercased() }
    // Resolve the visible workspaces before Workspace.all, because visibleWorkspace can create a stub workspace
    let visibleWorkspaces = sortedMonitors.map(\.visibleWorkspace)
    // Performance: updateTrayText is called in every refresh session. Walk the tree of every workspace only once
    var summaries: [ObjectIdentifier: WorkspaceWindowsSummary] = [:]
    func summary(of workspace: Workspace) -> WorkspaceWindowsSummary {
        let id = ObjectIdentifier(workspace)
        if let existing = summaries[id] { return existing }
        var result = WorkspaceWindowsSummary()
        result.visit(workspace)
        summaries[id] = result
        return result
    }

    var trayText = modeLetter.map { "(\($0)) " } ?? ""
    var items: [TrayItem] = []
    items.reserveCapacity(visibleWorkspaces.count + 1)
    if let modeLetter {
        items.append(TrayItem(type: .mode, name: modeLetter, isActive: true, hasFullscreenWindows: false))
    }
    for (index, workspace) in visibleWorkspaces.enumerated() {
        let hasFullscreenWindows = summary(of: workspace).hasFullscreenWindows
        let isFocused = workspace == focusedWorkspace
        if index != 0 { trayText += " │ " }
        if isFocused && visibleWorkspaces.count > 1 { trayText += "*" }
        trayText += hasFullscreenWindows ? "[\(workspace.name)]" : workspace.name
        items.append(TrayItem(type: .workspace, name: workspace.name, isActive: isFocused, hasFullscreenWindows: hasFullscreenWindows))
    }
    let workspaces = Workspace.all.map { workspace in
        let summary = summary(of: workspace)
        let isVisible = workspace.isVisible
        let dash = " - "
        let suffix = switch true {
            case !summary.appNames.isEmpty: dash + summary.appNames.sorted().joinTruncating(separator: ", ", length: 25)
            case isVisible: dash + workspace.workspaceMonitorInfo.name
            default: ""
        }
        return WorkspaceViewModel(
            name: workspace.name,
            suffix: suffix,
            isFocused: focusedWorkspace == workspace,
            isEffectivelyEmpty: !summary.hasWindows,
            isVisible: isVisible,
            hasFullscreenWindows: summary.hasFullscreenWindows,
        )
    }
    // Performance: updateTrayText is called in every refresh session, but the values rarely change.
    // Every assignment to @Published property (even with the same value) invalidates and re-renders SwiftUI menu bar views
    let model = TrayMenuModel.shared
    if model.trayText != trayText { model.trayText = trayText }
    if model.workspaces != workspaces { model.workspaces = workspaces }
    if model.trayItems != items { model.trayItems = items }
    let textEditor = textEditorToOpenConfigResolver()
    if model.textEditorToOpenConfig != textEditor { model.textEditorToOpenConfig = textEditor }
}

/// Unit tests must not depend on the apps and the config files of the machine
@MainActor var textEditorToOpenConfigResolver: @MainActor () -> URL? = { isUnitTest ? nil : getTextEditorToOpenConfig() }

private struct WorkspaceWindowsSummary {
    var hasWindows: Bool = false
    var hasFullscreenWindows: Bool = false
    var appNames: Set<String> = []
    private var visitedApps: [ObjectIdentifier] = []

    @MainActor mutating func visit(_ node: TreeNode) {
        if let window = node as? Window {
            hasWindows = true
            if window.isFullscreen { hasFullscreenWindows = true }
            // Ask every app for its name only once.
            // nameForTrayMenu: MacApp.name is an XPC round trip to launchservicesd per app per session
            let app = ObjectIdentifier(window.app)
            if !visitedApps.contains(app) {
                visitedApps.append(app)
                if let name = window.app.nameForTrayMenu, !name.isEmpty { appNames.insert(name) }
            }
        }
        for child in node.children {
            visit(child)
        }
    }
}

struct WorkspaceViewModel: Hashable {
    let name: String
    let suffix: String
    let isFocused: Bool
    let isEffectivelyEmpty: Bool
    let isVisible: Bool
    let hasFullscreenWindows: Bool
}

enum TrayItemType: String, Hashable {
    case mode
    case workspace
}

private let validLetters = "A" ... "Z"

struct TrayItem: Hashable, Identifiable {
    let type: TrayItemType
    let name: String
    let isActive: Bool
    let hasFullscreenWindows: Bool
    var systemImageName: String? {
        // System image type is only valid for numbers 0 to 50 and single capital char workspace name
        switch Int(name) {
            case let number?: if !(0 ... 50).contains(number) { return nil }
            case nil where name.count == 1: if !validLetters.contains(name) { return nil }
            default: return nil
        }
        let lowercasedName = name.lowercased()
        return switch type {
            case .mode: "\(lowercasedName).circle"
            case .workspace where isActive: "\(lowercasedName).square.fill"
            case .workspace: "\(lowercasedName).square"
        }
    }
    var id: String {
        return type.rawValue + name
    }
}
