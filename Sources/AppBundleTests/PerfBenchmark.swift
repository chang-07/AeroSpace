@testable import AppBundle
import Common
import Foundation
import SwiftUI
import Testing

/// Micro-benchmarks for the CPU side of the tree model hot paths (no real AX calls).
/// The suite is disabled by default. It doesn't assert on timings, it only prints them.
///
///     AEROSPACE_BENCH=1 swift test -c release -Xswiftc -enable-testing --filter PerfBenchmark
///
/// Every line of the output looks like: `BENCH <name>: <microseconds per operation> us/op`
@MainActor
@Suite(.serializedGlobally, .enabled(if: ProcessInfo.processInfo.environment["AEROSPACE_BENCH"] != nil))
struct PerfBenchmark {
    private static let workspaceCount = 10
    private static let windowsPerWorkspace = 6

    init() {
        setUpWorkspacesForTests()
        _prevFocusedWorkspaceName = nil
        var id: UInt64 = 1
        for w in 1 ... Self.workspaceCount {
            let workspace = Workspace.get(byName: String(w))
            for _ in 0 ..< Self.windowsPerWorkspace {
                TestWindow.new(id: OpaqueWindowId(id), parent: workspace.rootTilingContainer)
                id += 1
            }
            // One floating window per workspace
            TestWindow.new(id: OpaqueWindowId(id), parent: workspace.floatingWindowsContainer)
            id += 1
        }
        check(Workspace.get(byName: "1").focusWorkspace())
    }

    private func bench(_ name: String, iterations: Int, _ body: (Int) async -> ()) async {
        for i in 0 ..< min(iterations, 200) { await body(i) } // warm up
        var best = Duration.seconds(1_000_000)
        for _ in 0 ..< 5 {
            let start = ContinuousClock.now
            for i in 0 ..< iterations { await body(i) }
            best = min(best, ContinuousClock.now - start)
        }
        let usPerOp = Double(best.components.seconds) * 1e6 / Double(iterations) +
            Double(best.components.attoseconds) / 1e12 / Double(iterations)
        print("BENCH \(name): \((usPerOp * 1000).rounded() / 1000) us/op")
    }

    /// What the server does around every command that comes from a key binding or the CLI (without AX calls)
    private func session(_ command: Shell<any Command>) async {
        await refreshModel_nonCancellable()
        await command.run(.defaultEnv, .emptyStdin) // Calls refreshModel_nonCancellable after the command
        await refreshModel_nonCancellable()
        updateTrayText()
    }

    @Test func workspaceSwitch() async {
        let commands = (1 ... Self.workspaceCount).map { parseCommand("workspace \($0)").cmdOrDie }
        await bench("workspace-switch-session", iterations: 2000) { i in
            await session(commands[(i + 1) % commands.count])
        }
    }

    @Test func focusWindow() async {
        let right = parseCommand("focus --boundaries-action wrap-around-the-workspace right").cmdOrDie
        await bench("focus-right-session", iterations: 2000) { _ in
            await session(right)
        }
    }

    @Test func moveNodeToWorkspace() async {
        let commands = (1 ... Self.workspaceCount).map { parseCommand("move-node-to-workspace --focus-follows-window \($0)").cmdOrDie }
        await bench("move-node-to-workspace-session", iterations: 2000) { i in
            await session(commands[(i + 1) % commands.count])
        }
    }

    @Test func moveWindowInsideWorkspace() async {
        let right = parseCommand("move right").cmdOrDie
        let left = parseCommand("move left").cmdOrDie
        await bench("move-left-right-session", iterations: 2000) { i in
            await session(i % 2 == 0 ? right : left)
        }
    }

    @Test func listWindowsAll() async {
        let list = parseCommand("list-windows --all").cmdOrDie
        await bench("list-windows-all-session", iterations: 500) { _ in
            await session(list)
        }
    }

    @Test func listWorkspacesFocused() async {
        let list = parseCommand("list-workspaces --focused").cmdOrDie
        await bench("list-workspaces-focused-session", iterations: 2000) { _ in
            await session(list)
        }
    }

    @Test func refreshModelOnly() async {
        await bench("refresh-model", iterations: 2000) { _ in
            await refreshModel_nonCancellable()
        }
    }

    @Test func rawRebind() async {
        let a = Workspace.get(byName: "1").rootTilingContainer
        let b = Workspace.get(byName: "2").rootTilingContainer
        let window = a.children.first.orDie()
        await bench("raw-rebind", iterations: 5000) { i in
            window.bind(to: i % 2 == 0 ? b : a, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        }
    }

    @Test func globalFocusGetter() async {
        await bench("global-focus-getter", iterations: 20000) { _ in
            _ = globalFocus
        }
    }

    @Test func workspaceAll() async {
        await bench("workspace-all", iterations: 20000) { _ in
            _ = Workspace.all
        }
    }

    @Test func parseCommandBench() async {
        await bench("parse-command", iterations: 5000) { _ in
            _ = parseCommand("move-node-to-workspace --focus-follows-window 3")
        }
    }

    @Test func parseDefaultConfig() async throws {
        let toml = try String(contentsOf: projectRoot.appending(path: "docs/config-examples/default-config.toml"), encoding: .utf8)
        await bench("parse-default-config", iterations: 100) { _ in
            _ = parseConfig(toml)
        }
    }

    /// The tray model update that runs at the end of every refresh session. Nothing changes between the iterations
    @Test func trayUpdate() async {
        await bench("tray-update", iterations: 20000) { _ in
            updateTrayText()
        }
    }

    /// "render": the label has changed and needs a new image. "unchanged": TrayMenuModel has changed, but the label hasn't
    @Test func trayLabelRender() async {
        updateTrayText()
        for style in MenuBarStyle.allCases {
            let slot = MenuBarLabelSlot.stylePreview(style)
            let black = MenuBarLabelSnapshot(style: style, color: .black, TrayMenuModel.shared)
            let white = MenuBarLabelSnapshot(style: style, color: .white, TrayMenuModel.shared)
            await bench("tray-label-render-\(style.rawValue)", iterations: 100) { i in
                _ = renderMenuBarLabel(i % 2 == 0 ? black : white, slot: slot)
            }
            await bench("tray-label-unchanged-\(style.rawValue)", iterations: 20000) { _ in
                _ = renderMenuBarLabel(black, slot: slot)
            }
        }
    }
}
