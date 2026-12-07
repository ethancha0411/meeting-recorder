import Foundation
import AVFoundation
import ScreenCaptureKit
import CryptoKit

#if TESTING
let testSampleRate: Double = 48_000
enum TestStatus: String {
    case files, screenDenied, microphoneDenied, noDevice, tones, silentSystem, zeroSystem, emptyMicrophone, sourceFailure, hang, lateBuffers, stopFailure, firstThenStop, firstThenFail, failThenThrow, throwingStop, firstThenFlush
}
enum TestPhase: String, CaseIterable { case ready, stopping, delivered, closed, proof, flushFailed }
final class TestSource: CaptureSource {
    static var status: TestStatus? { ProcessInfo.processInfo.environment["LISTENER_TEST_SOURCE"].flatMap(TestStatus.init(rawValue:)) }
    static func mark(_ phase: TestPhase) {
        if let path = ProcessInfo.processInfo.environment["LISTENER_TEST_STATE"] {
            FileManager.default.createFile(atPath: path + "." + phase.rawValue, contents: nil)
        }
    }
    let recording: Recording
    let status: TestStatus
    let sink: Capture
    init(recording: Recording, status: TestStatus) {
        self.recording = recording; self.status = status; sink = Capture(recording: recording)
    }
    var late: Bool { status == .lateBuffers || (status == .files && ProcessInfo.processInfo.environment["LISTENER_FILE_LATE"] == "1") }
    func start() async throws {
        if status == .files {
            try feedFiles()
            try prepareInFlight()
            Self.mark(.delivered)
            return
        }
        recording.queue.sync {
            if status == .sourceFailure { recording.fail("Injected source failure"); return }
            if status != .emptyMicrophone {
                deliver(frequencies: [440, 660], rate: late ? testSampleRate : 44_100, type: .microphone)
            }
            if status != .silentSystem { deliver(frequencies: [status == .zeroSystem ? 0 : 880], rate: testSampleRate, type: .audio) }
        }
        if status == .firstThenStop { recording.fail(CaptureError("First failure", kind: .noSamples)) }
        try prepareInFlight()
    }
    func prepareInFlight() throws {
        guard late else { return }
        try recording.queue.sync {
            let frames = recording.stateFramesForTest
            if let path = ProcessInfo.processInfo.environment["LISTENER_TEST_STATE"] {
                try JSONSerialization.data(withJSONObject: ["me": frames.0, "them": frames.1]).write(to: URL(fileURLWithPath: path + ".counts"))
            }
            // The first route accepts and copies audio, requests stop, then queues its write behind stop.
            sink.beforeEnqueue = { [recording] in recording.requestStop() }
            deliver(frequencies: [990], rate: testSampleRate, type: .microphone)
            deliver(frequencies: [990], rate: testSampleRate, type: .audio)
        }
        recording.queue.sync {}
    }
    func deliver(frequencies: [Double], rate: Double, type: SCStreamOutputType) {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: UInt32(frequencies.count))!
        var position = 0
        let initialChunks = [127, 2048]
        let remaining = Int(rate / 5) - initialChunks.reduce(0, +)
        let tailChunks = stride(from: 0, to: remaining, by: 960).map { min(960, remaining - $0) }
        for size in initialChunks + tailChunks {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(size))!
            buffer.frameLength = buffer.frameCapacity
            for (channel, frequency) in frequencies.enumerated() {
                for i in 0..<Int(buffer.frameLength) {
                    buffer.floatChannelData![channel][i] = Float(0.3 * sin(2 * .pi * frequency * Double(position + i) / rate))
                }
            }
            for frames in [0, Int(buffer.frameLength), 0] {
                guard let sample = try? makeSample(buffer, frames: frames, position: Int64(position)) else {
                    recording.fail("Cannot create generated sample."); return
                }
                sink.route(sample, type: type)
                // Poison capture storage before queued writes can consume it.
                if frames > 0 {
                    guard let block = sample.dataBuffer else { recording.fail("Generated sample has no storage to poison."); return }
                    let result = CMBlockBufferFillDataBytes(with: 0, blockBuffer: block,
                        offsetIntoDestination: 0, dataLength: CMBlockBufferGetDataLength(block))
                    guard result == noErr else { recording.fail("Cannot poison generated sample (\(result))."); return }
                }
            }
            position += size
        }
    }
    func stop() async throws {
        if status == .firstThenFlush {
            // Produce a real destination-validation error before finish flushes the files.
            do { try validateDestination(recording.directory, repo: recording.directory) }
            catch let error as CaptureError { recording.fail(error) }
        }
        if status == .firstThenFail || status == .failThenThrow {
            recording.fail(CaptureError("First failure", kind: .noSamples))
            recording.fail(CaptureError("Later failure", kind: .capture))
        }
        if status == .firstThenStop || status == .failThenThrow || status == .throwingStop { throw CaptureError("Injected stop error", kind: .capture) }
        if status == .stopFailure { recording.fail("Injected stop failure") }
        if status == .hang {
            Self.mark(.stopping)
            try await Task.sleep(for: .seconds(60))
        }
    }
    func afterClose() throws {
        guard late else { return }
        for side in ["me", "them"] {
            let data = try Data(contentsOf: recording.directory.appendingPathComponent(side + ".wav"))
            if let path = ProcessInfo.processInfo.environment["LISTENER_TEST_STATE"] {
                try Data(SHA256.hash(data: data)).write(to: URL(fileURLWithPath: path + ".closed-" + side))
            }
        }
        Self.mark(.closed)
        let format = AVAudioFormat(standardFormatWithSampleRate: testSampleRate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
        buffer.frameLength = 960
        for i in 0..<960 { buffer.floatChannelData![0][i] = 0.2 }
        let caught = recording.queue.sync { recording.probeClosed(buffer) }
        if let path = ProcessInfo.processInfo.environment["LISTENER_TEST_STATE"] {
            try JSONSerialization.data(withJSONObject: ["closedRejected": caught]).write(to: URL(fileURLWithPath: path + ".proof"))
        }
        recording.queue.sync {
            deliver(frequencies: [990], rate: testSampleRate, type: .audio)
            deliver(frequencies: [990], rate: testSampleRate, type: .microphone)
        }
    }
    func makeSample(_ buffer: AVAudioPCMBuffer, frames: Int, position: Int64) throws -> CMSampleBuffer {
        let format = buffer.format
        let rate = CMTimeScale(format.sampleRate)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
            presentationTimeStamp: CMTime(value: position, timescale: rate), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let result = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        guard result == noErr, let sample else { throw CaptureError("Cannot create test sample (\(result)).") }
        if frames > 0 {
            let copied = CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList)
            guard copied == noErr else { throw CaptureError("Cannot copy test sample (\(copied)).") }
        }
        CMSampleBufferSetDataReady(sample)
        return sample
    }
    func feedFiles() throws {
        let env = ProcessInfo.processInfo.environment
        let streams = try [("LISTENER_FILE_ME", SCStreamOutputType.microphone), ("LISTENER_FILE_THEM", .audio)].map { key, type -> (AVAudioFile, SCStreamOutputType) in
            guard let path = env[key] else { throw CaptureError("Missing fixture path") }
            return (try AVAudioFile(forReading: URL(fileURLWithPath: path)), type)
        }
        while streams.contains(where: { $0.0.framePosition < $0.0.length }) {
            for (file, type) in streams {
                let format = file.processingFormat
                guard format.sampleRate == testSampleRate, format.channelCount <= 2 else { throw CaptureError("Invalid fixture format") }
                let end = file.length
                if file.framePosition < end {
                    let count = AVAudioFrameCount(min(960, end - file.framePosition))
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { throw CaptureError("Cannot allocate file buffer") }
                    let position = file.framePosition
                    try file.read(into: buffer, frameCount: count)
                    for frames in (env["LISTENER_FILE_EMPTY"] == "1" ? [0, Int(buffer.frameLength)] : [Int(buffer.frameLength)]) {
                        let sample = try makeSample(buffer, frames: frames, position: position)
                        recording.queue.sync { sink.route(sample, type: type) }
                    }
                }
            }
        }
        recording.queue.sync {}
    }
}
#endif
