#!/usr/bin/env python3
"""Check exact pre-flight messages and exits; no recorder is started."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def check_entry_points(label, data, empty_path, expected_stderr):
    env = dict(os.environ, MEETING_LISTENER_TEST_DATA=str(data), PATH=str(empty_path))
    for script in ('recorded-meetings.py', 'prove-checks-fail.py'):
        result = subprocess.run([str(Path(sys.executable).resolve()),
                                 str(ROOT / 'scripts' / script)],
                                env=env, capture_output=True, text=True, timeout=10)
        for passed, detail in (
            (result.returncode == 2, 'expected exit 2, got %d' % result.returncode),
            (result.stdout == '', 'expected empty stdout, got %r' % result.stdout),
            (result.stderr == expected_stderr,
             'stderr mismatch: expected %r, got %r' % (expected_stderr, result.stderr)),
        ):
            if not passed:
                print('FAIL: %s %s: %s' % (script, label, detail), file=sys.stderr)
                return False
        print('PASS: %s %s (exit 2)' % (script, label))
    return True


def main():
    with tempfile.TemporaryDirectory(prefix='listener-missing-data-') as scratch:
        root = Path(scratch).resolve()
        missing = (root / 'absent').resolve()
        empty_path = root / 'empty-path'
        empty_path.mkdir()
        expected_data = (
            'AMI test data is missing. DATA (MEETING_LISTENER_TEST_DATA): %s\n'
            'Missing: %s\n'
            'See the "Test data" section of CONTRIBUTING.md for setup. '
            'Exiting with status 2; no checks ran.\n'
        ) % (missing, missing)
        if not check_entry_points('missing-data message before ffmpeg check',
                                  missing, empty_path, expected_data):
            return 1

        data = root / 'data'
        required = [data / 'annotations/corpusResources/meetings.xml']
        for meeting in ('IS1009a', 'TS3012a', 'ES2002a'):
            required.extend(data / ('raw/%s.Headset-%d.wav' % (meeting, channel))
                            for channel in range(4))
            required.extend(data / ('annotations/words/%s.%s.words.xml' % (meeting, agent))
                            for agent in 'ABCD')
        for path in required:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        expected_ffmpeg = (
            'ffmpeg is required for recorded-meeting tests and is not preinstalled on macOS.\n'
            'Install it separately, for example with Homebrew: brew install ffmpeg\n'
            'See CONTRIBUTING.md for setup. Exiting with status 2; no checks ran.\n'
        )
        if not check_entry_points('missing-ffmpeg message', data, empty_path, expected_ffmpeg):
            return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
