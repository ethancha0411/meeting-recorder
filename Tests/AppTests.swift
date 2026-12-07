#if TESTING
import Foundation
import AVFoundation

@MainActor func appTests(_ test: (String, () async throws -> Void) async throws -> Void, fixtures: URL) async throws {
    let fixtures = fixtures.resolvingSymlinksInPath()
    func setup(_ name: String) -> (MenuModel, StandInPermissions, StandInSession, TestClock) {
        let p = StandInPermissions(), s = StandInSession(), clock = TestClock()
        let model = MenuModel.testing(root: fixtures.appendingPathComponent(name), permissions: p, now: { clock.date }) { directory, _ in
            s.directory = directory; return s
        }
        return (model, p, s, clock)
    }
    @MainActor func setupAudio(_ name: String) async throws -> (MenuModel, RecordingSession, SessionAudioStandIn, TestClock) {
        let permissions = StandInPermissions(), clock = TestClock()
        var session: RecordingSession?
        var audio: SessionAudioStandIn?
        let model = MenuModel.testing(root: fixtures.appendingPathComponent(name), permissions: permissions, now: { clock.date }) { directory, permissions in
            let value = RecordingSession(directory: directory, permissions: permissions)
            value.makeCaptureForTest = { recording in
                let source = SessionAudioStandIn(recording); audio = source; return source
            }
            session = value; return value
        }
        await model.start()
        guard let session, let audio else { throw TestFailure(message: "Missing session or audio source") }
        return (model, session, audio, clock)
    }
    @MainActor func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(1)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        try expect(condition(), "Quit did not reach the expected state before the test deadline")
    }
    @MainActor func waitForClockPolls(_ clock: TestClock) async throws {
        // Observe two actual timer turns at the new time, even on a slow machine.
        // An early timeout also fails here because its timer stops polling.
        let reads = clock.reads
        try await waitFor { clock.reads >= reads + 2 }
    }
    let deadlineMargin: TimeInterval = 0.01
    try await test("app permission quit deadline releases waiters without starting") {
        for screen in [false, true] {
            for returnsAtDeadline in [false, true] {
                let (m, p, s, clock) = setup("permission-deadline-\(screen)-\(returnsAtDeadline)")
                let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
                p.value = Permissions(screen: !screen, microphone: screen, device: true)
                p.grantOnRequest = true
                p.onRequest = { await step.suspend() }
                let start = Task { await m.start() }
                await step.waitUntilSuspended()
                defer { step.resume() }
                let quit = Task { await lifecycle.terminate(m) }
                try await waitFor { m.quitStateForTest.waiters == 1 }
                clock.advance(QuitWaitLimits.permissionRequest - deadlineMargin)
                try await waitForClockPolls(clock)
                try expect(lifecycle.replies.isEmpty && m.busy, "Permission wait ended before three seconds")
                clock.advance(2 * deadlineMargin)
                // Also check a grant arriving past the deadline before the timer gets its next turn.
                if returnsAtDeadline { step.resume(); await start.value }
                // Otherwise requestMissing still ignores cancellation when the reply arrives.
                try await waitFor { lifecycle.replies == [true] }
                try expect(!m.busy && !m.active && m.quitStateForTest.waiters == 0 &&
                           m.quitStateForTest.failure == .capture && s.starts == 0 && m.status == .quitting,
                           "Permission timeout kept busy/waiters, lost its typed error, or started capture")
                await quit.value
                step.resume(); await start.value
                try expect(!m.active && !m.busy && s.starts == 0 && lifecycle.replies == [true],
                           "Late permission grant started recording after quit")
            }
        }
    }
    try await test("app permission grant past quit deadline is rejected before timer runs") {
        for screen in [false, true] {
            let (m, p, s, clock) = setup("late-grant-before-timer-\(screen)")
            let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
            p.value = Permissions(screen: !screen, microphone: screen, device: true)
            p.grantOnRequest = true
            p.onRequest = {
                await step.suspend()
                // No suspension between this advance and requestMissing returning to Start.
                // The permission timer cannot expire the wait before Start checks the grant.
                clock.advance(QuitWaitLimits.permissionRequest + deadlineMargin)
            }
            let start = Task { await m.start() }
            await step.waitUntilSuspended()
            defer { step.resume() }
            let quit = Task { await lifecycle.terminate(m) }
            try await waitFor { m.quitStateForTest.waiters == 1 }
            step.resume(); await start.value
            try expect(s.starts == 0 && !m.active && !m.busy && m.quitStateForTest.failure == .capture,
                       "Start accepted a grant past the deadline before the permission timer ran")
            try await waitFor { lifecycle.replies == [true] }
            await quit.value
        }
    }
    try await test("app hung source quit deadline finalizes and keeps first error") {
        for first in [CaptureError.Kind?.none, .noSamples] {
            for alreadyStopping in [false, true] {
                let (m, session, audio, clock) = try await setupAudio("hung-stop-\(String(describing: first))-\(alreadyStopping)")
                let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
                // One source ignores cancellation; the other ends only when cancelled.
                if alreadyStopping {
                    audio.onStop = { try await Task.sleep(nanoseconds: UInt64.max / 2) }
                } else { audio.onStop = { await step.suspend() } }
                if let first { audio.recording.fail(CaptureError("Opaque earlier failure", kind: first)) }
                let stop = alreadyStopping ? Task { await m.stop() } : nil
                if alreadyStopping { try await waitFor { audio.stops == 1 } }
                let quit = Task { await lifecycle.terminate(m) }
                try await waitFor { audio.stops == 1 && m.status == .quitting }
                defer { step.resume() }
                clock.advance(QuitWaitLimits.captureSourceStop - deadlineMargin)
                try await waitForClockPolls(clock)
                try expect(lifecycle.replies.isEmpty && m.busy, "Source wait ended before three seconds")
                clock.advance(2 * deadlineMargin)
                try await waitFor { lifecycle.replies == [true] }
                try expect(session.state == .failed && session.firstError?.kind == (first ?? .capture) &&
                           m.quitStateForTest.failure == (first ?? .capture) && !m.busy && !m.active &&
                           m.quitStateForTest.waiters == 0 && audio.stops == 1,
                           "Source timeout lost its first error, reply, or idle state")
                for name in ["me.wav", "them.wav"] {
                    let file = try AVAudioFile(forReading: audio.recording.directory.appendingPathComponent(name))
                    try expect(file.length == 4800, "Hung stop skipped converter finish")
                }
                let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
                buffer.frameLength = 1
                try expect(audio.recording.probeClosed(buffer), "Hung stop left a writer open")
                step.resume(); await quit.value; await stop?.value
                try expect(lifecycle.replies == [true], "Late source completion replied again")
            }
        }
    }
    try await test("CLI stop outlasts app source deadline and finishes cleanly") {
        let session = RecordingSession(directory: fixtures.appendingPathComponent("cli-untimed-stop"),
                                       permissions: Permissions(screen: true, microphone: true, device: true))
        var source: SessionAudioStandIn?
        session.makeCaptureForTest = { recording in
            let audio = SessionAudioStandIn(recording); source = audio; return audio
        }
        // Use the same start/stop entry points as Main, without MenuModel or an app clock.
        try await session.start()
        guard let source else { throw TestFailure(message: "Missing CLI stand-in source") }
        let step = SuspendedSessionStep()
        source.onStop = { await step.suspend() }
        let stop = Task {
            do { try await session.stop(); return true }
            catch { return false }
        }
        await step.waitUntilSuspended()
        defer { step.resume() }
        try await Task.sleep(nanoseconds: UInt64((QuitWaitLimits.captureSourceStop + 0.1) * 1_000_000_000))
        step.resume()
        let cleanStop = await stop.value
        try expect(cleanStop && session.state == .finished && session.firstError == nil && source.stops == 1,
                   "CLI stop acquired the app time limit or failed after a slow source stop")
    }
    try await test("app capture setup quit deadline finalizes before late Start returns") {
        for afterPermission in [false, true] {
            let clock = TestClock(), step = SuspendedSessionStep(), permissionStep = SuspendedSessionStep()
            let lifecycle = StandInLifecycleReply(), permissions = StandInPermissions()
            if afterPermission {
                permissions.value = Permissions(screen: true, microphone: false, device: true)
                permissions.grantOnRequest = true
                permissions.onRequest = { await permissionStep.suspend() }
            }
            var session: RecordingSession?
            var source: SessionAudioStandIn?
            let m = MenuModel.testing(root: fixtures.appendingPathComponent("hung-capture-start-\(afterPermission)"),
                                      permissions: permissions, now: { clock.date }) { directory, permissions in
                let value = RecordingSession(directory: directory, permissions: permissions)
                value.makeCaptureForTest = { recording in
                    let audio = SessionAudioStandIn(recording)
                    audio.onStart = { await step.suspend() }
                    source = audio; return audio
                }
                session = value; return value
            }
            let start = Task { await m.start() }
            if afterPermission { await permissionStep.waitUntilSuspended() }
            else { await step.waitUntilSuspended() }
            defer { step.resume(); permissionStep.resume() }
            let quit = Task { await lifecycle.terminate(m) }
            try await waitFor { m.quitStateForTest.waiters == 1 }
            if afterPermission {
                let beforeGrant = QuitWaitLimits.permissionRequest * 2 / 3
                clock.advance(beforeGrant)
                permissionStep.resume()
                await step.waitUntilSuspended()
                clock.advance(QuitWaitLimits.permissionRequest - beforeGrant + deadlineMargin)
            } else { clock.advance(QuitWaitLimits.permissionRequest + deadlineMargin) }
            try await waitFor { lifecycle.replies == [true] }
            try expect(session?.state == .failed && session?.firstError?.kind == .capture &&
                       !m.active && !m.busy && m.quitStateForTest.waiters == 0 && m.recent.count == 1,
                       "Hung capture setup blocked quit or skipped finalizing files")
            step.resume()
            try await waitFor { source?.stops == 2 }
            await start.value; await quit.value
            try expect(lifecycle.replies == [true] && !m.active && !m.busy,
                       "Late capture setup restarted recording or replied again")
        }
    }
    try await test("app failed Start cleanup has a quit source deadline") {
        let clock = TestClock(), step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
        var session: RecordingSession?
        var source: SessionAudioStandIn?
        let m = MenuModel.testing(root: fixtures.appendingPathComponent("failed-start-hung-stop"),
                                  permissions: StandInPermissions(), now: { clock.date }) { directory, permissions in
            let value = RecordingSession(directory: directory, permissions: permissions)
            value.makeCaptureForTest = { recording in
                let audio = SessionAudioStandIn(recording)
                audio.failOnStart = .arguments
                audio.onStop = { await step.suspend() }
                source = audio; return audio
            }
            session = value; return value
        }
        let start = Task { await m.start() }
        await step.waitUntilSuspended()
        defer { step.resume() }
        let quit = Task { await lifecycle.terminate(m) }
        try await waitFor { m.quitStateForTest.waiters == 1 }
        clock.advance(QuitWaitLimits.captureSourceStop + deadlineMargin)
        try await waitFor { lifecycle.replies == [true] }
        try expect(session?.state == .failed && session?.firstError?.kind == .arguments &&
                   source?.stops == 1 && !m.busy && !m.active && m.recent.count == 1,
                   "Failed Start cleanup hung or lost the first error and saved files")
        step.resume(); await start.value; await quit.value
    }
    try await test("app overlapping termination replies once and saves once") {
        let (m, _, s, _) = setup("double-quit")
        let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
        await m.start()
        s.onStop = { await step.suspend() }
        let first = Task { await lifecycle.terminate(m) }
        await step.waitUntilSuspended()
        defer { step.resume() }
        let second = Task { await lifecycle.terminate(m) }
        await Task.yield()
        try expect(lifecycle.replies.isEmpty && s.stops == 1, "Second quit replied before saving")
        step.resume(); await first.value; await second.value
        await lifecycle.terminate(m)
        try expect(lifecycle.replies == [true] && s.stops == 1 && s.flushes == 1 && !m.busy,
                   "Repeated quit replied or finished more than once")
    }
    try await test("app Ready and missing permission statuses") {
        let (m, p, _, _) = setup("statuses")
        try expect(m.status == .ready && m.status.message == "Ready", "Expected ready")
        for (value, status) in [
            (Permissions(screen: false, microphone: true, device: true), MenuStatus.needsScreen),
            (Permissions(screen: true, microphone: false, device: true), .needsMicrophone),
            (Permissions(screen: false, microphone: false, device: true), .needsBoth),
            (Permissions(screen: true, microphone: true, device: false), .noMicrophone)
        ] {
            p.value = value; m.refresh()
            try expect(m.status == status, "Wrong permission/device status")
        }
    }
    try await test("app permissions are requested only on Start") {
        let p = StandInPermissions(), s = StandInSession(), clock = TestClock()
        p.value = Permissions(screen: false, microphone: false, device: true)
        let m = MenuModel.testing(root: fixtures.appendingPathComponent("permissions"), permissions: p, now: { clock.date }) { _, _ in s }
        m.refresh(); m.refresh()
        // The assertion also catches an async launch request: yield before observing calls.
        await Task.yield()
        try expect(p.requests.isEmpty, "Launch/refresh requested permission")
        await m.start()
        try expect(p.requests.count == 1 && !p.requests[0].screen && !p.requests[0].microphone && s.starts == 0, "Start must request missing permissions before capture")
        p.grantOnRequest = true
        await m.start()
        try expect(p.requests.count == 2 && s.starts == 1 && m.active, "Granted permission did not start")
        await m.stop()
        m.refresh(); await m.start()
        try expect(p.requests.count == 2, "Ready Start requested permission")
        await m.stop()
        for value in [Permissions(screen: false, microphone: true, device: true), Permissions(screen: true, microphone: false, device: true)] {
            p.grantOnRequest = false; p.value = value
            let count = p.requests.count
            m.refresh(); await m.start()
            try expect(p.requests.count == count + 1 && p.requests.last!.screen == value.screen && p.requests.last!.microphone == value.microphone, "Missing permission request was lost")
        }
        p.value = Permissions(screen: true, microphone: true, device: false)
        let count = p.requests.count
        await m.start()
        try expect(m.status == .noMicrophone && p.requests.count == count, "No device must not request permission")
    }
    try await test("app Start Stop and advancing timer") {
        let (m, _, s, clock) = setup("timer")
        await m.start()
        try expect(m.active && m.status == .recording && s.starts == 1, "Start did not record")
        clock.advance(42); await m.tick()
        try expect(m.elapsed == 42 && durationLabel(m.elapsed) == "00:42", "Timer did not advance")
        clock.advance(3600); await m.tick()
        try expect(durationLabel(m.elapsed) == "1:00:42", "Hour timer incorrect")
        await m.stop()
        try expect(!m.active && m.status == .ready && s.stops == 1 && s.requests == 1, "Stop did not finish")
        try expect(m.recent.count == 1 && m.recent[0].directory.resolvingSymlinksInPath() == s.directory?.resolvingSymlinksInPath() && abs(m.recent[0].duration - 0.1) < 0.001, "Stopped recording missing or wrong length: recent=\(m.recent.map { ($0.directory.path, $0.duration) }), expected=\(s.directory?.path ?? "none")")
    }
    try await test("app ignores duplicate Start and idle Stop") {
        let (m, _, s, _) = setup("duplicates")
        await m.stop()
        try expect(s.state == .idle && s.starts == 0 && s.stops == 0 && s.requests == 0 &&
                   !m.active && !m.busy && m.status == .ready && m.recent.isEmpty &&
                   !FileManager.default.fileExists(atPath: m.root.path), "Idle Stop changed state or created files")
        await m.start(); await m.start()
        try expect(s.starts == 1, "Duplicate Start reached session")
        await m.stop(); await m.stop()
        try expect(s.stops == 1, "Duplicate Stop reached session")
    }
    try await test("app ignores Start while starting or saving") {
        for starting in [true, false] {
            let (m, p, s, _) = setup(starting ? "busy-start" : "busy-stop")
            if !starting { await m.start() }
            var release: CheckedContinuation<Void, Never>?
            var pending: Task<Void, Never>?
            await withCheckedContinuation { entered in
                let pause: () async -> Void = {
                    await withCheckedContinuation { continuation in
                        release = continuation
                        entered.resume()
                    }
                }
                if starting { s.onStart = pause } else { s.onStop = pause }
                pending = Task { if starting { await m.start() } else { await m.stop() } }
            }
            defer { release?.resume() }
            try expect(m.busy && m.active == !starting && m.status == (starting ? .starting : .stopping), "Session did not pause while busy")
            await m.start()
            try expect(s.starts == 1 && s.stops == (starting ? 0 : 1) && p.requests.isEmpty &&
                       m.busy && m.active == !starting && m.status == (starting ? .starting : .stopping), "Busy Start changed session or app state")
            release?.resume(); release = nil
            await pending?.value
            if starting { await m.stop() }
            try expect(!m.active && !m.busy && s.starts == 1 && s.stops == 1 && s.requests == 1 && m.recent.count == 1, "Busy Start interfered with saving")
        }
    }
    try await test("app termination saves before lifecycle reply") {
        let (m, _, s, _) = setup("terminate-recording")
        let lifecycle = StandInLifecycleReply()
        await m.start()
        var finishedAtReply = false
        lifecycle.onReply = { finishedAtReply = s.state == .finished && s.flushes == 1 && !m.busy && !m.active }
        await lifecycle.terminate(m)
        try expect(lifecycle.replies == [true] && finishedAtReply && s.requests == 1 && s.stops == 1 && m.recent.count == 1,
                   "Termination replied before shared save finished")
    }
    try await test("app termination waits for Starting") {
        let (m, _, s, _) = setup("terminate-starting")
        let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
        s.onStart = { await step.suspend() }
        let pending = Task { await m.start() }
        await step.waitUntilSuspended()
        var finishedAtReply = false
        lifecycle.onReply = { finishedAtReply = s.state == .finished && s.flushes == 1 && !m.active && !m.busy }
        let observer = Task {
            defer { step.resume() }
            try expect(m.status == .quitting && m.status.message == "Will quit when saving is done…" && lifecycle.replies.isEmpty && s.flushes == 0,
                       "Starting termination did not wait with a quit status")
        }
        await lifecycle.terminate(m)
        await pending.value
        try await observer.value
        try expect(lifecycle.replies == [true] && finishedAtReply && s.stops == 1 && s.requests == 1,
                   "Starting termination did not finish before reply")
        await m.start()
        try expect(s.starts == 1, "Start accepted after termination requested")
    }
    try await test("app termination waits for permission request") {
        for granted in [false, true] {
            let (m, p, s, _) = setup("terminate-permission-\(granted)")
            let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
            p.value = Permissions(screen: false, microphone: false, device: true)
            p.grantOnRequest = granted
            p.onRequest = { await step.suspend() }
            let pending = Task { await m.start() }
            await step.waitUntilSuspended()
            var idleAtReply = false
            lifecycle.onReply = { idleAtReply = !m.active && !m.busy && s.stops == (granted ? 1 : 0) }
            let observer = Task {
                defer { step.resume() }
                try expect(m.status == .quitting && m.busy && lifecycle.replies.isEmpty && s.starts == 0,
                           "Quit did not wait for the permission request")
            }
            await lifecycle.terminate(m)
            await pending.value
            try await observer.value
            await m.stop(); await m.start()
            try expect(lifecycle.replies == [true] && idleAtReply && !m.active && !m.busy &&
                       p.requests.count == 1 && s.starts == (granted ? 1 : 0) &&
                       s.stops == (granted ? 1 : 0) && s.flushes == (granted ? 1 : 0),
                       "Permission request termination left a session or replied more than once")
        }
    }
    try await test("app termination waits for failed Start and releases session") {
        let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
        weak var source: StandInSession?
        var starts = 0
        let m = MenuModel.testing(root: fixtures.appendingPathComponent("terminate-failed-start"),
                                  permissions: StandInPermissions(), now: Date.init) { directory, _ in
            let s = StandInSession()
            source = s; starts += 1
            s.directory = directory; s.failOnStart = .capture
            s.onStart = { await step.suspend() }
            return s
        }
        let pending = Task { await m.start() }
        await step.waitUntilSuspended()
        var idleAtReply = false
        lifecycle.onReply = { idleAtReply = !m.active && !m.busy && source == nil }
        let observer = Task {
            defer { step.resume() }
            try expect(m.status == .quitting && m.busy && lifecycle.replies.isEmpty && source?.state == .starting,
                       "Quit did not wait for the failing Start")
        }
        await lifecycle.terminate(m)
        await pending.value
        try await observer.value
        await m.stop(); await m.start()
        try expect(lifecycle.replies == [true] && idleAtReply && source == nil && starts == 1 &&
                   !m.active && !m.busy && m.status == .quitting && m.recent.isEmpty,
                   "Failed Start termination kept a session or replied more than once")
    }
    try await test("app termination waits for Stopping") {
        let (m, _, s, _) = setup("terminate-stopping")
        let step = SuspendedSessionStep(), lifecycle = StandInLifecycleReply()
        await m.start()
        s.onStop = { await step.suspend() }
        let pending = Task { await m.stop() }
        await step.waitUntilSuspended()
        var finishedAtReply = false
        lifecycle.onReply = { finishedAtReply = s.state == .finished && s.flushes == 1 && !m.active && !m.busy }
        let observer = Task {
            defer { step.resume() }
            try expect(m.status == .quitting && lifecycle.replies.isEmpty && s.flushes == 0,
                       "Saving termination replied early or lost quit status")
        }
        await lifecycle.terminate(m)
        await pending.value
        try await observer.value
        try expect(lifecycle.replies == [true] && finishedAtReply && s.stops == 1 && s.requests == 1,
                   "Saving termination did not wait for completion")
    }
    try await test("app idle termination replies immediately") {
        let (m, _, s, _) = setup("terminate-idle")
        let lifecycle = StandInLifecycleReply()
        // An idle preparation reaches its reply without yielding to another task.
        var yielded = false
        let observer = Task { yielded = true }
        var repliedWithoutYield = false
        lifecycle.onReply = { repliedWithoutYield = !yielded }
        await lifecycle.terminate(m)
        try expect(lifecycle.replies == [true] && repliedWithoutYield && s.starts == 0 && s.stops == 0,
                   "Idle termination waited or touched a session")
        await observer.value
    }
    try await test("app recent excludes active files throughout session") {
        let (m, _, s, _) = setup("recent-active")
        let startStep = SuspendedSessionStep(), stopStep = SuspendedSessionStep()
        s.onStart = {
            try! makeTestRecording(s.directory!, date: Date())
            await startStep.suspend()
        }
        let pendingStart = Task { await m.start() }
        await startStep.waitUntilSuspended()
        guard let folder = s.outputFolder else { throw TestFailure(message: "Missing active output folder") }
        let other = m.root.appendingPathComponent(UUID().uuidString)
        try makeTestRecording(other, date: Date())
        var opened: [URL] = []
        recentFileOpenedForTest = { opened.append($0) }
        defer { recentFileOpenedForTest = nil }
        @MainActor func checkExcluded() throws {
            opened.removeAll(); m.refresh()
            try expect(m.recent.map { $0.directory.resolvingSymlinksInPath().path } == [other.resolvingSymlinksInPath().path], "Active folder appeared in recent recordings: recent=\(m.recent.map { $0.directory.path }), other=\(other.path), active=\(folder.path), state=\(s.state)")
            try expect(!opened.isEmpty && opened.allSatisfy { $0.deletingLastPathComponent().resolvingSymlinksInPath().path != folder.resolvingSymlinksInPath().path },
                       "Refresh opened an active WAV")
        }
        do { try checkExcluded() } catch { startStep.resume(); await pendingStart.value; throw error }
        startStep.resume(); await pendingStart.value
        try checkExcluded()
        s.onStop = { await stopStep.suspend() }
        let pendingStop = Task { await m.stop() }
        await stopStep.waitUntilSuspended()
        do { try checkExcluded() } catch { stopStep.resume(); await pendingStop.value; throw error }
        stopStep.resume(); await pendingStop.value
        try expect(m.recent.count == 2 && m.recent.contains { $0.directory.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path }, "Saved folder did not appear after Stop")
    }
    try await test("app recent excludes zero frames and failed empty Start") {
        let (m, _, s, _) = setup("recent-empty")
        s.onStart = { try! makeTestRecording(s.directory!, date: Date(), frames: 0) }
        s.failOnStart = .capture
        await m.start()
        guard let empty = s.outputFolder else { throw TestFailure(message: "Missing failed output") }
        let audio = m.root.appendingPathComponent(UUID().uuidString)
        try makeTestRecording(audio, date: Date(), frames: 4800)
        // A valid recording may have an empty system stream.
        let writer = try WAVWriter(url: audio.appendingPathComponent("them.wav")); writer.close()
        m.refresh()
        try expect(m.recent.map { $0.directory.resolvingSymlinksInPath().path } == [audio.resolvingSymlinksInPath().path] && abs(m.recent[0].duration - 0.1) < 0.001,
                   "Zero-frame folder kept or real audio discarded")
        try expect(FileManager.default.fileExists(atPath: empty.path), "Empty folder was deleted")
    }
    try await test("app screen request still denied shows reopen hint") {
        let (m, p, s, _) = setup("reopen-screen")
        p.value = Permissions(screen: false, microphone: true, device: true)
        await m.start(); m.refresh()
        try expect(p.requests.count == 1 && s.starts == 0 && m.status == .reopenForScreen &&
                   m.status.message == "Turn on Meeting Recorder in Screen & System Audio Recording settings, then quit and reopen the app",
                   "Screen request without effective access lost reopen hint")
        p.value = Permissions(screen: true, microphone: true, device: true); m.refresh()
        try expect(m.status == .ready, "Effective screen access did not clear reopen hint")
    }
    try await test("app screen without request has normal permission status") {
        let (m, p, _, _) = setup("screen-not-requested")
        p.value = Permissions(screen: false, microphone: true, device: true)
        m.refresh()
        try expect(p.requests.isEmpty && m.status == .needsScreen, "Reopen hint shown before a screen request")
        p.value = Permissions(screen: true, microphone: false, device: true)
        await m.start()
        p.value = Permissions(screen: false, microphone: true, device: true); m.refresh()
        try expect(m.status == .needsScreen, "Microphone-only request counted as a screen request")
    }
    try await test("app maps every typed error") {
        let expected: [CaptureError.Kind: String] = [
            .screenDenied: "Needs screen and system audio permission",
            .microphoneDenied: "Needs microphone permission", .noMicrophone: "No microphone connected",
            .noSamples: "Microphone gave no sound", .capture: "Recording stopped because of an error",
            .arguments: "Recording settings are invalid", .repository: "Recordings folder is inside a code folder"
        ]
        try expect(Set(expected.keys) == Set(CaptureError.Kind.allCases), "Error test must cover every kind")
        for kind in CaptureError.Kind.allCases {
            let (m, _, s, _) = setup("errors-\(kind.rawValue)")
            s.failOnStart = kind
            await m.start(); m.refresh()
            try expect(!m.active && m.status == .failed(kind) && m.status.message == expected[kind], "Wrong typed error message for \(kind.rawValue)")
            let (running, _, source, _) = setup("running-errors-\(kind.rawValue)")
            await running.start(); source.failOnPoll = kind
            await running.tick()
            try expect(!running.active && !running.busy && source.state == .failed && source.requests == 1 &&
                       source.stops == 1 && running.status == .failed(kind), "Running error must use Stop and preserve kind")
            let (stopping, _, stopSource, _) = setup("stop-errors-\(kind.rawValue)")
            await stopping.start(); stopSource.failOnStop = kind; await stopping.stop()
            try expect(stopping.status == .failed(kind) && !stopping.active && !stopping.busy &&
                       stopSource.state == .failed && stopSource.requests == 1 && stopSource.stops == 1, "Stop error kind lost")
        }
    }
    try await test("app running error saves through shared session finish") {
        let (m, session, audio, _) = try await setupAudio("running-error-save")
        try expect(m.active && session.state == .recording, "Session did not start")
        audio.recording.fail(CaptureError("Opaque running failure", kind: .noSamples))
        await m.tick()
        try expect(!m.active && !m.busy && m.status == .failed(.noSamples) && session.state == .failed &&
                   session.firstError?.kind == .noSamples && audio.stops == 1, "Running error did not stop with its typed failure")
        guard let snapshot = session.snapshot else { throw TestFailure(message: "Missing stopped snapshot") }
        try expect(snapshot.stopping && snapshot.me == 4800 && snapshot.them == 4800, "Running error skipped shared flush")
        for name in ["me.wav", "them.wav"] {
            let file = try AVAudioFile(forReading: audio.recording.directory.appendingPathComponent(name))
            try expect(file.length == 4800, "Running error did not save WAV")
        }
        try expect(m.recent.count == 1, "Saved failed recording missing")
    }
    try await test("app recent recordings keeps five newest real folders") {
        let root = fixtures.appendingPathComponent("recent")
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var expected: [URL] = []
        // Names deliberately have no chronology or timestamp pattern.
        for i in [3, 0, 6, 1, 5, 2, 4] {
            let folder = root.appendingPathComponent(UUID().uuidString)
            try makeTestRecording(folder, date: base.addingTimeInterval(Double(i) * 3600), frames: (i + 1) * 4800)
            expected.append(folder)
        }
        let missing = root.appendingPathComponent(UUID().uuidString)
        try makeTestRecording(missing, date: base.addingTimeInterval(100_000))
        try FileManager.default.removeItem(at: missing.appendingPathComponent("them.wav"))
        let recent = recentRecordings(in: root)
        let ordered = [expected[2], expected[4], expected[6], expected[0], expected[5]]
        try expect(recent.map { $0.directory.resolvingSymlinksInPath().path } == ordered.map { $0.resolvingSymlinksInPath().path }, "Expected only five newest folders by creation date")
        try expect(zip(recent, [0.7, 0.6, 0.5, 0.4, 0.3]).allSatisfy { abs($0.duration - $1) < 0.001 }, "Recent WAV lengths incorrect")
    }
    try await test("app Stop uses shared session finish and flush") {
        let (m, session, audio, _) = try await setupAudio("shared-finish")
        guard let snapshot = session.snapshot else { throw TestFailure(message: "Missing recording snapshot") }
        try expect(m.active && snapshot.me > 0 && snapshot.me < 4800 && snapshot.them > 0 && snapshot.them < 4800, "Stand-in did not retain a resampler tail")
        await m.stop()
        try expect(m.status == .ready && audio.stops == 1 && session.state == .finished, "Shared shutdown not called")
        for name in ["me.wav", "them.wav"] {
            let file = try AVAudioFile(forReading: audio.recording.directory.appendingPathComponent(name))
            try expect(file.length == 4800, "Stop skipped the shared flush")
        }
        try expect(m.recent.count == 1, "Shared stop did not refresh recent recordings")
    }
    try await test("app termination uses shared flush and keeps first error") {
        let (m, session, audio, _) = try await setupAudio("terminate-shared-finish")
        guard let snapshot = session.snapshot else { throw TestFailure(message: "Missing recording snapshot") }
        try expect(m.active && snapshot.me > 0 && snapshot.me < 4800 && snapshot.them > 0 && snapshot.them < 4800, "Stand-in did not retain a resampler tail")
        audio.recording.fail(CaptureError("Opaque first failure", kind: .noSamples))
        let lifecycle = StandInLifecycleReply()
        var finishedAtReply = false
        lifecycle.onReply = { finishedAtReply = session.state == .failed && audio.stops == 1 }
        await lifecycle.terminate(m)
        try expect(lifecycle.replies == [true] && finishedAtReply && session.firstError?.kind == .noSamples,
                   "Termination lost the first error or replied before finishing")
        try expect(m.status == .quitting && audio.stops == 1 && session.state == .failed, "Shared shutdown not called")
        for name in ["me.wav", "them.wav"] {
            let file = try AVAudioFile(forReading: audio.recording.directory.appendingPathComponent(name))
            try expect(file.length == 4800, "Stop skipped the shared flush")
        }
        try expect(m.recent.count == 1, "Shared stop did not refresh recent recordings")
    }
}
#endif
