#if TESTING
import Foundation

private struct AppMainFailure: Error { let message: String }

// Overrides SwiftUI.App.main in this target, so @main never starts an application.
extension MeetingRecorderApp {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        let selected = ProcessInfo.processInfo.environment["LISTENER_ONLY_TEST"]
        let resultPath = ProcessInfo.processInfo.environment["LISTENER_TEST_RESULT"]
        let fixtures = FileManager.default.temporaryDirectory.appendingPathComponent("listener-app-main-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixtures) }
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw AppMainFailure(message: message) }
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(2)
            while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
            try expect(condition(), "Expected lifecycle event did not arrive")
        }
        var count = 0
        func test(_ name: String, _ body: () async throws -> Void) async throws {
            if let selected, selected != name { return }
            do {
                try await body()
                if let resultPath {
                    try JSONSerialization.data(withJSONObject: ["test": name, "passed": true])
                        .write(to: URL(fileURLWithPath: resultPath))
                }
                count += 1; print("PASS: \(name)")
            } catch {
                if error is AppMainFailure, let resultPath {
                    try JSONSerialization.data(withJSONObject: ["test": name, "passed": false])
                        .write(to: URL(fileURLWithPath: resultPath))
                }
                throw error
            }
        }
        func setup(_ name: String) -> (MenuModel, StandInSession) {
            NSApplication.shared.reset(); RecorderMenu.quit = nil
            let s = StandInSession()
            let m = MenuModel.testing(root: fixtures.appendingPathComponent(name),
                                      permissions: StandInPermissions(), now: Date.init) { directory, _ in
                s.directory = directory; return s
            }
            MenuModel.appMainModel = m
            return (m, s)
        }
        do {
            try await test("app real delegate waits for save before reply") {
                let (m, s) = setup("delegate-save")
                let step = SuspendedSessionStep()
                await m.start()
                s.onStop = { await step.suspend() }
                defer { step.resume() }
                var savedAtReply = false
                NSApplication.shared.onReply = {
                    savedAtReply = s.state == .finished && s.flushes == 1 && !m.active && !m.busy
                }
                let result = RecorderAppDelegate().applicationShouldTerminate(.shared)
                try expect(result == .terminateLater, "Delegate must defer termination")
                try await waitFor { s.state == .stopping }
                try expect(NSApplication.shared.replies.isEmpty && s.flushes == 0, "Delegate replied before saving")
                step.resume()
                try await waitFor { !m.busy }
                try await waitFor { !NSApplication.shared.replies.isEmpty }
                try expect(NSApplication.shared.replies == [true] && savedAtReply && s.stops == 1 && s.requests == 1,
                           "Delegate dropped its reply or replied before saving finished")
            }
            try await test("app real delegate overlapping termination replies once") {
                let (m, s) = setup("delegate-double-quit")
                let step = SuspendedSessionStep(), delegate = RecorderAppDelegate()
                await m.start()
                s.onStop = { await step.suspend() }
                defer { step.resume() }
                let first = delegate.applicationShouldTerminate(.shared)
                try await waitFor { s.state == .stopping }
                let second = delegate.applicationShouldTerminate(.shared)
                try expect(first == .terminateLater && second == .terminateLater && NSApplication.shared.replies.isEmpty,
                           "Repeated delegate termination replied before saving")
                step.resume()
                try await waitFor { !NSApplication.shared.replies.isEmpty }
                _ = delegate.applicationShouldTerminate(.shared)
                // Drain tasks spawned by overlapping callbacks before counting replies.
                for _ in 0..<10 { await Task.yield() }
                try expect(NSApplication.shared.replies == [true] && s.stops == 1 && s.flushes == 1 && !m.busy,
                           "Repeated delegate termination replied or saved more than once")
            }
            try await test("app real Quit stays available while busy") {
                for starting in [true, false] {
                    let (m, s) = setup(starting ? "quit-starting" : "quit-saving")
                    let step = SuspendedSessionStep()
                    if !starting { await m.start() }
                    if starting { s.onStart = { await step.suspend() } }
                    else { s.onStop = { await step.suspend() } }
                    let pending = Task { if starting { await m.start() } else { await m.stop() } }
                    await step.waitUntilSuspended()
                    defer { step.resume() }
                    var savedAtReply = false
                    NSApplication.shared.onReply = {
                        savedAtReply = s.state == .finished && s.flushes == 1 && !m.active && !m.busy
                    }
                    _ = MeetingRecorderApp().body
                    guard let quit = RecorderMenu.quit else { throw AppMainFailure(message: "Menu did not receive Quit") }
                    quit()
                    try expect(NSApplication.shared.terminationResults == [.terminateLater],
                               "Busy Quit did not reach the real delegate and defer termination")
                    try await waitFor { m.status == .quitting }
                    try expect(NSApplication.shared.replies.isEmpty && s.flushes == 0, "Busy Quit replied early")
                    step.resume(); await pending.value
                    try await waitFor { !NSApplication.shared.replies.isEmpty }
                    try expect(NSApplication.shared.replies == [true] && savedAtReply && s.stops == 1 && s.requests == 1,
                               "Busy Quit did not save and reply exactly once")
                }
            }
            print("\(count) AppMain tests passed")
        } catch { print("FAIL: \(error)"); exit(1) }
    }
}
#endif
