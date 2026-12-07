import SwiftUI
import AppKit

@MainActor final class RecorderAppDelegate: NSObject, NSApplicationDelegate {
    let model = MenuModel.production()
    private var terminationPending = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        Task {
            await model.prepareToTerminate {
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}

@main struct MeetingRecorderApp: App {
    @NSApplicationDelegateAdaptor(RecorderAppDelegate.self) private var delegate
    var body: some Scene {
        MenuBarExtra {
            RecorderMenu(model: delegate.model) {
                NSApplication.shared.terminate(nil)
            }
        } label: {
            RecorderLabel(model: delegate.model)
        }.menuBarExtraStyle(.window)
    }
}

private struct RecorderLabel: View {
    @ObservedObject var model: MenuModel
    var body: some View {
        Label("Meeting Recorder", systemImage: model.active ? "record.circle.fill" : "mic.circle")
    }
}
