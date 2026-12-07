import SwiftUI
import AppKit

struct RecorderMenu: View {
    @ObservedObject var model: MenuModel
    var quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Meeting Recorder").font(.headline)
            Text(model.status.message).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { if model.active { await model.stop() } else { await model.start() } }
            } label: {
                HStack(spacing: 10) {
                    if model.active { Circle().fill(.red).frame(width: 12, height: 12) }
                    Text(model.active ? "Stop" : "Start recording").font(.title3.weight(.semibold))
                    Spacer()
                    if model.active { Text(durationLabel(model.elapsed)).monospacedDigit() }
                }.padding(10).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.busy)
            Divider()
            Text("Recent recordings").font(.subheadline.weight(.semibold))
            if model.recent.isEmpty { Text("No recordings yet").foregroundStyle(.secondary) }
            ForEach(model.recent) { recording in
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([recording.directory])
                } label: {
                    HStack {
                        Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                        Spacer()
                        Text(durationLabel(recording.duration)).monospacedDigit().foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Divider()
            Button("Open recordings folder") {
                do {
                    for repo in runtimeRepositories() { try validateDestination(model.root, repo: repo) }
                    try FileManager.default.createDirectory(at: model.root, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(model.root)
                } catch { NSSound.beep() }
            }
            Button("Quit", action: quit).keyboardShortcut("q")
        }
        .padding(20).frame(width: 360).background(.background)
        .onAppear { model.refresh() }
    }
}
