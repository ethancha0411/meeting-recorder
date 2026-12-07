#if TESTING
import SwiftUI
import AppKit

enum PreviewState: String, CaseIterable {
    case ready, recording, needsMicrophone = "needs-microphone", reopen = "reopen-the-app", quitting, error
}

@main struct MenuPreviews {
    @MainActor static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw CaptureError("Supply an output directory", kind: .arguments) }
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-menu-preview-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<3 {
            try makeTestRecording(root.appendingPathComponent(UUID().uuidString),
                date: Date(timeIntervalSince1970: 1_796_400_000 - Double(i) * 86400), frames: (i + 1) * 48000)
        }
        for state in PreviewState.allCases {
            let permissions = StandInPermissions(), session = StandInSession(), clock = TestClock()
            if state == .needsMicrophone { permissions.value = Permissions(screen: true, microphone: false, device: true) }
            if state == .reopen { permissions.value = Permissions(screen: false, microphone: true, device: true) }
            if state == .error { session.failOnStart = .noSamples }
            let model = MenuModel.testing(root: root, permissions: permissions, now: { clock.date }) { _, _ in session }
            if state == .recording || state == .error || state == .reopen { await model.start() }
            if state == .quitting { await model.prepareToTerminate(reply: {}) }
            if state == .recording { clock.advance(42); await model.tick() }
            let view = RecorderMenu(model: model, quit: {}).environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let cgImage = renderer.cgImage,
                  let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                throw CaptureError("Offscreen rendering is unavailable in this login session")
            }
            let path = output.appendingPathComponent(state.rawValue + ".png")
            try data.write(to: path)
            print(path.path)
        }
    }
}
#endif
