# Contributing

## Build and run tests

Use macOS 26 or later. The project was built and tested with macOS 26.4, Xcode 26.6 and
Swift 6.3.3. Xcode must be installed and its license accepted, with command-line tools
selected.
Accept the license once with `sudo xcodebuild -license accept`; `xcode-select -p` shows the
selected developer tools path, which should point to Xcode. Ensure `swiftc`, `codesign` and
`plutil` are available. Once Xcode is set up, no packages or downloads are needed for the
Swift suite. The scripts call `swiftc` directly; there is no `Package.swift`, so `swift build`
and `swift test` do not apply.

Recorded-meeting tests only: Python 3.9+ and separately installed `ffmpeg` on PATH;
`ffmpeg` is not preinstalled on macOS. For example, install it with Homebrew:
`brew install ffmpeg`.

```sh
./scripts/build.sh
./scripts/build-app.sh
./scripts/test.sh
```

`test.sh` builds production executables and a separate `TESTING` build. Tests use generated
tones, injected permission/device status and a stand-in recorder, without hardware access or
permission requests. The test build runs the real command-line start/stop loop and capture
buffer copy/routing code. Tests inspect WAV fields, data sizes, measured samples, silence,
resampler completion, signal shutdown, typed errors and destination rules.

A separate `TESTING` target compiles `AppMain.swift` with stand-in app and menu boundaries.
It exercises the real delegate and Quit closure while replacing the SwiftUI entry point,
so no app is launched. Child processes have timeouts. Generated Swift test files use fresh
system temporary directories and are removed after testing. Build outputs and mutation copies
stay under `.build`.

Test-only injection hooks supply controlled inputs and failures. Production binaries must not
contain these hooks: they could replace real capture or alter behavior through test settings.
These tests check behavior under controlled inputs; they do not establish live capture,
macOS permission behavior, hardware delivery or acoustic isolation. Real logout, restart and
shutdown have not been tried.

To select one Swift test, set `LISTENER_ONLY_TEST` to its exact test name when running the
compiled test executable, either `.build/tests` or `.build/app-main-tests`.

## The Injection files

`Tests/InjectionKeys.json` lists environment variable names read only by the `TESTING` recorder
build. `Tests/InjectionSymbols.json` lists names of test-only code. These are deny lists, not
secrets. Add a name to the appropriate list when adding a test-only hook.

The Swift suite compares recorder source key literals with the key list, then scans both
production executables (the command-line tool and the app bundle executable) for every listed
key and symbol name. It fails if any of those bytes appear. This checks for known test hooks;
it does not identify arbitrary unlisted test code.

## Mutation check

`scripts/prove-checks-fail.py` makes deliberate small breaks in temporary source copies,
rebuilds them and requires a named test or recorded check to fail for the intended reason.
It does not modify the committed source. The exact checks selected for a mutation must first
pass against an unmodified baseline. Crashes, timeouts, build failures and unrelated failures
do not count as caught mutations.

```sh
python3 scripts/prove-checks-fail.py --only app-error-map
python3 scripts/prove-checks-fail.py --only app-error-map --only app-second-terminate-replies
python3 scripts/prove-checks-fail.py
```

A full run takes about 15 minutes. Set up the AMI data below first. The runner also checks the
data guard using generated files staged in a disposable repository. Results are written to
`.build/mutants/results.txt` and `.build/mutants/results.json`.

## Test data (AMI Meeting Corpus)

Official sources:

- [AMI corpus](https://groups.inf.ed.ac.uk/ami/corpus/)
- [AMI license](https://groups.inf.ed.ac.uk/ami/corpus/license.shtml)
- Headset audio:
  `https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/<meeting>/audio/<meeting>.Headset-<n>.wav`
- [Manual annotations v1.6.2](https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip)

The three meetings are `IS1009a`, `TS3012a` and `ES2002a`. For each, obtain headsets 0–3.
Read the license before downloading. DATA is `$MEETING_LISTENER_TEST_DATA` when set, otherwise
`~/Documents/MeetingListener/test-data/ami`. DATA and its generated subfolders must resolve
outside the repository; the guard enforces this.

Allow about 2 GiB for data and generated files. The script's actual storage check rejects a
DATA folder larger than 2 GiB (2 × 2³⁰ bytes) or a volume with less than 5 GiB (5 × 2³⁰ bytes)
free. Storage guard failures exit **1**. Have at least 5 GiB free before running tests, in
addition to room for the downloads.

These are commands to run by hand. They download the 12 headset WAV files and the annotations
archive, then extract only `meetings.xml` and the 12 word files:

```sh
export MEETING_LISTENER_TEST_DATA="$HOME/Documents/MeetingListener/test-data/ami"
DATA="$MEETING_LISTENER_TEST_DATA"
mkdir -p "$DATA/raw" "$DATA/annotations"
for meeting in IS1009a TS3012a ES2002a; do
    for n in 0 1 2 3; do
        curl --fail --location \
            "https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/$meeting/audio/$meeting.Headset-$n.wav" \
            --output "$DATA/raw/$meeting.Headset-$n.wav"
    done
done
curl --fail --location \
    'https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip' \
    --output "$DATA/raw/ami_public_manual_1.6.2.zip"
unzip "$DATA/raw/ami_public_manual_1.6.2.zip" \
    'corpusResources/meetings.xml' \
    'words/IS1009a.[A-D].words.xml' \
    'words/TS3012a.[A-D].words.xml' \
    'words/ES2002a.[A-D].words.xml' \
    -d "$DATA/annotations"
```

Expected layout (the tests create `fixtures/`, `runs/` and `reports/`):

```text
DATA/
  raw/
    IS1009a.Headset-0.wav ... IS1009a.Headset-3.wav
    TS3012a.Headset-0.wav ... TS3012a.Headset-3.wav
    ES2002a.Headset-0.wav ... ES2002a.Headset-3.wav
    ami_public_manual_1.6.2.zip
  annotations/
    corpusResources/meetings.xml
    words/IS1009a.A.words.xml ... IS1009a.D.words.xml
    words/TS3012a.A.words.xml ... TS3012a.D.words.xml
    words/ES2002a.A.words.xml ... ES2002a.D.words.xml
  fixtures/
  runs/
  reports/
```

If DATA or a required headset WAV, `meetings.xml` or word file is missing, both
`recorded-meetings.py` and `prove-checks-fail.py` print the missing paths, the DATA location
and a pointer here, then exit **2** before running checks. The shell wrapper preserves that
status. Exit **2** also covers usage errors (such as bad flags) and missing `ffmpeg`, which is
checked after data availability. Test failures exit **1**; success exits **0**. The annotations
archive is kept as a source copy but is not needed once the required files are extracted.
The missing-data check uses path existence only, not content.

Run `python3 Tests/check-missing-data.py` by hand to check both entry points' exact
missing-data and missing-ffmpeg messages and exit codes. It is not part of `./scripts/test.sh`,
which keeps that script free of any Python dependency.

## Credit (CC BY 4.0)

### Credit: AMI Meeting Corpus

The recordings and transcripts used for local testing come from the AMI Meeting Corpus
(https://groups.inf.ed.ac.uk/ami/corpus/), created by the AMI and AMIDA consortium projects.
They are released under the Creative Commons Attribution 4.0 International license (CC BY 4.0):
https://groups.inf.ed.ac.uk/ami/corpus/license.shtml
https://creativecommons.org/licenses/by/4.0/

Source files (unmodified in `raw/`):

- Individual headset recordings, headsets 0-3, of meetings IS1009a, TS3012a and ES2002a:
  `https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/<meeting>/audio/<meeting>.Headset-<n>.wav`
- AMI manual annotations v1.6.2 (words and corpusResources/meetings.xml):
  https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip

Changes made (in generated folders, never in `raw/`):

- Resampled from 16 kHz to 48 kHz, 16-bit mono WAV.
- One speaker's headset used as "me"; the other three headsets mixed together as "them".
- Cut, silenced, or split into short fixtures to test the recorder.
- Only the word files for these three meetings and meetings.xml were unpacked from the
  annotations zip.

This data is for local testing only, is kept outside the meeting-recorder repository and is
not redistributed here.

## Recorded-meeting tests

```sh
./scripts/test-recorded-meetings.sh
./scripts/test-recorded-meetings.sh --quick --check 2
./scripts/test-recorded-meetings.sh --meeting IS1009a --check 5
./scripts/test-recorded-meetings.sh --self-check
./scripts/test-recorded-meetings.sh --meeting ES2002a --check 4 --keep
```

`--check N` selects one check (1–7); `--meeting` selects one of the three meetings. `--quick`
requires check 2, 3, 4 or 5 and uses two-second slices; check 4 inserts a one-second silence
gap. `--keep` retains run outputs. Fixtures and reports stay in DATA. Run outputs are otherwise
removed. `--self-check` invokes the mutation check: its recorded checks 2–5 use short slices,
and other recorded checks it runs use full lengths. An unmodified baseline must pass first.

All recorder runs use `TESTING` builds without hardware access or permission changes. The Swift
suite and mutation check inspect production builds for injection names; the recorded-meeting
Python checks do not inspect production binaries.

Checks cover format, stereo averaging, empty buffers, silence, shutdown, duration and speaker
levels. They use real signals: exit codes, typed errors, WAV header bytes, measured samples
and annotation word times, never word text. Do not add keyword or string-matching heuristics
to detect recorder state or test outcomes. Human messages are diagnostic only. The small
missing-data harness checks user-facing setup messages, not recorder state.

The PM headset supplies `me`; the other three are averaged into `them`. Fixtures resample to
48 kHz and pad to three times the longest 16 kHz input frame count. Short fixtures use the
earliest 60-second slice with the most annotated speech; gap fixtures insert ten seconds of
zeros. Existing fixtures are checked against frame counts and a versioned recipe.

Empty chunks and silence gaps must preserve samples exactly. Stereo averaging allows one LSB
of rounding. Shutdown checks require the independently known stimulus length, closed-write
rejection and unchanged file hashes after close. These checks do not establish live-device
behavior, permissions or acoustic isolation.

## Data guard

Nothing from the corpus may be committed: no audio, annotations, fixtures or reports. The
repository guard rejects RIFF/WAVE, ZIP and XML-declaration signatures and files larger than
1 MiB. It checks tracked files, untracked files that are not ignored and raw indexed blobs.
A harmless working copy cannot hide forbidden staged content. XML declarations may have a BOM
and leading XML whitespace in UTF-8, UTF-16 LE or UTF-16 BE. XML without a declaration is
outside this signature check. Ignored files are not checked unless indexed; keep DATA outside
the repository regardless.

## Pull request notes

Keep changes small and run `./scripts/test.sh`. Keep command-line behavior and exit codes
stable. Use real signals, with no keyword or string-matching heuristics. Do not include secrets
or personal paths.
