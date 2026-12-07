#!/usr/bin/env python3
"""Mutation check: make deliberate small breaks in temporary source copies, rebuild,
and require the named test or check to fail. The unmodified baseline must pass first.
Timeouts and crashes do not count as caught breaks. The committed source is never
modified.

Usage: python3 scripts/prove-checks-fail.py [--only NAME ...]
Repeat --only to select more than one name.
The recorded-meeting baseline needs AMI test data; see the "Test data" section of
CONTRIBUTING.md. Missing data or ffmpeg exits with status 2 before any builds or checks.
A full run takes about 15 minutes.
"""
import argparse
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import wave
import zipfile

ROOT = Path(__file__).resolve().parent.parent
BASE = ROOT / '.build/mutants'
LATE = 'late microphone and system buffers during stop and after close are ignored'
SIGNAL = 'Main capture/copy/routing, stereo averaging, resampler flush, empty buffers, signal 2'
GUARD = 'injected Main enforces repository output guard'
QUICK_CHECKS = (2, 3, 4, 5)
CONVERSION = 'conversion preserves buffer continuity, held tail, and format-change flush'
APP_MAIN_TESTS = ('app real delegate waits for save before reply', 'app real Quit stays available while busy',
                  'app real delegate overlapping termination replies once')


def defect(name, broken, file, old, new, recorded=None, swift=(), kind="recorder", edits=(), swift_pass=()):
    return dict(kind=kind, name=name, broken=broken, file=file, old=old, new=new,
                recorded=[recorded] if recorded else [], swift=swift, edits=edits, swift_pass=swift_pass)


DEFECTS = [
    defect('swallowed-flush-error', 'ignore a real flush/save failure', 'Sources/Core.swift',
           r'if self.failure == nil { self.failure = error as? CaptureError ?? CaptureError("Audio flush failed: \(error)") }',
           '_ = error', swift=('Main flush error fails the run',), kind='recorder'),
    defect('flush-last-error-wins', 'overwrite the first real error with a flush failure', 'Sources/Core.swift',
           r'if self.failure == nil { self.failure = error as? CaptureError ?? CaptureError("Audio flush failed: \(error)") }',
           r'self.failure = error as? CaptureError ?? CaptureError("Audio flush failed: \(error)")',
           swift=('Main flush error keeps the first error',), kind='recorder'),
    defect('closed-write-wrong-exit', 'let a closed write use a number other than 14', 'Sources/Core.swift',
           'capture = 14', 'capture = 17', swift=('writer rejects closed writes as capture 14',), kind='direct'),
    defect('unlisted-injection-key', 'add a test-only environment lookup without listing its key', 'Tests/TestSource.swift',
           '    static func mark(_ phase: TestPhase) {',
           '    static func mark(_ phase: TestPhase) {\n        _ = ProcessInfo.processInfo.environment["LISTENER_TEST_UNLISTED"]',
           swift=('injection key list covers recorder source literals',), kind='direct'),
    defect('write-last-error-wins', 'overwrite the first failure on write', 'Sources/Core.swift',
           r'catch { if failure == nil { failure = CaptureError("Audio write failed: \(error)") } }',
           r'catch { failure = CaptureError("Audio write failed: \(error)") }',
           swift=('Recording write preserves first typed failure',), kind='direct'),
    defect('last-error-wins', 'overwrite the first typed failure', 'Sources/Core.swift',
           'queue.async { if self.failure == nil { self.failure = error } }',
           'queue.async { self.failure = error }', swift=('Main preserves first typed failure',), kind='recorder'),
    defect('stop-error-wins', 'overwrite the first failure during shutdown', 'Sources/Session.swift',
           'do { try await capture?.stop() } catch { remember(error) }',
           'do { try await capture?.stop() } catch { firstError = (error as? CaptureError) ?? CaptureError("Shutdown failed") }',
           swift=('Main preserves first typed failure',), kind='recorder'),
    defect('nearest-repo-only', 'stop walking at the nearest git repository', 'Sources/Core.swift',
           '{ repositories.append(directory) }', '{ repositories.append(directory); break }',
           swift=('Main rejects outer repository output',), kind='recorder'),
    defect('stereo-sum', 'sum channels instead of average', 'Sources/Core.swift',
           'sum / Float(planar.format.channelCount)', 'sum', (2, 'stereo to mono'), (SIGNAL,)),
    defect('routing-swap', 'swap me and them writes', 'Sources/Core.swift',
           '(microphone ? me : them).write(buffer)', '(microphone ? them : me).write(buffer)',
           (7, 'speaker levels'), (SIGNAL,)),
    defect('drop-last', 'drop final file chunk in both streams', 'Tests/TestSource.swift',
           'recording.queue.sync { sink.route(sample, type: type) }',
           'if file.framePosition < end { recording.queue.sync { sink.route(sample, type: type) } }', (3, 'empty chunks')),
    defect('inflight-write', 'remove stopped write guard', 'Sources/Core.swift',
           '        guard acceptsAudio else { return }\n', '', (5, 'late shutdown'), (LATE,)),
    defect('closed-file', 'silently accept writes to closed files', 'Sources/Core.swift',
           'guard let file else { throw CaptureError("WAV file is closed.", kind: .capture) }',
           'guard let file else { return }', (5, 'late shutdown'), (LATE,)),
    defect('empty-path', 'discard data after empty chunks', 'Tests/TestSource.swift',
           '[0, Int(buffer.frameLength)] : [Int(buffer.frameLength)]', '[0] : [Int(buffer.frameLength)]',
           (3, 'empty chunks')),
    defect('offset-lsb', 'add one LSB to every normalized sample', 'Sources/Core.swift',
           'sum / Float(planar.format.channelCount)', 'sum / Float(planar.format.channelCount) + 1.0 / 32768',
           (4, 'silence gap')),
    defect('swallow-stop-error', 'ignore capture failures after stopping', 'Sources/Core.swift',
           'queue.async { if self.failure == nil { self.failure = error } }',
           'queue.async { if !self.stopping && self.failure == nil { self.failure = error } }',
           swift=('Main fails for stopFailure',)),
    defect('cwd-only', 'check only cwd repository', 'Sources/Session.swift',
           'for repo in runtimeRepositories()', 'for repo in runtimeRepositories().prefix(1)', swift=(GUARD,)),
    defect('executable-only', 'check only executable repository', 'Sources/Session.swift',
           'for repo in runtimeRepositories()', 'for repo in runtimeRepositories().suffix(1)',
           swift=('injected Main rejects cwd repository output',)),
    defect('skip-repo', 'skip destination guard entirely', 'Sources/Session.swift',
           'for repo in runtimeRepositories() { try validateDestination(directory, repo: repo) }', '', swift=(GUARD,)),
    defect('early-output', 'create output parent before repository rejection', 'Sources/Session.swift',
           'for repo in runtimeRepositories() { try validateDestination(directory, repo: repo) }',
           'try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true); for repo in runtimeRepositories() { try validateDestination(directory, repo: repo) }', swift=(GUARD,)),
    defect('zero-contamination', 'put untested tone in zero system stream', 'Tests/TestSource.swift',
           'status == .zeroSystem ? 0 : 880', 'status == .zeroSystem ? 220 : 880',
           swift=('measured zero-level system audio is reported as silent',)),
    defect('silent-mic-missing', 'omit microphone in silent-system case', 'Tests/TestSource.swift',
           'status != .emptyMicrophone {', 'status != .emptyMicrophone && status != .silentSystem {',
           swift=('Main silent system clean stop produces valid empty WAV',)),
    defect('conversion-gain', 'double conversion gain for mono inputs', 'Sources/Core.swift',
           'sum / Float(planar.format.channelCount)',
           'sum / Float(planar.format.channelCount) * (planar.format.channelCount == 1 ? 2 : 1)', swift=(CONVERSION,), kind="direct"),
]
for definition in DEFECTS:
    if definition['name'] == 'offset-lsb':
        definition['recorded'].append((3, 'empty chunks'))
DEFECTS += [
    defect('ready-marker', 'omit recording-ready marker on clean stop', 'Sources/Main.swift',
           'TestSource.mark(.ready)', 'TestSource.mark(.delivered); session.requestStop()', swift=(SIGNAL,)),
    defect('closed-content', 'alter one WAV data byte after the close snapshot', 'Tests/TestSource.swift',
           '        Self.mark(.closed)',
           '''        Self.mark(.closed)
        for side in ["me", "them"] {
            let url = recording.directory.appendingPathComponent(side + ".wav")
            var data = try Data(contentsOf: url)
            data[data.count - 1] ^= 1
            try data.write(to: url)
        }''', (5, 'late shutdown'), (LATE,)),
    defect('zero-lsb', 'add one LSB only to exactly zero samples', 'Sources/Core.swift',
           'sum / Float(planar.format.channelCount)',
           'sum / Float(planar.format.channelCount) + (sum == 0 ? 1.0 / 32768 : 0)', (4, 'zero system')),
    defect('silent-mic-tone', 'replace microphone tones when system is silent', 'Tests/TestSource.swift',
           'deliver(frequencies: [440, 660], rate: late ? testSampleRate : 44_100, type: .microphone)',
           'deliver(frequencies: status == .silentSystem ? [220] : [440, 660], rate: late ? testSampleRate : 44_100, type: .microphone)',
           swift=('Main silent system clean stop produces valid empty WAV',)),
]
for code, test in [(10,'Main denied status: screenDenied'), (11,'Main denied status: microphoneDenied'),
                   (12,'Main denied status: noDevice'), (13,'Main fails for emptyMicrophone'),
                   (14,'Main fails for sourceFailure'), (15,'relative output rejected by Main'), (16,GUARD)]:
    DEFECTS.append(defect('exit-%d' % code, 'map typed exit %d to 99' % code, 'Sources/Main.swift',
                         'exit((error as? CaptureError)?.kind.rawValue ?? CaptureError.Kind.capture.rawValue)',
                         'let code = (error as? CaptureError)?.kind.rawValue ?? CaptureError.Kind.capture.rawValue; exit(code == %d ? 99 : code)' % code,
                         swift=(test,)))
for key in (json.loads((ROOT/'Tests/InjectionKeys.json').read_text()) +
            json.loads((ROOT/'Tests/InjectionSymbols.json').read_text())):
    DEFECTS.append(defect('production-'+key.lower(), 'leak injection key into production artifact', 'Sources/Main.swift',
                         '        setbuf(stdout, nil)', '        setbuf(stdout, nil)\n        print("%s")' % key,
                         swift=('production executable excludes test injection',), kind="production"))
    DEFECTS.append(defect('production-app-'+key.lower(), 'leak injection key into production app', 'Sources/MenuModel.swift',
                         '    static func production() -> MenuModel {',
                         '    static func production() -> MenuModel {\n        print("%s")' % key,
                         swift=('production executable excludes test injection',), kind="production-app"))

# Remove a real hook's guard as well as checking deliberate byte leaks of every listed key.
for kind, name in [('production', 'production-make-capture-hook'),
                   ('production-app', 'production-app-make-capture-hook')]:
    DEFECTS.append(defect(name, 'include the test capture factory in production', 'Sources/Session.swift',
                         '    #if TESTING\n    var makeCaptureForTest: ((Recording) -> CaptureSource)?\n    #endif',
                         '    var makeCaptureForTest: ((Recording) -> CaptureSource)?',
                         swift=('production executable excludes test injection',), kind=kind))


DEFECTS += [
    defect('format-rate', 'write a 16 kHz WAV header', 'Sources/Core.swift',
           'AVSampleRateKey: 48_000', 'AVSampleRateKey: 16_000', (1, 'format')),
    defect('length-drop', 'drop 160 ms from microphone', 'Tests/TestSource.swift',
           'recording.queue.sync { sink.route(sample, type: type) }',
           'if type != .microphone || position >= 7680 { recording.queue.sync { sink.route(sample, type: type) } }', (6, 'length')),
    defect('partial-mix', 'mix 50 percent of system signal into microphone', 'Tests/TestSource.swift',
           'try file.read(into: buffer, frameCount: count)',
           '''try file.read(into: buffer, frameCount: count)
                    if type == .microphone {
                        let other = streams[1].0
                        let savedPosition = other.framePosition
                        other.framePosition = position
                        let mixed = AVAudioPCMBuffer(pcmFormat: other.processingFormat, frameCapacity: count)!
                        try other.read(into: mixed, frameCount: count)
                        other.framePosition = savedPosition
                        for i in 0..<Int(min(buffer.frameLength, mixed.frameLength)) {
                            buffer.floatChannelData![0][i] += 0.5 * mixed.floatChannelData![0][i]
                        }
                    }''', (7, 'speaker levels')),
    defect('capture-empty-guard', 'reject empty capture buffers', 'Sources/Capture.swift',
           'guard sample.numSamples > 0 else { return }',
           'guard sample.numSamples > 0 else { recording.fail("Empty sample"); return }', (3, 'empty chunks')),
    defect('writer-empty-guard', 'reject empty writer buffers', 'Sources/Core.swift',
           'guard input.frameLength > 0 else { return }',
           'guard input.frameLength > 0 else { throw CaptureError("Empty buffer") }',
           swift=('writer ignores empty buffers',), kind='direct'),
]


DEFECTS += [
    defect('app-error-map', 'swap two typed error messages', 'Sources/MenuModel.swift',
           'case .noSamples: return "Microphone gave no sound"\n            case .capture: return "Recording stopped because of an error"',
           'case .noSamples: return "Recording stopped because of an error"\n            case .capture: return "Microphone gave no sound"',
           swift=('app maps every typed error',), kind='app'),
    defect('app-double-start', 'allow Start while already recording', 'Sources/MenuModel.swift',
           '        guard !active && !busy else { return }\n        busy = true',
           '        guard !busy else { return }\n        busy = true',
           swift=('app ignores duplicate Start and idle Stop',), kind='app'),
    defect('app-idle-stop', 'create and stop a session while idle', 'Sources/MenuModel.swift',
           '        guard active && !busy, let session else { return }',
           '        guard !busy else { return }\n        let session = self.session ?? makeSession(outputDirectory(base: root), permissions.read())',
           swift=('app ignores duplicate Start and idle Stop',), kind='app'),
    defect('app-running-error-no-stop', 'leave a failed recording running on tick', 'Sources/MenuModel.swift',
           'if session.firstError != nil { await stop() }', '_ = session.firstError',
           swift=('app maps every typed error', 'app running error saves through shared session finish'), kind='app'),
    defect('app-stop-error-kind', 'replace a typed stop failure with a generic capture failure', 'Sources/MenuModel.swift',
           'catch { failure = session.firstError?.kind ?? (error as? CaptureError)?.kind ?? .capture }\n        active = false;',
           'catch { failure = .capture }\n        active = false;',
           swift=('app maps every typed error',), kind='app'),
    defect('app-busy-start', 'allow Start while the first Start is awaiting its session', 'Sources/MenuModel.swift',
           '        guard !active && !busy else { return }\n        busy = true',
           '        guard !active else { return }\n        busy = true',
           swift=('app ignores Start while starting or saving',), kind='app'),
    defect('app-frozen-timer', 'leave elapsed time at zero', 'Sources/MenuModel.swift',
           'elapsed = max(0, now().timeIntervalSince(started))', 'elapsed = 0',
           swift=('app Start Stop and advancing timer',), kind='app'),
    defect('app-unlimited-recent', 'return all recordings', 'Sources/MenuModel.swift',
           '.prefix(5).map { $0 }', '.map { $0 }',
           swift=('app recent recordings keeps five newest real folders',), kind='app'),
    defect('app-oldest-first', 'sort oldest recordings first', 'Sources/MenuModel.swift',
           '.sorted { $0.date > $1.date }', '.sorted { $0.date < $1.date }',
           swift=('app recent recordings keeps five newest real folders',), kind='app'),
    defect('app-launch-permission', 'request missing permissions at launch', 'Sources/MenuModel.swift',
           'self.makeSession = makeSession\n        refresh()',
           'self.makeSession = makeSession\n        refresh()\n        Task { await permissions.requestMissing(permissions.read()) }',
           swift=('app permissions are requested only on Start',), kind='app'),
    defect('app-skip-finish', 'skip shared finish and flush', 'Sources/Session.swift',
           'do { try recording?.finish() } catch { remember(error) }', 'recording?.close()',
           swift=('app Stop uses shared session finish and flush',), kind='app'),
]


DEFECTS += [
    defect('app-terminate-skip-finish', 'reply without stopping the active session', 'Sources/MenuModel.swift',
           '        await stop()\n        reply()', '        reply()',
           swift=('app termination saves before lifecycle reply',), kind='app'),
    defect('app-terminate-early-reply', 'reply before the pending save finishes', 'Sources/MenuModel.swift',
           '        while busy {\n            await withCheckedContinuation { operationWaiters.append($0) }\n        }\n        session?.limitStopForTermination(now: now, startDeadline: deadline)\n        await stop()\n        reply()',
           '        reply()\n        while busy {\n            await withCheckedContinuation { operationWaiters.append($0) }\n        }\n        session?.limitStopForTermination(now: now, startDeadline: deadline)\n        await stop()',
           swift=('app termination waits for Starting', 'app termination waits for Stopping'), kind='app'),
    defect('app-terminate-busy-ignored', 'ignore Quit during Start or save', 'Sources/MenuModel.swift',
           '    func prepareToTerminate(reply: () -> Void) async {',
           '    func prepareToTerminate(reply: () -> Void) async {\n        guard !busy else { return }',
           swift=('app termination waits for Starting', 'app termination waits for Stopping'), kind='app'),
    defect('app-recent-active', 'include the active session folder', 'Sources/MenuModel.swift',
           'recentRecordings(in: root, excluding: session?.outputFolder)', 'recentRecordings(in: root)',
           swift=('app recent excludes active files throughout session',), kind='app'),
    defect('app-recent-zero-frames', 'keep folders with no audio frames', 'Sources/MenuModel.swift',
           '        guard duration > 0 else { return nil }', '',
           swift=('app recent excludes zero frames and failed empty Start',), kind='app'),
    defect('app-reopen-never', 'never show the screen reopen hint', 'Sources/MenuModel.swift',
           'if requestedScreen && !p.screen { status = .reopenForScreen }',
           'if false { status = .reopenForScreen }',
           swift=('app screen request still denied shows reopen hint',), kind='app'),
    defect('app-reopen-without-request', 'show the reopen hint before requesting screen access', 'Sources/MenuModel.swift',
           'if requestedScreen && !p.screen { status = .reopenForScreen }',
           'if !p.screen { status = .reopenForScreen }',
           swift=('app screen without request has normal permission status',), kind='app'),
    defect('app-terminate-skip-flush', 'close without flushing on termination', 'Sources/Session.swift',
           'do { try recording?.finish() } catch { remember(error) }',
           'if !QuitFlushMutant.skip.wrappedValue { do { try recording?.finish() } catch { remember(error) } }',
           swift=('app termination uses shared flush and keeps first error',), kind='app',
           swift_pass=('app Stop uses shared session finish and flush',),
           edits=(('Sources/MenuModel.swift', '@MainActor final class MenuModel:',
                   'enum QuitFlushMutant { static let skip = TaskLocal(wrappedValue: false) }\n\n@MainActor final class MenuModel:'),
                  ('Sources/MenuModel.swift', '        await stop()\n        reply()',
                   '        await QuitFlushMutant.skip.withValue(true) { await stop() }\n        reply()'))),
    defect('production-app-recent-file-hook', 'include the recent file observer in production', 'Sources/MenuModel.swift',
           '#if TESTING\nvar recentFileOpenedForTest: ((URL) -> Void)?\n#endif',
           'var recentFileOpenedForTest: ((URL) -> Void)?',
           swift=('production executable excludes test injection',), kind='production-app',
           edits=(('Sources/MenuModel.swift',
                   '            #if TESTING\n            recentFileOpenedForTest?(url)\n            #endif',
                   '            recentFileOpenedForTest?(url)'),)),
    defect('app-delegate-terminate-now', 'allow immediate exit from the real delegate', 'Sources/AppMain.swift',
           '        return .terminateLater\n    }', '        return .terminateNow\n    }', swift=(APP_MAIN_TESTS[0],), kind='app-main'),
    defect('app-delegate-drop-reply', 'drop the real delegate reply', 'Sources/AppMain.swift',
           'NSApplication.shared.reply(toApplicationShouldTerminate: true)', '()',
           swift=(APP_MAIN_TESTS[0],), kind='app-main'),
    defect('app-quit-busy-guard', 'ignore the real Quit closure while busy', 'Sources/AppMain.swift',
           'NSApplication.shared.terminate(nil)', 'if !delegate.model.busy { NSApplication.shared.terminate(nil) }',
           swift=(APP_MAIN_TESTS[1],), kind='app-main'),
    defect('app-terminate-permission-not-busy', 'stop waiting while the permission request is pending', 'Sources/MenuModel.swift',
           '            await permissions.requestMissing(p)',
           '            busy = false\n            await permissions.requestMissing(p)\n            busy = true',
           swift=('app termination waits for permission request',), kind='app'),
    defect('app-terminate-failed-start-retains-session', 'retain a failed starting session when quitting', 'Sources/MenuModel.swift',
           'if !active { self.session = nil; refresh() }',
           'if !active && !terminationRequested { self.session = nil; refresh() }',
           swift=('app termination waits for failed Start and releases session',), kind='app'),
]


HUNG_STOP = 'app hung source quit deadline finalizes and keeps first error'
DOUBLE_QUIT = 'app overlapping termination replies once and saves once'
DEFECTS += [
    defect('app-permission-no-deadline', 'wait forever on a permission prompt', 'Sources/MenuModel.swift',
           'if now() >= deadline {', 'if false {',
           swift=('app permission quit deadline releases waiters without starting',), kind='app'),
    defect('app-permission-early-deadline', 'end the permission wait before its named limit', 'Sources/MenuModel.swift',
           'now().addingTimeInterval(QuitWaitLimits.permissionRequest)',
           'now().addingTimeInterval(QuitWaitLimits.permissionRequest / 2)',
           swift=('app permission quit deadline releases waiters without starting',), kind='app'),
    defect('app-capture-setup-no-deadline', 'wait forever on capture setup during Start', 'Sources/Session.swift',
           'if sourceStartDeadline == nil { sourceStartDeadline = startDeadline }', '',
           swift=('app capture setup quit deadline finalizes before late Start returns',), kind='app'),
    defect('app-permission-late-start', 'start after a permission timeout', 'Sources/MenuModel.swift',
           '            guard !permissionWaitExpired else { return }', '',
           swift=('app permission quit deadline releases waiters without starting',), kind='app'),
    defect('app-permission-late-grant-no-check', 'accept a late grant before the permission timer runs', 'Sources/MenuModel.swift',
           '            if let terminationDeadline, now() >= terminationDeadline { expirePermissionWait() }', '',
           swift=('app permission grant past quit deadline is rejected before timer runs',), kind='app'),
    defect('app-capture-late-start-no-cleanup', 'leave a capture source open when Start returns after its deadline', 'Sources/Session.swift',
           '                    if result.expired { try? await capture?.stop() }', '',
           swift=('app capture setup quit deadline finalizes before late Start returns',), kind='app'),
    defect('app-hung-stop-no-deadline', 'wait forever on the source stop', 'Sources/Session.swift',
           'if sourceStopDeadline == nil { sourceStopDeadline = now().addingTimeInterval(QuitWaitLimits.captureSourceStop) }', '',
           swift=(HUNG_STOP,), kind='app'),
    defect('app-hung-stop-early-deadline', 'end the source wait before its named limit', 'Sources/Session.swift',
           'now().addingTimeInterval(QuitWaitLimits.captureSourceStop)',
           'now().addingTimeInterval(QuitWaitLimits.captureSourceStop / 2)',
           swift=(HUNG_STOP,), kind='app'),
    defect('cli-app-stop-deadline', 'apply the app source stop time limit to the CLI', 'Sources/Session.swift',
           '    func stop() async throws { try await finishStop(appNow: nil) }',
           '''    func stop() async throws {
        sourceStopDeadline = Date().addingTimeInterval(QuitWaitLimits.captureSourceStop)
        try await finishStop(appNow: Date.init)
    }''', swift=('CLI stop outlasts app source deadline and finishes cleanly',), kind='app'),
    defect('app-hung-stop-skip-finish', 'close without draining converter tails after a hung stop', 'Sources/Session.swift',
           'do { try recording?.finish() } catch { remember(error) }', 'recording?.close()',
           swift=(HUNG_STOP,), kind='app'),
    defect('app-hung-stop-skip-close', 'leave writers open after a hung stop', 'Sources/Session.swift',
           '        recording?.close()', '', swift=(HUNG_STOP,), kind='app',
           edits=(('Sources/Core.swift', '        close()\n        let state = state()', '        let state = state()'),)),
    defect('app-hung-stop-discard-first-error', 'overwrite the first error with the timeout', 'Sources/Session.swift',
           'do { try await runSourceForApp(.stop, now: appNow) } catch { remember(error) }',
           'do { try await runSourceForApp(.stop, now: appNow) } catch { firstError = error as? CaptureError }',
           swift=(HUNG_STOP,), kind='app'),
    defect('app-failed-start-untimed-stop', 'use untimed cleanup after a failed app Start', 'Sources/Session.swift',
           'if let appStartClock { try await stopForApp(now: appStartClock) }',
           'if appStartClock != nil { try await stop() }',
           swift=('app failed Start cleanup has a quit source deadline',), kind='app'),
    defect('app-second-terminate-replies', 'let each preparation reply', 'Sources/MenuModel.swift',
           '        guard !terminationRequested else { return }\n        terminationRequested = true',
           '        terminationRequested = true', swift=(DOUBLE_QUIT,), kind='app'),
    defect('app-delegate-second-terminate-replies', 'let overlapping delegate requests compete and reply', 'Sources/AppMain.swift',
           '        guard !terminationPending else { return .terminateLater }', '',
           swift=(APP_MAIN_TESTS[2],), kind='app-main',
           edits=(('Sources/MenuModel.swift',
                   '        guard !terminationRequested else { return }\n        terminationRequested = true',
                   '        terminationRequested = true'),)),
    defect('production-app-quit-state-hook', 'expose the quit state hook in production', 'Sources/MenuModel.swift',
           '    #if TESTING\n    var quitStateForTest: (failure: CaptureError.Kind?, waiters: Int) { (failure, operationWaiters.count) }\n    #endif',
           '    var quitStateForTest: (failure: CaptureError.Kind?, waiters: Int) { (failure, operationWaiters.count) }',
           swift=('production executable excludes test injection',), kind='production-app'),
]


def kill_group(pid, number):
    try:
        os.killpg(pid, number)
    except ProcessLookupError:
        pass


def run_child(command, timeout, check=False, **options):
    with tempfile.TemporaryDirectory(prefix='listener-processes-') as scratch:
        groups = Path(scratch)/'groups'
        options['env'] = dict(options.get('env', os.environ), LISTENER_CHILD_GROUP_FILE=str(groups))
        child = subprocess.Popen(command, start_new_session=True, **options)
        try:
            code = child.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            kill_group(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
            # Recorder sessions register their groups so even a stuck harness cannot orphan them.
            if groups.exists():
                for pid in groups.read_text().splitlines():
                    kill_group(int(pid), signal.SIGKILL)
            kill_group(child.pid, signal.SIGKILL)
            child.wait()
            raise
        if check and code:
            raise subprocess.CalledProcessError(code, command)
        return subprocess.CompletedProcess(command, code)


def guard_proof():
    spec = importlib.util.spec_from_file_location('recorded', ROOT/'scripts/recorded-meetings.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    rows = []
    with tempfile.TemporaryDirectory(prefix='listener-guard-') as scratch:
        repo = Path(scratch)/'repo'
        shutil.copytree(ROOT, repo, ignore=shutil.ignore_patterns('.git', '.build'))
        subprocess.run(['git', 'init', '-q', str(repo)], check=True)
        if module.data_guard(repo):
            raise RuntimeError('Data guard baseline failed')
        audio = io.BytesIO()
        with wave.open(audio, 'wb') as output:
            output.setparams((1, 2, 48000, 0, 'NONE', 'not compressed'))
            output.writeframes(b'\0\0')
        archive_bytes = io.BytesIO()
        with zipfile.ZipFile(archive_bytes, 'w') as archive:
            archive.writestr('entry', b'content')
        xml = '<?xml version="1.0" encoding="UTF-8"?><words><w starttime="0" endtime="1">test</w></words>'
        whitespace = ' \t\r\n' * 8
        cases = [
            ('tiny.wav', audio.getvalue(), 'present'),
            ('ordinary.bin', audio.getvalue(), 'present'),
            ('annotation.bin', xml.encode(), 'present'),
            ('annotation-bom.bin', b'\xef\xbb\xbf' + xml.encode(), 'present'),
            ('deleted.bin', audio.getvalue(), 'deleted'),
            ('archive.bin', archive_bytes.getvalue(), 'present'),
            ('oversize.bin', b'\0' * (module.MAX_REPOSITORY_FILE_BYTES + 1), 'present'),
            ('overwritten.bin', audio.getvalue(), 'overwritten'),
            ('annotation-whitespace.bin', (whitespace + xml).encode(), 'present'),
            ('annotation-bom-whitespace.bin', b'\xef\xbb\xbf' + (whitespace + xml).encode(), 'present'),
        ]
        for encoding, bom in [('utf-16-le', b'\xff\xfe'), ('utf-16-be', b'\xfe\xff')]:
            declaration = xml.replace('encoding="UTF-8"', 'encoding="UTF-16"')
            cases += [('annotation-' + encoding + '.bin', bom + declaration.encode(encoding), 'present'),
                      ('annotation-' + encoding + '-whitespace.bin', bom + (whitespace + declaration).encode(encoding), 'present')]
        for name, content, state in cases:
            path = repo/name
            path.write_bytes(content)
            subprocess.run(['git', '-C', str(repo), 'add', '--', name], check=True)
            if state == 'deleted':
                path.unlink()
            elif state == 'overwritten':
                path.write_bytes(b'harmless bytes\n')
                if module.forbidden_content(path.read_bytes(), path.stat().st_size):
                    raise RuntimeError('Overwrite must be harmless: ' + name)
            if module.data_guard(repo) != 1:
                raise RuntimeError('Data guard missed staged content: ' + name)
            subprocess.run(['git', '-C', str(repo), 'rm', '-q', '-f', '--', name], check=True)
            if module.data_guard(repo):
                raise RuntimeError('Data guard cleanup failed: ' + name)
            rows.append(('data-guard-' + name, 'stage forbidden content', 'repository content-based data guard', True))
            print('PASS: data guard mutant ' + name, flush=True)
    return rows


def compile_binary(directory, main, output, testing=True):
    paths = [directory/'Sources/Core.swift', directory/'Sources/Capture.swift', directory/'Sources/Session.swift']
    if testing:
        paths.append(directory/'Tests/TestSource.swift')
    if main == 'Tests/Tests.swift':
        paths += [directory/'Sources/MenuModel.swift', directory/'Tests/AppStandins.swift', directory/'Tests/AppTests.swift']
    if main == 'Tests/AppMainTests.swift':
        paths += [directory/'Sources/MenuModel.swift', directory/'Tests/AppStandins.swift',
                  directory/'Sources/AppMain.swift', directory/'Tests/AppMainStandins.swift']
    paths.append(directory / main)
    command = ['swiftc', '-swift-version', '5', '-module-cache-path', str(ROOT/'.build/module-cache')]
    if testing:
        command += ['-D', 'TESTING']
    command += ['-o', str(output)] + [str(p) for p in paths]
    with open(directory/'build.log', 'ab') as log:
        run_child(command, cwd=ROOT, check=True, timeout=90, stdout=log, stderr=log)


def compile_app(directory):
    scripts = directory/'scripts'
    scripts.mkdir(exist_ok=True)
    shutil.copy2(ROOT/'scripts/build-app.sh', scripts/'build-app.sh')
    with open(directory/'build.log', 'ab') as log:
        run_child(['sh', str(scripts/'build-app.sh'), str(directory/'app')], cwd=ROOT,
                  check=True, timeout=90, stdout=log, stderr=log)


def recorded_check(directory, recorder, check):
    result = directory / ('recorded-%d.json' % check)
    command = [sys.executable, str(ROOT/'scripts/recorded-meetings.py'), '--meeting', 'IS1009a',
               '--check', str(check), '--recorder', str(recorder), '--result', str(result)]
    if check in QUICK_CHECKS:
        command.append('--quick')
    with open(directory/('recorded-%d.log' % check), 'wb') as log:
        process = run_child(command, cwd=ROOT, stdout=log, stderr=log, timeout=240)
    return process, json.loads(result.read_text()) if result.exists() else []


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--only', action='append', choices=[d['name'] for d in DEFECTS],
                        help='run only this mutant (repeat to select several)')
    args = parser.parse_args()
    spec = importlib.util.spec_from_file_location('recorded', ROOT/'scripts/recorded-meetings.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    if not module.test_data_available():
        return 2
    if not module.ffmpeg_available():
        return 2
    rows = []
    BASE.mkdir(parents=True, exist_ok=True)
    baseline = BASE / 'baseline'
    if baseline.exists():
        shutil.rmtree(baseline)
    baseline.mkdir()
    for folder in ('Sources', 'Tests'):
        shutil.copytree(ROOT / folder, baseline / folder)
    compile_binary(baseline, 'Tests/Tests.swift', baseline / 'swift-suite')
    compile_binary(baseline, 'Tests/AppMainTests.swift', baseline / 'app-main-tests')
    compile_binary(baseline, 'Sources/Main.swift', baseline / 'production', testing=False)
    compile_binary(baseline, 'Sources/Main.swift', baseline / 'recorder')
    compile_app(baseline)
    # Run the exact commands used below against the unmodified binaries first.
    selected = [d for d in DEFECTS if not args.only or d['name'] in args.only]
    for check, label in sorted({tuple(pair) for d in selected for pair in d['recorded']}):
        process, data = recorded_check(baseline, baseline/'recorder', check)
        if process.returncode != 0 or not any(r['check'] == label and r['status'] == 'PASS' for r in data):
            raise RuntimeError('BASELINE failed: recorded ' + str(check))
    for name in sorted({name for d in selected for name in (*d['swift'], *d['swift_pass'])}):
        result = baseline/'swift.json'
        result.unlink(missing_ok=True)
        env = dict(os.environ, LISTENER_ONLY_TEST=name, LISTENER_TEST_RESULT=str(result),
                   LISTENER_RECORDER=str(baseline/'recorder'), LISTENER_PRODUCTION_BINARY=str(baseline/'production'))
        with open(baseline/'swift.log', 'ab') as log:
            tests = baseline / ('app-main-tests' if name in APP_MAIN_TESTS else 'swift-suite')
            process = run_child([str(tests)], cwd=ROOT, env=env, stdout=log, stderr=log, timeout=30)
        if process.returncode != 0 or json.loads(result.read_text()) != {'test': name, 'passed': True}:
            raise RuntimeError('BASELINE failed: Swift ' + name)
    print('BASELINE PASS: %d recorded checks; %d Swift tests' %
          (len({tuple(pair) for d in selected for pair in d['recorded']}),
           len({n for d in selected for n in (*d['swift'], *d['swift_pass'])})), flush=True)
    rows.extend(guard_proof())
    for d in selected:
        directory = BASE / d['name']
        if directory.exists():
            shutil.rmtree(directory)
        directory.mkdir()
        for folder in ('Sources','Tests'):
            shutil.copytree(ROOT / folder, directory / folder)
        for file, old, new in ((d['file'], d['old'], d['new']), *d['edits']):
            path = directory / file
            source = path.read_text()
            if source.count(old) != 1:
                raise RuntimeError('Mutation must have exactly one source site: ' + d['name'])
            path.write_text(source.replace(old, new, 1))
        try:
            recorder = directory / 'recorder'
            production_mutant = d['kind'] in ('production', 'production-app')
            direct_mutant = d['kind'] in ('direct', 'app', 'app-main')
            if not production_mutant and not direct_mutant:
                compile_binary(directory, 'Sources/Main.swift', recorder)
            for check, label in d['recorded']:
                process, data = recorded_check(directory, recorder, check)
                timed_out = any(r['status'] == 'TIMEOUT' for r in data)
                caught = process.returncode == 1 and all(r['status'] in ('PASS', 'FAIL') for r in data) and any(r['check'] == label and r['status'] == 'FAIL' for r in data)
                if timed_out:
                    label = 'timed out'
                rows.append((d['name'], d['broken'], 'recorded '+str(check)+' '+label, caught))
            if d['swift']:
                tests = baseline / 'swift-suite'
                if direct_mutant:
                    main = 'Tests/AppMainTests.swift' if d['kind'] == 'app-main' else 'Tests/Tests.swift'
                    tests = directory / ('app-main-tests' if d['kind'] == 'app-main' else 'swift-suite')
                    compile_binary(directory, main, tests)
                if production_mutant:
                    production = directory/'production'
                    compile_binary(directory, 'Sources/Main.swift', production, testing=False)
                    compile_app(directory)
                else:
                    production = baseline / 'production'
                for name in (*d['swift'], *d['swift_pass']):
                    result = directory/'swift.json'
                    result.unlink(missing_ok=True)
                    env = dict(os.environ, LISTENER_ONLY_TEST=name, LISTENER_TEST_RESULT=str(result),
                               LISTENER_RECORDER=str(recorder), LISTENER_PRODUCTION_BINARY=str(production))
                    if d['kind'] == 'production-app':
                        # Keep the CLI clean so a shared-source leak must be caught in the app itself.
                        env['LISTENER_PRODUCTION_BINARY'] = str(baseline/'production')
                        env['LISTENER_PRODUCTION_APP'] = str(directory/'app/Meeting Recorder.app/Contents/MacOS/MeetingRecorder')
                    with open(directory/'swift.log', 'ab') as log:
                        process = run_child([str(tests)], cwd=ROOT, env=env, stdout=log, stderr=log, timeout=30)
                    data = json.loads(result.read_text()) if result.exists() else {}
                    must_pass = name in d['swift_pass']
                    caught = process.returncode == (0 if must_pass else 1) and data == {'test': name, 'passed': must_pass}
                    label = 'Swift ' + name + (' (must pass)' if must_pass else '')
                    rows.append((d['name'], d['broken'], 'timed out' if data.get('timedOut') else label, caught))
        except subprocess.TimeoutExpired:
            rows.append((d['name'], d['broken'], 'timed out', False))
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            rows.append((d['name'], d['broken'], 'build/execution error: '+str(error), False))
        print('Completed mutant: '+d['name'], flush=True)
    lines = ['mutant | what was broken | check that caught it | caught yes/no']
    lines.extend(' | '.join((name,broken,check,'yes' if caught else 'no')) for name,broken,check,caught in rows)
    table = '\n'.join(lines)+'\n'
    print(table, flush=True)
    (BASE/'results.txt').write_text(table)
    (BASE/'results.json').write_text(json.dumps(rows))
    return int(not rows or not all(row[3] for row in rows))


if __name__ == '__main__':
    sys.exit(main())
