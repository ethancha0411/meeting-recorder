import Foundation

@main struct Main {
    static func main() async {
        setbuf(stdout, nil)
        do { try await run() }
        catch { fputs("FAILED: \(error)\n", stderr); exit((error as? CaptureError)?.kind.rawValue ?? CaptureError.Kind.capture.rawValue) }
    }
    @MainActor static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--help"] || args == ["help"] {
            print("""
            meeting-listener record [--output-dir PATH]
            Manually start microphone and system audio recording. Stop with Ctrl-C or SIGTERM.
            Writes me.wav (microphone) and them.wav (system), mono 48 kHz 16-bit PCM.
            Default: ~/Documents/MeetingListener/recordings/<timestamp>/
            Both recording permissions must already be allowed; this tool never requests them.
            meeting-listener preflight    Read permission status without starting capture.
            """)
            return
        }
        if args == ["preflight"] {
            let p = Permissions.read()
            print("Screen & System Audio Recording: \(p.screen ? "allowed" : "not allowed")")
            print("Microphone: \(p.microphone ? "allowed" : "not allowed")")
            try p.validate()
            print("READY: both permissions allowed. Device availability is checked only when recording. Capture was not started.")
            return
        }
        guard args == ["record"] || (args.count == 3 && args[0] == "record" && args[1] == "--output-dir") else {
            throw CaptureError("Unknown arguments. Run meeting-listener --help.", kind: .arguments)
        }
        let permissions = Permissions.read(checkDevice: true)
        try permissions.validate()
        if args.count == 3 && !NSString(string: args[2]).isAbsolutePath { throw CaptureError("--output-dir requires an absolute path.", kind: .arguments) }
        let directory = outputDirectory(base: args.count == 3 ? URL(fileURLWithPath: args[2]) : nil)
        let session = RecordingSession(directory: directory, permissions: permissions, handlesSignals: true)
        try await session.start()
        #if TESTING
        TestSource.mark(.ready)
        #endif
        while true {
            try await Task.sleep(for: .seconds(1))
            session.poll()
            guard let state = session.snapshot else { break }
            if state.failure != nil || state.stopping { break }
            print("RECORDING — me: \(state.me / 48_000)s, them: \(state.them / 48_000)s — Ctrl-C to stop")
        }
        try await session.stop()
    }
}
