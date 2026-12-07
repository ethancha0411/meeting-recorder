import Foundation
import AVFoundation
import ScreenCaptureKit

protocol CaptureSource {
    func start() async throws
    func stop() async throws
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, CaptureSource {
    let recording: Recording
    #if TESTING
    var beforeEnqueue: (() -> Void)?
    #endif
    private var stream: SCStream?
    private let microphoneID: String?
    init(recording: Recording, microphoneID: String? = nil) { self.recording = recording; self.microphoneID = microphoneID }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw CaptureError("No display source is available.") }
        guard let microphoneID else { throw CaptureError("No microphone is available.", kind: .noMicrophone) }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)
        config.capturesAudio = true
        config.captureMicrophone = true
        config.microphoneCaptureDeviceID = microphoneID
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 1
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: recording.queue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: recording.queue)
        try await stream.startCapture()
    }

    func stop() async throws { try await stream?.stopCapture() }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        recording.fail("Capture source failed: \(error.localizedDescription)")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        route(sample, type: type)
    }

    func route(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        guard recording.acceptsAudio else { return }
        guard sample.isValid else { recording.fail("Capture source returned invalid audio."); return }
        guard sample.numSamples > 0 else { return }
        guard let description = sample.formatDescription else {
            recording.fail("Capture source returned invalid audio.")
            return
        }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else {
            recording.fail("Capture source returned invalid audio.")
            return
        }
        buffer.frameLength = buffer.frameCapacity
        let result = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList)
        guard result == noErr else {
            recording.fail("Cannot read capture source audio (\(result)).")
            return
        }
        #if TESTING
        let hook = beforeEnqueue
        beforeEnqueue = nil
        hook?()
        #endif
        recording.queue.async { self.recording.write(buffer, microphone: type == .microphone) }
    }
}
