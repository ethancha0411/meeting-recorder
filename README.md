# Meeting Recorder

## What it is

A small macOS tool and menu-bar app that you start yourself. It records two separate audio
files: `me.wav` (your microphone) and `them.wav` (system sound). No video or transcription.

The command-line tool is named `meeting-listener` and recordings default to
`~/Documents/MeetingListener/recordings` because that was the project's earlier name; these
names are kept so existing behavior does not change.

## Status

Live recording has **NOT been tested yet**. No real microphone or system-audio capture,
permission prompts, or logout/restart behavior has been tried on a real Mac. Only tests with
generated tones, stand-in recorders and recorded research meetings have run. Treat this as
unproven software.

The app is ad-hoc signed, not Developer ID signed or notarized. macOS may ask for permissions
again after each rebuild.

## Requirements

- macOS 26 or later. The app bundle declares `LSMinimumSystemVersion` 26.0. Built and tested
  with macOS 26.4, Xcode 26.6 and Swift 6.3.3.
- Xcode must be installed and its license accepted, with command-line tools selected.
- Recorded-meeting tests only: Python 3.9+ and separately installed `ffmpeg` on PATH;
  `ffmpeg` is not preinstalled on macOS.

See [CONTRIBUTING.md](CONTRIBUTING.md#build-and-run-tests) for setup details and commands.

## Build and use (command line)

From the repository folder:

```sh
./scripts/build.sh
.build/meeting-listener --help
.build/meeting-listener preflight
.build/meeting-listener record
```

`preflight` checks access without starting capture or enumerating microphones. The command-line
tool never requests permissions. Allow your terminal app in System Settings → Privacy &
Security → Microphone and Screen & System Audio Recording. Relaunch the terminal as needed.
The first **Start recording** in the menu-bar app asks for microphone and screen/system audio
recording access.

`record` needs an available microphone. It prints `RECORDING`, file paths and sample-duration
counters. Control-C or SIGTERM stops capture and saves the files; a second signal forces exit
and may leave incomplete files. Stopping can wait up to one second for the next status check.
A clean stop prints `STOPPED`; failures print `FAILED` and leave partial files for inspection.
A system source with no samples or all-zero samples gets a silence notice and can still stop
successfully. That does not establish microphone audibility or separation of the two sources.

## Menu-bar app

```sh
./scripts/build-app.sh
```

The signed bundle is `.build/app/Meeting Recorder.app`. You can pass an absolute output folder
to the build script. To copy it into Applications yourself:

```sh
ditto ".build/app/Meeting Recorder.app" "/Applications/Meeting Recorder.app"
```

Open the app and choose **Start recording**. There is no Dock icon. The menu shows access or
microphone problems, a running timer, saving progress and recording errors. Checking access at
launch or opening the menu does not request permissions. If the menu asks you to reopen the
app, allow it in Screen & System Audio Recording settings, then quit and reopen it.

**Stop** saves the files. **Quit**, logout, restart and shutdown try to save before exiting.
There are two separate 3-second quit limits: one for Start while waiting for permission or
capture setup, and one for the capture source to stop, including a Stop already underway.
A late permission grant cannot start recording after that wait expires. A second Quit is
ignored. The menu says “Will quit when saving is done…” while waiting.

Finishing and closing files have no time limit, so a stuck save can still delay quitting.
Only stand-in recorders have exercised this behavior; real logout, restart and shutdown remain
untested, including whether macOS will wait long enough. The command-line recorder has no stop
time limit; a second Control-C forces exit.

The recent list shows up to five newest completed folders containing both WAV files and some
audio. It hides the active recording and empty failed recordings. Click one to reveal it in
Finder, or choose **Open recordings folder**. Failed files remain on disk.

`./scripts/render-menu-previews.sh .build/previews` renders menu previews with made-up audio
and a stand-in recorder, without recording sound or asking for access.

## Where recordings go

Each recording gets its own subfolder:

```text
~/Documents/MeetingListener/recordings/<timestamp-and-unique-suffix>/me.wav
~/Documents/MeetingListener/recordings/<timestamp-and-unique-suffix>/them.wav
```

Both files are mono, 48 kHz, 16-bit PCM WAV, using about 11.5 MB per minute together.
Multichannel input is averaged to mono and resampled as needed. Timestamp drift remains
unresolved; the recorder currently ignores incoming presentation timestamps.

Use `record --output-dir /absolute/path` to choose another parent folder. The recorder creates
a new subfolder there. Its repository guard rejects destinations inside repositories found
from the current directory or executable path, including ancestor repositories, symlinks and
case variations, with exit 16. A repository at your home folder also covers the default
recordings folder and causes that rejection. Keep recordings outside code repositories.

## Recording consent and privacy

Laws differ. Some places and some people require consent of **all participants** (all-party or
two-party consent); others require only one party. You are responsible for knowing the rules
where you and the other people are. Tell everyone on the call you are recording **before you
start** and get their agreement. Workplace and platform rules may also apply. Do not record
people who have not agreed. This is not legal advice.

Recordings are plain, unencrypted WAV files. The app itself makes no network connections and
uploads nothing, and has no telemetry. If enabled, sync tools such as iCloud **Desktop &
Documents** may copy the default folder off your Mac. Choose `--output-dir` outside synced
folders if that matters. Protect and delete recordings as you would any sensitive file.
Headphones help keep system sound out of the microphone. See [SECURITY.md](SECURITY.md) for
privacy and vulnerability reporting.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Clean stop or successful help/preflight |
| 10 | Screen/system audio permission denied |
| 11 | Microphone permission denied |
| 12 | No microphone |
| 13 | Microphone produced no samples |
| 14 | Capture, conversion, I/O or shutdown failure |
| 15 | Bad arguments, including relative output path |
| 16 | Output inside a discovered repository |
| 130 | Forced exit on a second interrupt |

Permission checks run first: a relative `--output-dir` reports exit 15 only once access is
granted; otherwise permission denial gives exit 10 or 11.

## Tests

Run `./scripts/test.sh` to build and run generated-audio and stand-in recorder tests without
live capture or permission requests. See [CONTRIBUTING.md](CONTRIBUTING.md) for test details,
recorded-meeting data setup and the [mutation check](CONTRIBUTING.md#mutation-check).

## License

Copyright 2026 Ethan Cha

Apache-2.0; see [LICENSE](LICENSE). AMI data is not included or redistributed. See
[CONTRIBUTING.md](CONTRIBUTING.md#credit-cc-by-40) for credit and
[SECURITY.md](SECURITY.md) for privacy and vulnerability reporting.
