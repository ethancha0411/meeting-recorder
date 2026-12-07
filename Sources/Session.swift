import Foundation
import Combine

// Keep each quit wait well inside macOS logout patience; the CLI has no deadline.
enum QuitWaitLimits {
    static let permissionRequest: TimeInterval = 3
    static let captureSourceStop: TimeInterval = 3
}

@MainActor private final class SourceOperationResult {
    var value: Result<Void, Error>?
    var expired = false
}

private enum SourceOperation { case start, stop }

@MainActor protocol RecorderSession: AnyObject {
    var outputFolder: URL? { get }
    var state: SessionState { get }
    var firstError: CaptureError? { get }
    func start() async throws
    func startForApp(now: @escaping () -> Date) async throws
    func requestStop()
    func stop() async throws
    func stopForApp(now: @escaping () -> Date) async throws
    func limitStopForTermination(now: @escaping () -> Date, startDeadline: Date)
    func poll()
}

enum SessionState: Equatable { case idle, starting, recording, stopping, finished, failed }

// Both front ends own this session. All shutdowns stop the source, flush, and keep the first error.
@MainActor final class RecordingSession: ObservableObject, RecorderSession {
    @Published private(set) var state: SessionState = .idle
    @Published private(set) var firstError: CaptureError?
    private var recording: Recording?
    private var capture: CaptureSource?
    private var signals: StopSignals?
    private var sourceStopDeadline: Date?
    private var sourceStartDeadline: Date?
    private var appStartClock: (() -> Date)?
    private let directory: URL
    private let permissions: Permissions
    private let handlesSignals: Bool
    #if TESTING
    var makeCaptureForTest: ((Recording) -> CaptureSource)?
    #endif

    init(directory: URL, permissions: Permissions, handlesSignals: Bool = false) {
        self.directory = directory; self.permissions = permissions; self.handlesSignals = handlesSignals
    }
    var outputFolder: URL? { directory }
    var snapshot: (stopping: Bool, failure: CaptureError?, me: Int64, them: Int64)? { recording?.state() }
    private func remember(_ error: Error) {
        if firstError == nil { firstError = recording?.state().failure ?? (error as? CaptureError) ?? CaptureError("Capture failed: \(error)") }
    }
    func startForApp(now: @escaping () -> Date) async throws {
        appStartClock = now
        try await start()
    }
    func start() async throws {
        guard state == .idle else { return }
        state = .starting
        do {
            try permissions.validate()
            for repo in runtimeRepositories() { try validateDestination(directory, repo: repo) }
            let recording = try Recording(directory: directory)
            self.recording = recording
            if handlesSignals { signals = StopSignals(recording: recording) }
            let capture: CaptureSource
            #if TESTING
            if let makeCaptureForTest { capture = makeCaptureForTest(recording) }
            else if let status = TestSource.status { capture = TestSource(recording: recording, status: status) }
            else { throw CaptureError("Test build requires an injected source.") }
            #else
            capture = Capture(recording: recording, microphoneID: permissions.microphoneID)
            #endif
            self.capture = capture
            if let appStartClock { try await runSourceForApp(.start, now: appStartClock) }
            else { try await capture.start() }
            recording.announce()
            state = .recording
        } catch {
            remember(error)
            if let appStartClock { try await stopForApp(now: appStartClock) }
            else { try await stop() }
        }
    }
    func requestStop() { recording?.requestStop() }
    func poll() {
        guard state == .recording, let snapshot else { return }
        if let error = snapshot.failure { remember(error) }
    }
    func stop() async throws { try await finishStop(appNow: nil) }
    func stopForApp(now: @escaping () -> Date) async throws { try await finishStop(appNow: now) }
    func limitStopForTermination(now: @escaping () -> Date, startDeadline: Date) {
        // Allow at most three seconds for source stop, then finalize the files anyway.
        if sourceStartDeadline == nil { sourceStartDeadline = startDeadline }
        if sourceStopDeadline == nil { sourceStopDeadline = now().addingTimeInterval(QuitWaitLimits.captureSourceStop) }
    }
    private func runSourceForApp(_ operation: SourceOperation, now: () -> Date) async throws {
        let result = SourceOperationResult(), capture = capture
        let timeout = CaptureError("Capture source exceeded the quit time limit.", kind: .capture)
        if operation == .start, let sourceStartDeadline, now() >= sourceStartDeadline { throw timeout }
        // An unstructured task lets quit proceed even if the source ignores cancellation.
        // Its late result cannot change the session or touch the writers.
        let pending = Task { @MainActor in
            do {
                switch operation {
                case .start:
                    try await capture?.start()
                    // A setup that returns after quit must stop its newly opened source.
                    if result.expired { try? await capture?.stop() }
                case .stop: try await capture?.stop()
                }
                result.value = .success(())
            } catch { result.value = .failure(error) }
        }
        defer { pending.cancel() }
        // Give even an already-expired operation a chance to request source cleanup.
        await Task.yield()
        while true {
            let deadline = operation == .start ? sourceStartDeadline : sourceStopDeadline
            if let deadline, now() >= deadline {
                result.expired = true
                throw timeout
            }
            if let value = result.value { try value.get(); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    private func finishStop(appNow: (() -> Date)?) async throws {
        guard state != .finished && state != .failed && state != .stopping else {
            if let firstError { throw firstError }; return
        }
        guard recording != nil else {
            state = firstError == nil ? .finished : .failed
            if let firstError { throw firstError }; return
        }
        state = .stopping
        requestStop()
        if let error = recording?.state().failure { remember(error) }
        if let appNow {
            do { try await runSourceForApp(.stop, now: appNow) } catch { remember(error) }
        } else {
            do { try await capture?.stop() } catch { remember(error) }
        }
        if let firstError { recording?.fail(firstError) }
        // finish must run even after a source error: it drains converters and closes both WAVs.
        do { try recording?.finish() } catch { remember(error) }
        recording?.close()
        #if TESTING
        do { try (capture as? TestSource)?.afterClose() } catch { remember(error) }
        #endif
        state = firstError == nil ? .finished : .failed
        if let firstError { throw firstError }
    }
}
