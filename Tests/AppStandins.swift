#if TESTING
import Foundation
import AVFoundation

@MainActor final class StandInPermissions: PermissionChecking {
    var value = Permissions(screen: true, microphone: true, device: true)
    var requests: [Permissions] = []
    var grantOnRequest = false
    var onRequest: (() async -> Void)?
    func read() -> Permissions { value }
    func requestMissing(_ permissions: Permissions) async {
        requests.append(permissions)
        await onRequest?()
        if grantOnRequest { value = Permissions(screen: true, microphone: true, device: true) }
    }
}

@MainActor final class TestClock {
    private var currentDate = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var reads = 0
    var date: Date { reads += 1; return currentDate }
    func advance(_ seconds: TimeInterval) { currentDate += seconds }
}

func makeTestRecording(_ folder: URL, date: Date, frames: Int = 4800) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(max(1, frames)))!
    buffer.frameLength = UInt32(frames)
    for i in 0..<frames { buffer.floatChannelData![0][i] = 0.1 }
    for name in ["me.wav", "them.wav"] {
        let writer = try WAVWriter(url: folder.appendingPathComponent(name))
        try writer.write(buffer); try writer.flush(); writer.close()
    }
    try FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: folder.path)
}

@MainActor final class StandInSession: RecorderSession {
    var state: SessionState = .idle
    var firstError: CaptureError?
    var starts = 0
    var stops = 0
    var requests = 0
    var failOnStart: CaptureError.Kind?
    var failOnPoll: CaptureError.Kind?
    var failOnStop: CaptureError.Kind?
    var onStart: (() async -> Void)?
    var onStop: (() async -> Void)?
    var directory: URL?
    var outputFolder: URL? { directory }
    var flushes = 0
    func startForApp(now: @escaping () -> Date) async throws { try await start() }
    func start() async throws {
        state = .starting
        starts += 1
        let onStart = onStart; self.onStart = nil
        await onStart?()
        if let kind = failOnStart {
            firstError = CaptureError("Opaque stand-in failure", kind: kind)
            state = .failed; throw firstError!
        }
        state = .recording
    }
    func requestStop() { requests += 1 }
    func limitStopForTermination(now: @escaping () -> Date, startDeadline: Date) {}
    func stopForApp(now: @escaping () -> Date) async throws { try await stop() }
    func stop() async throws {
        state = .stopping
        stops += 1
        let onStop = onStop; self.onStop = nil
        await onStop?()
        flushes += 1
        if let kind = failOnStop, firstError == nil { firstError = CaptureError("Opaque stop failure", kind: kind) }
        if let firstError { state = .failed; throw firstError }
        if let directory { try makeTestRecording(directory, date: Date(timeIntervalSince1970: 1_800_000_000)) }
        state = .finished
    }
    func poll() {
        if let kind = failOnPoll { firstError = CaptureError("Opaque running failure", kind: kind) }
    }
}

@MainActor final class StandInLifecycleReply {
    var replies: [Bool] = []
    var onReply: (() -> Void)?
    func terminate(_ model: MenuModel) async {
        await model.prepareToTerminate {
            replies.append(true)
            onReply?()
        }
    }
}

@MainActor final class SuspendedSessionStep {
    private var release: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    func suspend() async {
        await withCheckedContinuation {
            release = $0
            entered?.resume(); entered = nil
        }
    }
    func waitUntilSuspended() async {
        if release != nil { return }
        await withCheckedContinuation { entered = $0 }
    }
    func resume() { release?.resume(); release = nil }
}

// Delivers a real resampler tail, without starting a device or reading permission state.
final class SessionAudioStandIn: CaptureSource {
    let recording: Recording
    var stops = 0
    var onStop: (() async throws -> Void)?
    var onStart: (() async -> Void)?
    var failOnStart: CaptureError.Kind?
    init(_ recording: Recording) { self.recording = recording }
    func start() async throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
        buffer.frameLength = 4410
        for i in 0..<4410 { buffer.floatChannelData![0][i] = Float(0.2 * sin(Double(i) * 0.1)) }
        recording.queue.sync {
            recording.write(buffer, microphone: true)
            recording.write(buffer, microphone: false)
        }
        await onStart?()
        if let failOnStart { throw CaptureError("Opaque start failure", kind: failOnStart) }
    }
    func stop() async throws { stops += 1; try await onStop?() }
}
#endif
