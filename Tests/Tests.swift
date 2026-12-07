import Foundation
import AVFoundation
import CryptoKit

struct ChildTimeout: Error {}
struct TestFailure: Error { let message: String }
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(message: message) }
}

@main struct Tests {
    static let repo = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    static func singleFrameBuffer(frames: AVAudioFrameCount = 1) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: testSampleRate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        buffer.frameLength = frames
        buffer.floatChannelData![0][0] = 0
        return buffer
    }
    struct ChildResult { let code: Int32; let log: String; let ready: Bool; let outputCreated: Bool; let proof: Bool; let counts: [String: Int]; let closedHashes: [Data]; let flushFailed: Bool }
    static func child(_ status: TestStatus, directory: URL, signals: [Int32] = [SIGINT], arguments: [String]? = nil, cwd: URL? = nil, failFlush: Bool = false) throws -> ChildResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LISTENER_RECORDER"] ?? repo.appendingPathComponent(".build/test-recorder").path)
        let sandbox = directory.deletingLastPathComponent().appendingPathComponent("child-repo")
        try FileManager.default.createDirectory(at: sandbox.appendingPathComponent(".git"), withIntermediateDirectories: true)
        process.currentDirectoryURL = cwd ?? sandbox
        process.arguments = arguments ?? ["record", "--output-dir", directory.path]
        let statePath = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString).path
        defer {
            for suffix in TestPhase.allCases.map({ $0.rawValue }) + ["counts", "closed-me", "closed-them"] { try? FileManager.default.removeItem(atPath: statePath + "." + suffix) }
            try? FileManager.default.removeItem(at: sandbox)
        }
        process.environment = ProcessInfo.processInfo.environment.merging([
            "LISTENER_TEST_SOURCE": status.rawValue, "LISTENER_TEST_STATE": statePath,
            "LISTENER_TEST_FLUSH": failFlush ? "1" : "0"
        ]) { _, new in new }
        let log = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: log) }
        process.standardOutput = handle; process.standardError = handle
        try process.run()
        let deadline = Date().addingTimeInterval(8)
        var sent = false
        var secondSent = false
        while process.isRunning && Date() < deadline {
            if !sent && FileManager.default.fileExists(atPath: statePath + "." + TestPhase.ready.rawValue) {
                if let number = signals.first { kill(process.processIdentifier, number) }
                sent = true
            }
            if sent && signals.count > 1 && !secondSent && FileManager.default.fileExists(atPath: statePath + "." + TestPhase.stopping.rawValue) {
                kill(process.processIdentifier, signals[1])
                secondSent = true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL); process.waitUntilExit()
            throw ChildTimeout()
        }
        process.waitUntilExit()
        func json(_ suffix: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: statePath + suffix)))) as? [String: Any] ?? [:] }
        let destination = arguments.map { $0.count == 3 ? URL(fileURLWithPath: $0[2], relativeTo: sandbox) : directory } ?? directory
        return ChildResult(code: process.terminationStatus, log: String(decoding: try Data(contentsOf: log), as: UTF8.self),
                           ready: FileManager.default.fileExists(atPath: statePath + "." + TestPhase.ready.rawValue),
                           outputCreated: FileManager.default.fileExists(atPath: destination.path), proof: json(".proof")["closedRejected"] as? Bool ?? false,
                           counts: json(".counts") as? [String: Int] ?? [:],
                           closedHashes: ["me", "them"].compactMap { try? Data(contentsOf: URL(fileURLWithPath: statePath + ".closed-" + $0)) },
                           flushFailed: FileManager.default.fileExists(atPath: statePath + "." + TestPhase.flushFailed.rawValue))
    }

    static func checkWAV(_ url: URL, tones: [Double], maximumMagnitude: Double = 0.16, absent: [Double] = [], empty: Bool = false) throws {
        let data = try Data(contentsOf: url)
        func number(_ offset: Int, _ width: Int) -> Int {
            data[offset..<(offset + width)].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        }
        try expect(data.count >= 12, "Truncated WAV")
        try expect(String(decoding: data.prefix(4), as: UTF8.self) == "RIFF" && String(decoding: data[8..<12], as: UTF8.self) == "WAVE", "Invalid WAV header")
        try expect(number(4, 4) + 8 == data.count, "Unfinalized RIFF size")
        var offset = 12, pcm: Range<Int>?, foundFormat = false
        while offset + 8 <= data.count {
            let name = String(decoding: data[offset..<offset + 4], as: UTF8.self)
            let size = number(offset + 4, 4), start = offset + 8
            try expect(size <= data.count - start, "Truncated chunk")
            if name == "fmt " {
                try expect(size >= 16, "Truncated format")
                try expect(number(start, 2) == 1 && number(start + 2, 2) == 1 && number(start + 4, 4) == Int(testSampleRate) && number(start + 8, 4) == Int(testSampleRate) * 2 && number(start + 12, 2) == 2 && number(start + 14, 2) == 16, "Expected mono 48 kHz 16-bit PCM bytes")
                foundFormat = true
            }
            if name == "data" { pcm = start..<start + size }
            offset = start + size + size % 2
        }
        guard let pcm else { throw TestFailure(message: "Missing data chunk") }
        try expect(foundFormat && pcm.count % 2 == 0, "Invalid format/data size")
        if empty { try expect(pcm.isEmpty, "Expected empty data chunk"); return }
        // Exact duration catches unflushed resampler tails as well as missing copied frames.
        try expect(pcm.count / 2 == 9600, "Wrong data chunk frame count: \(pcm.count / 2)")
        let samples = stride(from: pcm.lowerBound, to: pcm.upperBound, by: 2).map { Double(Int16(bitPattern: UInt16(number($0, 2)))) / 32768 }
        func magnitude(_ hz: Double) -> Double {
            var re = 0.0, im = 0.0
            for (i, value) in samples.enumerated() {
                let angle = 2 * .pi * hz * Double(i) / testSampleRate
                re += value * cos(angle); im += value * sin(angle)
            }
            return hypot(re, im) / Double(samples.count)
        }
        for hz in tones {
            let amplitude = magnitude(hz)
            try expect(amplitude > 0.065 && amplitude < maximumMagnitude, "Generated frequency amplitude outside bounds at \(hz): \(amplitude)")
        }
        for hz in absent { try expect(magnitude(hz) < 0.01, "Incorrect stream routing at \(hz)") }
    }

    @MainActor static func main() async {
        setbuf(stdout, nil)
        do { try await run() } catch { print("FAIL: \(error)"); exit(1) }
    }
    @MainActor static func run() async throws {
        let selected = ProcessInfo.processInfo.environment["LISTENER_ONLY_TEST"]
        let resultPath = ProcessInfo.processInfo.environment["LISTENER_TEST_RESULT"]
        let fixtures = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-listener-swift-" + UUID().uuidString)
        try validateDestination(fixtures, repo: repo)
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtures) }
        var count = 0
        func test(_ name: String, _ body: () async throws -> Void) async throws {
            if let selected, selected != name { return }
            do { try await body(); count += 1; print("PASS: \(name)") }
            catch {
                if error is ChildTimeout, let resultPath { try JSONSerialization.data(withJSONObject: ["test": name, "timedOut": true]).write(to: URL(fileURLWithPath: resultPath)) }
                if error is TestFailure, let resultPath { try JSONSerialization.data(withJSONObject: ["test": name, "passed": false]).write(to: URL(fileURLWithPath: resultPath)) }
                throw error
            }
            if let resultPath { try JSONSerialization.data(withJSONObject: ["test": name, "passed": true]).write(to: URL(fileURLWithPath: resultPath)) }
        }
        try await test("production executable excludes test injection") {
            let cli = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LISTENER_PRODUCTION_BINARY"] ?? repo.appendingPathComponent(".build/meeting-listener").path)
            let app = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LISTENER_PRODUCTION_APP"] ?? cli.deletingLastPathComponent().appendingPathComponent("app/Meeting Recorder.app/Contents/MacOS/MeetingRecorder").path)
            let keys = try JSONDecoder().decode([String].self, from: Data(contentsOf: repo.appendingPathComponent("Tests/InjectionKeys.json")))
            // MenuModelC7testing is the Swift symbol fragment for MenuModel.testing.
            let symbols = try JSONDecoder().decode([String].self, from: Data(contentsOf: repo.appendingPathComponent("Tests/InjectionSymbols.json")))
            let testBinary = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[0]))
            for symbol in symbols {
                try expect(testBinary.range(of: Data(symbol.utf8)) != nil, "Test executable lacks listed symbol bytes: \(symbol)")
            }
            for executable in [cli, app] {
                let binary = try Data(contentsOf: executable)
                for key in keys + symbols {
                    try expect(binary.range(of: Data(key.utf8)) == nil, "Production executable contains test key/symbol \(key): \(executable.lastPathComponent)")
                }
            }
        }
        try await test("injection key list covers recorder source literals") {
            let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            let listed = try JSONDecoder().decode([String].self, from: Data(contentsOf: sourceRoot.appendingPathComponent("Tests/InjectionKeys.json")))
            let sources = sourceRoot.appendingPathComponent("Sources")
            let files = try FileManager.default.subpathsOfDirectory(atPath: sources.path)
                .map { sources.appendingPathComponent($0) }
                .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
                + [sourceRoot.appendingPathComponent("Tests/TestSource.swift")]
            // Check all key literals, including those passed through local variables to environment lookups.
            let pattern = try NSRegularExpression(pattern: #""(LISTENER_[^"\r\n]*)""#)
            var found = Set<String>()
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
                for match in matches {
                    if let range = Range(match.range(at: 1), in: text) { found.insert(String(text[range])) }
                }
            }
            try expect(found == Set(listed), "Injection key list differs from recorder sources: missing=\(found.subtracting(listed).sorted()), unused=\(Set(listed).subtracting(found).sorted())")
        }
        for number in [SIGINT, SIGTERM] {
            try await test("Main capture/copy/routing, stereo averaging, resampler flush, empty buffers, signal \(number)") {
                let directory = fixtures.appendingPathComponent("signal-\(number)")
                let result = try child(.tones, directory: directory, signals: [number])
                try expect(result.code == 0 && result.ready, result.log)
                let folder = directory.appendingPathComponent(try FileManager.default.contentsOfDirectory(atPath: directory.path).first!)
                try checkWAV(folder.appendingPathComponent("me.wav"), tones: [440, 660], maximumMagnitude: 0.085, absent: [880])
                try checkWAV(folder.appendingPathComponent("them.wav"), tones: [880], absent: [440, 660])
            }
        }
        for (status, kind) in [(TestStatus.screenDenied, CaptureError.Kind.screenDenied), (.microphoneDenied, .microphoneDenied), (.noDevice, .noMicrophone)] {
            try await test("Main denied status: \(status)") {
                let result = try child(status, directory: fixtures.appendingPathComponent(status.rawValue))
                try expect(result.code == kind.rawValue && !result.ready && !result.outputCreated, result.log)
            }
        }
        try await test("Main silent system clean stop produces valid empty WAV") {
            let directory = fixtures.appendingPathComponent("silent")
            let result = try child(.silentSystem, directory: directory)
            try expect(result.code == 0 && result.ready, result.log)
            let folder = directory.appendingPathComponent(try FileManager.default.contentsOfDirectory(atPath: directory.path).first!)
            try checkWAV(folder.appendingPathComponent("them.wav"), tones: [], empty: true)
            try checkWAV(folder.appendingPathComponent("me.wav"), tones: [440, 660], maximumMagnitude: 0.085)
        }
        try await test("measured zero-level system audio is reported as silent") {
            let directory = fixtures.appendingPathComponent("zero-system")
            let result = try child(.zeroSystem, directory: directory)
            try expect(result.code == 0 && result.ready, result.log)
            let folder = directory.appendingPathComponent(try FileManager.default.contentsOfDirectory(atPath: directory.path).first!)
            try checkWAV(folder.appendingPathComponent("them.wav"), tones: [], absent: [440, 660, 880])
            let file = try AVAudioFile(forReading: folder.appendingPathComponent("them.wav"))
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))!
            try file.read(into: buffer)
            try expect((0..<Int(buffer.frameLength)).allSatisfy { buffer.floatChannelData![0][$0] == 0 }, "System samples are nonzero")
        }
        for (status, kind) in [(TestStatus.emptyMicrophone, CaptureError.Kind.noSamples), (.sourceFailure, .capture), (.stopFailure, .capture)] {
            try await test("Main fails for \(status)") {
                let result = try child(status, directory: fixtures.appendingPathComponent(status.rawValue))
                try expect(result.code == kind.rawValue && result.ready, result.log)
            }
        }
        try await test("Main preserves first typed failure") {
            for status in [TestStatus.firstThenStop, .firstThenFail, .failThenThrow, .throwingStop] {
                let result = try child(status, directory: fixtures.appendingPathComponent(status.rawValue))
                let expected: CaptureError.Kind = status == .throwingStop ? .capture : .noSamples
                try expect(result.code == expected.rawValue && result.ready, result.log)
            }
        }
        try await test("Main flush error fails the run") {
            let result = try child(.tones, directory: fixtures.appendingPathComponent("flush-failure"), failFlush: true)
            try expect(result.ready && result.flushFailed, "Finish did not encounter a real flush error")
            try expect(result.code == 14, "Flush failure must exit 14; got \(result.code): \(result.log)")
        }
        try await test("Main flush error keeps the first error") {
            let result = try child(.firstThenFlush, directory: fixtures.appendingPathComponent("first-then-flush"), failFlush: true)
            try expect(result.ready && result.flushFailed, "Finish did not encounter a real flush error after the first error")
            try expect(result.code == CaptureError.Kind.repository.rawValue, "Flush failure replaced the first error: \(result.code): \(result.log)")
        }
        try await test("Recording write preserves first typed failure") {
            let buffer = singleFrameBuffer()
            for seeded in [false, true] {
                let recording = try Recording(directory: fixtures.appendingPathComponent("write-failure-\(seeded)"))
                if seeded { recording.fail(CaptureError("First failure", kind: .noMicrophone)) }
                recording.close()
                recording.queue.sync { recording.write(buffer, microphone: true) }
                try expect(recording.state().failure?.kind == (seeded ? .noMicrophone : .capture),
                           "Write failure must preserve the first kind; unseeded write must fail as capture")
            }
        }
        try await test("Main rejects outer repository output") {
            let outer = fixtures.appendingPathComponent("outer")
            let inner = outer.appendingPathComponent("inner")
            try FileManager.default.createDirectory(at: outer.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data().write(to: inner.appendingPathComponent(".git"))
            let destination = outer.appendingPathComponent("audio")
            let rejected = try child(.tones, directory: destination, cwd: inner)
            try expect(rejected.code == CaptureError.Kind.repository.rawValue && !rejected.ready && !rejected.outputCreated, rejected.log)
            let allowed = try child(.tones, directory: fixtures.appendingPathComponent("outside"), cwd: inner)
            try expect(allowed.code == 0 && allowed.ready && allowed.outputCreated, allowed.log)
        }
        try await test("writer rejects closed writes as capture 14") {
            let writer = try WAVWriter(url: fixtures.appendingPathComponent("closed-writer.wav"))
            writer.close()
            let buffer = singleFrameBuffer()
            for frames: AVAudioFrameCount in [0, 1] {
                buffer.frameLength = frames
                do { try writer.write(buffer); throw TestFailure(message: "Closed writer accepted a write") }
                catch let error as CaptureError {
                    try expect(error.kind == .capture && error.kind.rawValue == 14, "Closed write must be capture error 14")
                }
            }
        }
        try await test("writer ignores empty buffers") {
            let writer = try WAVWriter(url: fixtures.appendingPathComponent("empty-writer.wav"))
            defer { writer.close() }
            let empty = singleFrameBuffer(frames: 0)
            do { try writer.write(empty) }
            catch { throw TestFailure(message: "Empty writer buffer was rejected: \(error)") }
            try expect(writer.frames == 0, "Empty buffer added frames")
        }
        try await test("conversion preserves buffer continuity, held tail, and format-change flush") {
            func render(_ name: String, segmented: Bool) throws -> [Float] {
                let url = fixtures.appendingPathComponent(name + ".wav")
                let writer = try WAVWriter(url: url)
                for (rate, total) in [(44_100.0, 4410), (32_000.0, 3200)] {
                    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
                    var position = 0
                    let initialChunks = [31, 509]
                    for size in segmented ? initialChunks + [total - initialChunks.reduce(0, +)] : [total] {
                        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(size))!
                        buffer.frameLength = UInt32(size)
                        for i in 0..<size {
                            buffer.floatChannelData![0][i] = Float(0.3 * sin(2 * .pi * 440 * Double(position + i) / rate))
                        }
                        try writer.write(buffer)
                        position += size
                    }
                    if rate == 44_100 {
                        try expect(writer.frames > 0 && writer.frames < 4800, "Resampler did not hold a tail")
                    }
                }
                try expect(writer.frames > 4800 && writer.frames < 9600, "Format change lost the first segment or no final tail")
                try writer.flush()
                try expect(writer.frames == 9600, "Flush lost samples across format change: \(writer.frames)")
                writer.close()
                let file = try AVAudioFile(forReading: url)
                let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))!
                try file.read(into: buffer)
                return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            }
            let whole = try render("whole", segmented: false)
            let chunks = try render("chunks", segmented: true)
            try expect(whole.count == chunks.count, "Chunking changed duration")
            try expect(zip(whole, chunks).allSatisfy { abs($0 - $1) < 0.0001 }, "Chunking broke sample continuity")
            let peak = chunks.map { abs($0) }.max() ?? 0
            try expect(peak > 0.29 && peak < 0.31, "Conversion amplitude outside bounds: \(peak)")
        }
        try await test("late microphone and system buffers during stop and after close are ignored") {
            let directory = fixtures.appendingPathComponent("late")
            let result = try child(.lateBuffers, directory: directory)
            try expect(result.code == 0 && result.ready, result.log)
            let folder = directory.appendingPathComponent(try FileManager.default.contentsOfDirectory(atPath: directory.path).first!)
            try checkWAV(folder.appendingPathComponent("me.wav"), tones: [440, 660], maximumMagnitude: 0.085, absent: [990])
            try checkWAV(folder.appendingPathComponent("them.wav"), tones: [880], absent: [990])
            try expect(result.proof && result.counts == ["me": 9600, "them": 9600], "Shutdown proof missing: counts=\(result.counts), closed=\(result.proof)")
            let final = try ["me", "them"].map { Data(SHA256.hash(data: try Data(contentsOf: folder.appendingPathComponent($0 + ".wav")))) }
            try expect(result.closedHashes == final, "Post-close audio changed files")
        }
        try await test("injected Main enforces repository output guard") {
            let directory = fixtures.appendingPathComponent("guard")
            let destination = repo.appendingPathComponent(".build/forbidden-output-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: destination) }
            let result = try child(.tones, directory: directory, arguments: ["record", "--output-dir", destination.path])
            try expect(result.code == CaptureError.Kind.repository.rawValue && !result.ready && !result.outputCreated, result.log)
        }
        try await test("injected Main rejects cwd repository output") {
            let destination = fixtures.appendingPathComponent("child-repo/audio")
            let result = try child(.tones, directory: fixtures.appendingPathComponent("cwd-guard"), arguments: ["record", "--output-dir", destination.path])
            try expect(result.code == CaptureError.Kind.repository.rawValue && !result.ready && !result.outputCreated, result.log)
        }
        try await test("second Control-C forces hung shutdown exit") {
            let result = try child(.hang, directory: fixtures.appendingPathComponent("hang"), signals: [SIGINT, SIGINT])
            try expect(result.code == 130, "Second interrupt did not force exit")
        }
        try await test("relative output rejected by Main") {
            let result = try child(.tones, directory: fixtures, arguments: ["record", "--output-dir", "relative"])
            try expect(result.code == CaptureError.Kind.arguments.rawValue && !result.ready && !result.outputCreated, result.log)
        }
        try await test("runtime repository discovery and moved repository path guard") {
            func resolvedPath(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
            try expect(runtimeRepositories().map(resolvedPath).contains(resolvedPath(repo)), "Repository not found at runtime")
            let moved = fixtures.appendingPathComponent("MovedRepo")
            try FileManager.default.createDirectory(at: moved.appendingPathComponent(".git"), withIntermediateDirectories: true)
            let original = FileManager.default.currentDirectoryPath
            defer { _ = FileManager.default.changeCurrentDirectoryPath(original) }
            try expect(FileManager.default.changeCurrentDirectoryPath(moved.path), "Cannot change test directory")
            try expect(runtimeRepositories().map(resolvedPath).contains(resolvedPath(moved)), "Moved repository not found")
            let link = fixtures.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: moved)
            for destination in [moved, moved.appendingPathComponent("audio"), URL(fileURLWithPath: moved.path.uppercased()).appendingPathComponent("audio"), link.appendingPathComponent("audio")] {
                do { try validateDestination(destination, repo: moved); throw TestFailure(message: "Accepted repository destination: \(destination.path), resolved: \(destination.resolvingSymlinksInPath().path), repo: \(moved.resolvingSymlinksInPath().path)") }
                catch is CaptureError {}
            }
            try validateDestination(outputDirectory(), repo: moved)
        }
        try await appTests(test, fixtures: fixtures)
        if selected != nil { try expect(count == 1, "Selected test did not run") }
        print("\(count) tests passed")
    }
}
