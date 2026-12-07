import Foundation
import AVFoundation
import CoreGraphics

struct CaptureError: Error, CustomStringConvertible {
    enum Kind: Int32, CaseIterable { case screenDenied = 10, microphoneDenied = 11, noMicrophone = 12, noSamples = 13, capture = 14, arguments = 15, repository = 16 }
    let description: String
    let kind: Kind
    init(_ message: String, kind: Kind = .capture) { description = message; self.kind = kind }
}

struct Permissions {
    let screen: Bool
    let microphone: Bool
    let device: Bool
    var microphoneID: String? = nil

    func validate() throws {
        guard screen else { throw CaptureError("Screen & System Audio Recording access is not allowed. Enable it in System Settings, then relaunch your terminal.", kind: .screenDenied) }
        guard microphone else { throw CaptureError("Microphone access is not allowed. Enable it in System Settings, then relaunch your terminal.", kind: .microphoneDenied) }
        guard device else { throw CaptureError("No microphone is available. Connect a microphone and try again.", kind: .noMicrophone) }
    }

    static func read(checkDevice: Bool = false) -> Permissions {
        // These checks never request authorization or start capture.
        #if TESTING
        if let status = TestSource.status {
            return Permissions(screen: status != .screenDenied, microphone: status != .microphoneDenied,
                               device: status != .noDevice)
        }
        #endif
        let screen = CGPreflightScreenCaptureAccess()
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let device = checkDevice && screen && microphone ? AVCaptureDevice.default(for: .audio) : nil
        return Permissions(screen: screen, microphone: microphone,
                           device: !checkDevice || !screen || !microphone || device != nil,
                           microphoneID: device?.uniqueID)
    }
}

func outputDirectory(base: URL? = nil) -> URL {
    let root = base ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/MeetingListener/recordings")
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
    return root.appendingPathComponent(formatter.string(from: Date()) + "-" + UUID().uuidString.prefix(8))
}

func runtimeRepositories() -> [URL] {
    var repositories: [URL] = []
    var seen: Set<String> = []
    for start in [URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                  URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()] {
        var directory = start.standardizedFileURL.resolvingSymlinksInPath()
        while true {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path), seen.insert(directory.path).inserted { repositories.append(directory) }
            if directory.path == "/" { break }
            directory.deleteLastPathComponent()
        }
    }
    return repositories
}

func resolvedDestination(_ url: URL) -> URL {
    var existing = url.standardizedFileURL
    var missing: [String] = []
    // Resolve the existing ancestor first: the output subfolder does not exist yet.
    while !FileManager.default.fileExists(atPath: existing.path) && existing.path != "/" {
        missing.append(existing.lastPathComponent)
        existing.deleteLastPathComponent()
    }
    return missing.reversed().reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
}

func validateDestination(_ directory: URL, repo: URL) throws {
    let path = resolvedDestination(directory).pathComponents
    let repository = resolvedDestination(repo).pathComponents
    let inside = path.count >= repository.count && zip(path, repository).allSatisfy {
        $0.caseInsensitiveCompare($1) == .orderedSame
    }
    guard !inside else { throw CaptureError("Recordings must be saved outside the git repository.", kind: .repository) }
}

final class WAVWriter {
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private let measurePeak: Bool
    private(set) var peak: Float = 0
    private(set) var frames: AVAudioFramePosition = 0
    #if TESTING
    var failFlushForTest = false
    #endif

    init(url: URL, measurePeak: Bool = false) throws {
        self.measurePeak = measurePeak
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func write(_ input: AVAudioPCMBuffer) throws {
        guard let file else { throw CaptureError("WAV file is closed.", kind: .capture) }
        guard input.frameLength > 0 else { return }
        // Normalize every channel with equal weight before resampling.
        let monoFormat = AVAudioFormat(standardFormatWithSampleRate: input.format.sampleRate, channels: 1)!
        guard let normalizer = AVAudioConverter(from: input.format, to: AVAudioFormat(standardFormatWithSampleRate: input.format.sampleRate, channels: input.format.channelCount)!),
              let planar = AVAudioPCMBuffer(pcmFormat: normalizer.outputFormat, frameCapacity: input.frameLength),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: input.frameLength) else {
            throw CaptureError("Cannot allocate channel conversion buffer.")
        }
        try normalizer.convert(to: planar, from: input)
        mono.frameLength = planar.frameLength
        for frame in 0..<Int(planar.frameLength) {
            var sum: Float = 0
            for channel in 0..<Int(planar.format.channelCount) { sum += planar.floatChannelData![channel][frame] }
            mono.floatChannelData![0][frame] = sum / Float(planar.format.channelCount)
            if measurePeak { peak = max(peak, abs(mono.floatChannelData![0][frame])) }
        }
        let input = mono
        if sourceFormat != input.format {
            try flush()
            converter = AVAudioConverter(from: input.format, to: format)
            sourceFormat = input.format
        }
        guard let converter else { throw CaptureError("Cannot convert incoming audio format.") }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 48_000 / input.format.sampleRate)) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw CaptureError("Cannot allocate audio buffer.")
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        if let error { throw error }
        if status == .error { throw CaptureError("Audio conversion failed.") }
        try file.write(from: output)
        frames += AVAudioFramePosition(output.frameLength)
    }

    func flush() throws {
        guard let converter, let file else { return }
        #if TESTING
        // Keep the AVAudioFile reference so the real tail write fails after close.
        if failFlushForTest { file.close() }
        #endif
        while true {
            let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                state.pointee = .endOfStream
                return nil
            }
            if let error { throw error }
            guard status != .error else { throw CaptureError("Audio flush failed.") }
            try file.write(from: output)
            frames += Int64(output.frameLength)
            if status == .endOfStream { break }
            guard output.frameLength > 0 else { throw CaptureError("Audio flush made no progress.") }
        }
        self.converter = nil
    }
    func close() { file?.close(); file = nil }
}

// All capture callbacks and shutdown use this queue so files cannot close during a write.
final class Recording {
    let queue = DispatchQueue(label: "meeting-listener.audio")
    private let me: WAVWriter
    private let them: WAVWriter
    private var failure: CaptureError?
    private var stopping = false
    let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        me = try WAVWriter(url: directory.appendingPathComponent("me.wav"))
        them = try WAVWriter(url: directory.appendingPathComponent("them.wav"), measurePeak: true)
    }
    var acceptsAudio: Bool { !stopping } // Accessed only on the audio queue.
    func write(_ buffer: AVAudioPCMBuffer, microphone: Bool) {
        guard acceptsAudio else { return }
        do { try (microphone ? me : them).write(buffer) }
        catch { if failure == nil { failure = CaptureError("Audio write failed: \(error)") } }
    }
    func fail(_ message: String) { fail(CaptureError(message)) }
    func fail(_ error: CaptureError) { queue.async { if self.failure == nil { self.failure = error } } }
    #if TESTING
    var stateFramesForTest: (Int64, Int64) { (me.frames, them.frames) }
    func probeClosed(_ buffer: AVAudioPCMBuffer) -> Bool {
        for writer in [me, them] {
            do { try writer.write(buffer); return false }
            catch let error as CaptureError { if error.kind != .capture { return false } }
            catch { return false }
        }
        return true
    }
    #endif
    func requestStop() { queue.async { self.stopping = true } }
    func state() -> (stopping: Bool, failure: CaptureError?, me: Int64, them: Int64) {
        queue.sync { (stopping, failure, me.frames, them.frames) }
    }
    func close() { queue.sync { me.close(); them.close() } }
    func finish() throws {
        queue.sync {
            self.stopping = true
            #if TESTING
            self.me.failFlushForTest = ProcessInfo.processInfo.environment["LISTENER_TEST_FLUSH"] == "1"
            #endif
            for writer in [self.me, self.them] {
                do { try writer.flush() }
                catch {
                    #if TESTING
                    TestSource.mark(.flushFailed)
                    #endif
                    if self.failure == nil { self.failure = error as? CaptureError ?? CaptureError("Audio flush failed: \(error)") }
                }
            }
        }
        close()
        let state = state()
        if let error = state.failure { throw error }
        guard state.me > 0 else { throw CaptureError("Microphone produced no samples.", kind: .noSamples) }
        if queue.sync(execute: { self.them.peak == 0 }) { print("System sound was silent (\(state.them) samples).") }
        print("STOPPED")
    }
    func announce() {
        print("RECORDING\nMicrophone: \(directory.appendingPathComponent("me.wav").path)\nSystem sound: \(directory.appendingPathComponent("them.wav").path)")
    }
}

final class StopSignals {
    private var sources: [DispatchSourceSignal] = []
    private var received = false
    private let queue = DispatchQueue(label: "meeting-listener.signals")
    init(recording: Recording) {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                if self.received || source.data > 1 { _exit(130) }
                self.received = true
                recording.requestStop()
            }
            source.resume()
            sources.append(source)
        }
    }
    deinit { sources.forEach { $0.cancel() } }
}
