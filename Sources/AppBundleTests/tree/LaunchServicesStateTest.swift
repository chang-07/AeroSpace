@testable import AppBundle
import Foundation
import Testing

struct LaunchServicesAppStateCacheTest {
    @Test func testInitialStateIsAliveVisibleAndUnnamed() {
        let cache = LaunchServicesAppStateCache()
        #expect(cache.state == LaunchServicesAppState(isTerminated: false, isHidden: false, localizedName: nil))
    }

    @Test func testUpdateStoresTheStateAndReportsChanges() {
        var cache = LaunchServicesAppStateCache()
        let state = LaunchServicesAppState(isTerminated: false, isHidden: true, localizedName: "Foo")
        let isFirstChange = cache.update(state)
        #expect(isFirstChange)
        #expect(cache.state == state)
        let isSecondChange = cache.update(state)
        #expect(!isSecondChange) // The same state is not a change
        #expect(cache.state == state)
    }

    @Test func testEveryPropertyIsAChange() {
        let base = LaunchServicesAppState(isTerminated: false, isHidden: false, localizedName: "Foo")
        var changes: [LaunchServicesAppState] = [base, base, base, base]
        changes[0].isTerminated = true
        changes[1].isHidden = true
        changes[2].localizedName = "Bar"
        changes[3].localizedName = nil
        for change in changes {
            var cache = LaunchServicesAppStateCache()
            cache.update(base)
            let isChange = cache.update(change)
            #expect(isChange)
            #expect(cache.state == change)
        }
    }

    @Test func testHiddenStateFollowsTheLastRead() {
        var cache = LaunchServicesAppStateCache()
        let isHideChange = cache.update(LaunchServicesAppState(isHidden: true))
        #expect(isHideChange)
        #expect(cache.state.isHidden)
        let isUnhideChange = cache.update(LaunchServicesAppState(isHidden: false))
        #expect(isUnhideChange)
        #expect(!cache.state.isHidden)
    }

    @Test func testTerminatedAppIsNeverResurrected() {
        var cache = LaunchServicesAppStateCache()
        let isTerminationChange = cache.update(LaunchServicesAppState(isTerminated: true, localizedName: "Foo"))
        #expect(isTerminationChange)
        let isResurrectionChange = cache.update(LaunchServicesAppState(isTerminated: false, localizedName: "Foo"))
        #expect(!isResurrectionChange)
        #expect(cache.state.isTerminated)
        // The other properties are still updated
        let isHiddenChange = cache.update(LaunchServicesAppState(isTerminated: false, isHidden: true, localizedName: "Foo"))
        #expect(isHiddenChange)
        #expect(cache.state == LaunchServicesAppState(isTerminated: true, isHidden: true, localizedName: "Foo"))
    }

    @Test func testCachedNameIsNotReadAgain() {
        var cache = LaunchServicesAppStateCache()
        cache.update(LaunchServicesAppState(localizedName: "Foo"))
        var reads = 0
        let name = cache.name { reads += 1; return "Bar" }
        #expect(name == "Foo")
        #expect(reads == 0)
    }

    @Test func testMissingNameIsReadOnEveryCallUntilItExists() {
        for missing in [nil, ""] as [String?] {
            var cache = LaunchServicesAppStateCache()
            cache.update(LaunchServicesAppState(localizedName: missing))
            var reads = 0
            let stillNil = cache.name { reads += 1; return nil }
            #expect(stillNil == nil)
            let stillEmpty = cache.name { reads += 1; return "" }
            #expect(stillEmpty?.isEmpty == true)
            #expect(reads == 2)
            let firstName = cache.name { reads += 1; return "Foo" }
            #expect(firstName == "Foo")
            #expect(reads == 3)
            #expect(cache.state.localizedName == "Foo")
            let cachedName = cache.name { reads += 1; return "Bar" }
            #expect(cachedName == "Foo")
            #expect(reads == 3)
        }
    }

    @Test func testNameReadIsVisibleToTheNextUpdateAsNoChange() {
        var cache = LaunchServicesAppStateCache()
        cache.update(LaunchServicesAppState(localizedName: nil))
        _ = cache.name { "Foo" }
        let isFooChange = cache.update(LaunchServicesAppState(localizedName: "Foo"))
        #expect(!isFooChange)
        let isBarChange = cache.update(LaunchServicesAppState(localizedName: "Bar"))
        #expect(isBarChange)
        let name = cache.name { "Baz" }
        #expect(name == "Bar")
    }
}

/// The tests use real child processes without windows (/bin/sleep, /usr/bin/true)
@MainActor
struct ProcessExitWatcherTest {
    private func spawn(_ path: String, _ args: [String] = []) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = args
        try process.run()
        return process
    }

    private func waitForExitEvent(_ watcher: ProcessExitWatcher, _ timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !watcher.hasExited && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        return watcher.hasExited
    }

    @Test func testAliveProcessHasNotExited() async throws {
        let process = try spawn("/bin/sleep", ["60"])
        defer { process.terminate() }
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        #expect(try await !waitForExitEvent(watcher, .milliseconds(200)))
        watcher.cancel()
    }

    @Test func testExitOfTheProcessIsReported() async throws {
        let process = try spawn("/bin/sleep", ["60"])
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        #expect(!watcher.hasExited)
        kill(process.processIdentifier, SIGKILL)
        #expect(try await waitForExitEvent(watcher, .seconds(10)))
        watcher.cancel() // Cancellation after the event is safe
        #expect(watcher.hasExited)
    }

    @Test func testProcessThatIsAlreadyDeadIsReported() async throws {
        let process = try spawn("/usr/bin/true")
        process.waitUntilExit()
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        #expect(try await waitForExitEvent(watcher, .seconds(10)))
    }

    @Test func testCancelledWatcherReportsNothing() async throws {
        let process = try spawn("/bin/sleep", ["60"])
        let watcher = ProcessExitWatcher(pid: process.processIdentifier)
        watcher.cancel()
        watcher.cancel()
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        #expect(try await !waitForExitEvent(watcher, .milliseconds(300)))
    }
}
