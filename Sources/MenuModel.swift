import Foundation
import AVFoundation
import CoreGraphics
import Combine

@MainActor protocol PermissionChecking {
    func read() -> Permissions
    func requestMissing(_ permissions: Permissions) async
}

#if !TESTING
@MainActor struct SystemPermissionChecker: PermissionChecking {
    func read() -> Permissions { Permissions.read(checkDevice: true) }
    func requestMissing(_ permissions: Permissions) async {
        if !permissions.microphone { _ = await AVCaptureDevice.requestAccess(for: .audio) }
        // The screen request can block synchronously; keep the quit timer runnable.
        if !permissions.screen { _ = await Task.detached { CGRequestScreenCaptureAccess() }.value }
    }
}
#endif

enum MenuStatus: Equatable {
    case ready, reopenForScreen, quitting, needsScreen, needsMicrophone, needsBoth, noMicrophone, starting, recording, stopping
    case failed(CaptureError.Kind)

    var message: String {
        switch self {
        case .ready: return "Ready"
        case .reopenForScreen: return "Turn on Meeting Recorder in Screen & System Audio Recording settings, then quit and reopen the app"
        case .quitting: return "Will quit when saving is done…"
        case .needsScreen: return "Needs screen and system audio permission"
        case .needsMicrophone: return "Needs microphone permission"
        case .needsBoth: return "Needs microphone and screen and system audio permission"
        case .noMicrophone: return "No microphone connected"
        case .starting: return "Starting…"
        case .recording: return "Recording…"
        case .stopping: return "Saving recording…"
        case .failed(let kind):
            switch kind {
            case .screenDenied: return "Needs screen and system audio permission"
            case .microphoneDenied: return "Needs microphone permission"
            case .noMicrophone: return "No microphone connected"
            case .noSamples: return "Microphone gave no sound"
            case .capture: return "Recording stopped because of an error"
            case .arguments: return "Recording settings are invalid"
            case .repository: return "Recordings folder is inside a code folder"
            }
        }
    }
}

struct RecentRecording: Identifiable {
    var id: URL { directory }
    let directory: URL
    let date: Date
    let duration: TimeInterval
}

func durationLabel(_ duration: TimeInterval) -> String {
    let seconds = max(0, Int(duration))
    if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
    return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

#if TESTING
var recentFileOpenedForTest: ((URL) -> Void)?
#endif

func recentRecordings(in root: URL, excluding activeFolder: URL? = nil) -> [RecentRecording] {
    let folders = (try? FileManager.default.contentsOfDirectory(at: root,
        includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: [.skipsHiddenFiles])) ?? []
    return folders.compactMap { folder -> RecentRecording? in
        guard folder.standardizedFileURL.resolvingSymlinksInPath().path != activeFolder?.standardizedFileURL.resolvingSymlinksInPath().path else { return nil }
        guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey]),
              values.isDirectory == true, let date = values.creationDate else { return nil }
        var duration: TimeInterval = 0
        for name in ["me.wav", "them.wav"] {
            let url = folder.appendingPathComponent(name)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
            #if TESTING
            recentFileOpenedForTest?(url)
            #endif
            guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return nil }
            duration = max(duration, Double(file.length) / file.fileFormat.sampleRate)
        }
        guard duration > 0 else { return nil }
        return RecentRecording(directory: folder, date: date, duration: duration)
    }.sorted { $0.date > $1.date }.prefix(5).map { $0 }
}

@MainActor final class MenuModel: ObservableObject {
    @Published private(set) var status: MenuStatus = .ready
    @Published private(set) var recent: [RecentRecording] = []
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var active = false
    @Published private(set) var busy = false
    let root: URL
    private let permissions: PermissionChecking
    private let makeSession: (URL, Permissions) -> RecorderSession
    private let now: () -> Date
    private var session: RecorderSession?
    private var started: Date?
    private var failure: CaptureError.Kind?
    private var requestedScreen = false
    private var terminationRequested = false
    private var terminationDeadline: Date?
    private var requestingPermission = false
    private var permissionWaitExpired = false
    #if TESTING
    var quitStateForTest: (failure: CaptureError.Kind?, waiters: Int) { (failure, operationWaiters.count) }
    #endif
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    private init(root: URL, permissions: PermissionChecking, now: @escaping () -> Date,
                 makeSession: @escaping (URL, Permissions) -> RecorderSession) {
        self.root = root; self.permissions = permissions; self.now = now; self.makeSession = makeSession
        refresh()
    }
    #if TESTING
    static func testing(root: URL, permissions: PermissionChecking, now: @escaping () -> Date,
                        makeSession: @escaping (URL, Permissions) -> RecorderSession) -> MenuModel {
        MenuModel(root: root, permissions: permissions, now: now, makeSession: makeSession)
    }
    #else
    static func production() -> MenuModel {
        let model = MenuModel(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/MeetingListener/recordings"),
                  permissions: SystemPermissionChecker(), now: Date.init) {
            RecordingSession(directory: $0, permissions: $1)
        }
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak model] _ in
            Task { @MainActor in await model?.tick() }
        }
        return model
    }
    #endif
    func refresh() {
        recent = recentRecordings(in: root, excluding: session?.outputFolder)
        if terminationRequested { status = .quitting; return }
        guard !active && !busy else { return }
        let p = permissions.read()
        if requestedScreen && !p.screen { status = .reopenForScreen }
        else if let failure { status = .failed(failure) }
        else if !p.screen && !p.microphone { status = .needsBoth }
        else if !p.screen { status = .needsScreen }
        else if !p.microphone { status = .needsMicrophone }
        else if !p.device { status = .noMicrophone }
        else { status = .ready }
    }
    func start() async {
        guard !terminationRequested else { return }
        guard !active && !busy else { return }
        busy = true
        failure = nil
        status = .starting
        var p = permissions.read()
        if !p.screen || !p.microphone {
            if !p.screen { requestedScreen = true }
            requestingPermission = true
            await permissions.requestMissing(p)
            requestingPermission = false
            if let terminationDeadline, now() >= terminationDeadline { expirePermissionWait() }
            guard !permissionWaitExpired else { return }
            p = permissions.read()
        }
        guard p.screen && p.microphone && p.device else {
            busy = false; refresh(); operationFinished(); return
        }
        let session = makeSession(outputDirectory(base: root), p)
        self.session = session
        if let terminationDeadline { session.limitStopForTermination(now: now, startDeadline: terminationDeadline) }
        do {
            try await session.startForApp(now: now)
            started = now(); elapsed = 0; active = true; status = terminationRequested ? .quitting : .recording
        } catch { failure = session.firstError?.kind ?? (error as? CaptureError)?.kind ?? .capture }
        busy = false
        if !active { self.session = nil; refresh() }
        operationFinished()
    }
    func tick() async {
        guard active, !busy, let started, let session else { return }
        elapsed = max(0, now().timeIntervalSince(started))
        session.poll()
        if session.firstError != nil { await stop() }
    }
    func stop() async {
        guard active && !busy, let session else { return }
        busy = true; status = terminationRequested ? .quitting : .stopping
        session.requestStop()
        do { try await session.stopForApp(now: now) }
        catch { failure = session.firstError?.kind ?? (error as? CaptureError)?.kind ?? .capture }
        active = false; busy = false; started = nil; self.session = nil
        refresh()
        operationFinished()
    }
    private func expirePermissionWait() {
        permissionWaitExpired = true
        failure = failure ?? .capture
        busy = false
        refresh()
        operationFinished()
    }
    private func operationFinished() {
        let waiters = operationWaiters
        operationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    func prepareToTerminate(reply: () -> Void) async {
        guard !terminationRequested else { return }
        terminationRequested = true
        status = .quitting
        // Give a permission prompt at most three seconds, even if it never returns.
        // The session applies the same Start deadline while opening capture.
        let deadline = now().addingTimeInterval(QuitWaitLimits.permissionRequest)
        terminationDeadline = deadline
        session?.limitStopForTermination(now: now, startDeadline: deadline)
        let permissionTimer = Task { @MainActor in
            while busy && requestingPermission {
                if now() >= deadline {
                    expirePermissionWait()
                    return
                }
                do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return }
            }
        }
        defer { permissionTimer.cancel() }
        // Start may still be requesting permission or opening capture; Stop may be flushing.
        while busy {
            await withCheckedContinuation { operationWaiters.append($0) }
        }
        session?.limitStopForTermination(now: now, startDeadline: deadline)
        await stop()
        reply()
    }
}
