#!/usr/bin/env python3
"""File-fed integration checks. Python 3.9 standard library only."""
import argparse
import array
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import sys
import time
import wave
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent.parent
DATA = Path(os.environ.get('MEETING_LISTENER_TEST_DATA', Path.home() / 'Documents/MeetingListener/test-data/ami')).resolve()
RATE = 48000
MEETINGS = ('IS1009a', 'TS3012a', 'ES2002a')
ROWS = []
RUN_ROOT = DATA / 'runs' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f')


def test_data_available():
    """Check required paths only; exit status 2 means test data is missing."""
    required = [DATA] if not DATA.exists() else [
        DATA / 'annotations/corpusResources/meetings.xml',
        *(DATA / ('raw/%s.Headset-%d.wav' % (meeting, channel))
          for meeting in MEETINGS for channel in range(4)),
        *(DATA / ('annotations/words/%s.%s.words.xml' % (meeting, agent))
          for meeting in MEETINGS for agent in 'ABCD'),
    ]
    missing = [path for path in required if not path.exists()]
    if missing:
        print('AMI test data is missing. DATA (MEETING_LISTENER_TEST_DATA): ' + str(DATA),
              file=sys.stderr)
        for path in missing:
            print('Missing: ' + str(path), file=sys.stderr)
        print('See the "Test data" section of CONTRIBUTING.md for setup. '
              'Exiting with status 2; no checks ran.', file=sys.stderr)
    return not missing


def ffmpeg_available():
    """Check PATH before running recorded-meeting tests; missing ffmpeg exits 2."""
    if shutil.which('ffmpeg') is not None:
        return True
    print('ffmpeg is required for recorded-meeting tests and is not preinstalled on macOS.',
          file=sys.stderr)
    print('Install it separately, for example with Homebrew: brew install ffmpeg',
          file=sys.stderr)
    print('See CONTRIBUTING.md for setup. Exiting with status 2; no checks ran.',
          file=sys.stderr)
    return False


def row(meeting, check, passed, measured, bar, outcome=None):
    ROWS.append((meeting, check, outcome or ('PASS' if passed else 'FAIL'), measured, bar))


def storage():
    size = int(subprocess.check_output(['du', '-sk', str(DATA)]).split()[0]) * 1024
    free = shutil.disk_usage(DATA).free
    return size, free


def guard():
    repo, data = str(ROOT.resolve()).casefold(), str(DATA.resolve()).casefold()
    if os.path.commonpath([repo, data]) == repo:
        raise RuntimeError('DATA resolves inside repository')
    size, free = storage()
    print('DATA: %.2f MiB; free: %.2f GiB' % (size / 2**20, free / 2**30), flush=True)
    if size > 2 * 2**30 or free < 5 * 2**30:
        raise RuntimeError('Storage guard failed')
    for name in ('fixtures', 'runs', 'reports'):
        resolved = str((DATA / name).resolve()).casefold()
        if os.path.commonpath([repo, resolved]) == repo:
            raise RuntimeError('DATA subfolder resolves inside repository: ' + name)


# Content signatures and a 1 MiB ceiling apply to every git-visible file.
MAX_REPOSITORY_FILE_BYTES = 1024 * 1024


def forbidden_content(magic, size):
    xml = magic
    for bom in (b'\xef\xbb\xbf', b'\xff\xfe', b'\xfe\xff'):
        if xml.startswith(bom):
            xml = xml[len(bom):]
            break
    return (magic[:4] == b'RIFF' and magic[8:12] == b'WAVE' or
            magic[:4] in (b'PK\x03\x04', b'PK\x05\x06', b'PK\x07\x08') or
            any(xml.decode(encoding, errors='replace').lstrip(' \t\r\n').startswith('<?xml')
                for encoding in ('utf-8', 'utf-16-le', 'utf-16-be')) or
            size > MAX_REPOSITORY_FILE_BYTES)


def data_guard(repo):
    git = ['git', '-c', 'safe.directory=' + str(repo)]
    indexed = subprocess.check_output(git + ['ls-files', '--stage', '-z'], cwd=repo)
    others = subprocess.check_output(git + ['ls-files', '--others', '--exclude-standard', '-z'], cwd=repo)
    blobs = {}
    for entry in indexed.split(b'\0'):
        if entry:
            fields, name = entry.split(b'\t', 1)
            blobs.setdefault(name, set()).add(fields.split()[1].decode('ascii'))
    hits = set()
    for name in set(blobs) | (set(others.split(b'\0')) - {b''}):
        path = repo / os.fsdecode(name)
        if path.is_file():
            with path.open('rb') as stream:
                content = stream.read(MAX_REPOSITORY_FILE_BYTES + 1)
            if forbidden_content(content, path.stat().st_size):
                hits.add(name)
        for oid in blobs.get(name, ()):
            size = int(subprocess.check_output(git + ['cat-file', '-s', oid], cwd=repo))
            content = (subprocess.check_output(git + ['cat-file', 'blob', oid], cwd=repo)
                       if size <= MAX_REPOSITORY_FILE_BYTES else b'')
            if forbidden_content(content, size):
                hits.add(name)
    return len(hits)


def cleanup(path):
    if path.exists():
        shutil.rmtree(path)


def little_endian(values):
    if sys.byteorder != 'little':
        values.byteswap()
    return values


def pcm(data):
    return little_endian(array.array('h', data))


def rms(data):
    values = pcm(data)
    return max(1.0, math.sqrt(sum(x*x for x in values) / len(values)))


def header(path):
    """Validate RIFF boundaries as well as the PCM fields, allowing ancillary chunks."""
    with open(path, 'rb') as f:
        head = f.read(12)
        if len(head) != 12:
            raise ValueError('Short RIFF header')
        riff, size, kind = struct.unpack('<4sI4s', head)
        valid = riff == b'RIFF' and kind == b'WAVE' and size + 8 == path.stat().st_size
        fmt = None
        data = None
        while f.tell() < size + 8:
            tag, count = struct.unpack('<4sI', f.read(8))
            start = f.tell()
            if tag == b'fmt ':
                fmt = struct.unpack('<HHIIHH', f.read(16))
            elif tag == b'data':
                data = (start, count)
            f.seek(start + count + count % 2)
        valid = valid and f.tell() == size + 8 and fmt == (1, 1, RATE, RATE * 2, 2, 16)
        valid = valid and data is not None and data[1] % 2 == 0 and data[0] + data[1] <= size + 8
        return valid, (data[1] // 2 if data else 0), fmt, size + 8


def samples(path):
    with wave.open(str(path), 'rb') as f:
        return pcm(f.readframes(f.getnframes()))


def write(path, values, channels=1):
    with wave.open(str(path), 'wb') as f:
        f.setparams((channels, 2, RATE, 0, 'NONE', 'not compressed'))
        f.writeframes(little_endian(array.array('h', values)).tobytes())


def union(intervals):
    result = []
    for start, end in sorted(intervals):
        if result and start <= result[-1][1]:
            result[-1] = (result[-1][0], max(result[-1][1], end))
        else:
            result.append((start, end))
    return result


def overlap(intervals, start, end):
    return sum(max(0, min(b, end) - max(a, start)) for a, b in intervals if a < end and b > start)


def annotation(meeting):
    node = next(n for n in ET.parse(DATA / 'annotations/corpusResources/meetings.xml').getroot()
                if n.get('observation') == meeting)
    speakers = list(node.findall('speaker'))
    pm = next(s for s in speakers if s.get('role') == 'PM')
    words = {}
    for speaker in speakers:
        agent = speaker.get('nxt_agent')
        intervals = []
        for w in ET.parse(DATA / ('annotations/words/%s.%s.words.xml' % (meeting, agent))).iter('w'):
            if w.get('starttime') is not None and w.get('endtime') is not None:
                start, end = float(w.get('starttime')), float(w.get('endtime'))
                if end > start:
                    intervals.append((start, end))
        words[agent] = union(intervals)
    mine = words[pm.get('nxt_agent')]
    theirs = union([x for agent, intervals in words.items() if agent != pm.get('nxt_agent') for x in intervals])
    return int(pm.get('channel')), mine, theirs


def fixtures(meeting, channel, mine, theirs):
    directory = DATA / 'fixtures' / meeting
    directory.mkdir(parents=True, exist_ok=True)
    raw = [DATA / ('raw/%s.Headset-%d.wav' % (meeting, i)) for i in range(4)]
    lengths = []
    for p in raw:
        with wave.open(str(p), 'rb') as f:
            if (f.getnchannels(), f.getframerate(), f.getsampwidth(), f.getcomptype()) != (1, 16000, 2, 'NONE'):
                raise ValueError('Raw format mismatch')
            lengths.append(f.getnframes())
    frames = max(lengths) * 3
    recipe = {'version': 2, 'rawFrames': lengths, 'channel': channel, 'rate': RATE}
    manifest = directory / 'recipe.json'
    expected_lengths = {'me.wav': frames, 'them.wav': frames, 'me-slice.wav': 60*RATE,
                        'them-slice.wav': 60*RATE, 'me-gap.wav': 70*RATE, 'them-gap.wav': 70*RATE,
                        'zero.wav': 60*RATE, 'stereo.wav': 60*RATE}
    def valid_fixture(name, count):
        try:
            with wave.open(str(directory / name), 'rb') as f:
                return (f.getnframes(), f.getnchannels(), f.getframerate(), f.getsampwidth(), f.getcomptype()) == (count, 2 if name == 'stereo.wav' else 1, RATE, 2, 'NONE')
        except (OSError, wave.Error, EOFError):
            return False
    try:
        current = json.loads(manifest.read_text()) == recipe
    except (OSError, ValueError):
        current = False
    if not current or not all(valid_fixture(name, count) for name, count in expected_lengths.items()):
        for name in expected_lengths:
            (directory / name).unlink(missing_ok=True)
    # Pad shorter sources with zeros, then trim all to 3 * longest 16 kHz frame count.
    for side in ('me', 'them'):
        dest = directory / (side + '.wav')
        if dest.exists():
            if not header(dest)[0] or header(dest)[1] != frames:
                raise ValueError('Existing fixture format/length mismatch')
            continue
        indexes = [channel] if side == 'me' else [i for i in range(4) if i != channel]
        command = [shutil.which('ffmpeg'), '-y', '-v', 'error', '-nostdin']
        for i in indexes:
            command += ['-i', str(raw[i])]
        filters = ['[%d:a]aresample=48000,apad,atrim=end_sample=%d[a%d]' % (j, frames, j)
                   for j in range(len(indexes))]
        if side == 'them':
            # Fixed weights: (other0 + other1 + other2) / 3, even during silence.
            filters.append('[a0][a1][a2]amix=inputs=3:weights=1 1 1:normalize=1:dropout_transition=0[out]')
            output = '[out]'
        else:
            output = '[a0]'
        command += ['-filter_complex', ';'.join(filters), '-map', output, '-c:a', 'pcm_s16le', str(dest)]
        subprocess.run(command, check=True, timeout=180)
    intervals = union(mine + theirs)
    # Earliest integer-second start with maximum annotated speech coverage over 60 seconds.
    start = max(range(max(1, frames // RATE - 59)), key=lambda s: overlap(intervals, s, s + 60))
    print('%s slice: %d–%d s; annotated speech %.3f s' % (meeting, start, start + 60, overlap(intervals, start, start + 60)), flush=True)
    slices = []
    for side in ('me', 'them'):
        with wave.open(str(directory / (side + '.wav')), 'rb') as f:
            f.setpos(start * RATE)
            values = pcm(f.readframes(60 * RATE))
        slices.append(values)
        for suffix, data in [('slice', values), ('gap', values[:30*RATE] + array.array('h', [0]) * (10*RATE) + values[30*RATE:])]:
            p = directory / (side + '-' + suffix + '.wav')
            if not p.exists():
                write(p, data)
    stereo = directory / 'stereo.wav'
    if not stereo.exists():
        interleaved = array.array('h', [0]) * (len(slices[0]) * 2)
        interleaved[0::2], interleaved[1::2] = slices
        write(stereo, interleaved, 2)
    zero = directory / 'zero.wav'
    if not zero.exists():
        write(zero, array.array('h', [0]) * len(slices[0]))
    manifest.write_text(json.dumps(recipe, sort_keys=True))
    return directory


def wait_marker(path, child, timeout=180):
    end = time.monotonic() + timeout
    while not path.exists():
        if child.poll() is not None:
            raise RuntimeError('Recorder exited before marker; exit=%d' % child.returncode)
        if time.monotonic() > end:
            raise TimeoutError('Recorder marker deadline')
        time.sleep(.02)


def run(meeting, name, me, them, empty=False, late=False):
    size, free = storage()
    with wave.open(str(me), 'rb') as mic, wave.open(str(them), 'rb') as system:
        projected = 2 * (mic.getnframes() + system.getnframes()) + 16 * 2**20
    if size + projected > 2 * 2**30 or free - projected < 5 * 2**30:
        raise RuntimeError('Insufficient guarded storage for next recorder output: %d bytes' % projected)
    parent = RUN_ROOT / meeting / name
    if parent.exists():
        raise RuntimeError('Output directory already exists: ' + str(parent))
    parent.mkdir(parents=True)
    state = parent / 'state'
    env = dict(os.environ, LISTENER_TEST_SOURCE='files', LISTENER_TEST_STATE=str(state),
               LISTENER_FILE_ME=str(me), LISTENER_FILE_THEM=str(them),
               LISTENER_FILE_EMPTY=str(int(empty)), LISTENER_FILE_LATE=str(int(late)))
    with open(parent / 'recorder.log', 'wb') as log:
        child = subprocess.Popen([str(RECORDER), 'record', '--output-dir', str(parent)],
                                 env=env, stdout=log, stderr=log, start_new_session=True)
        try:
            if group_file := os.environ.get('LISTENER_CHILD_GROUP_FILE'):
                with open(group_file, 'w') as groups:
                    groups.write(str(child.pid) + '\n')
            wait_marker(Path(str(state) + '.delivered'), child)
            wait_marker(Path(str(state) + '.ready'), child)
            child.send_signal(signal.SIGTERM)
            code = child.wait(timeout=30)
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()
            if group_file:
                Path(group_file).unlink(missing_ok=True)
    outputs = list(parent.glob('*/me.wav'))
    if len(outputs) != 1:
        raise RuntimeError('Expected one recorder output; count=%d exit=%d' % (len(outputs), code))
    return code, outputs[0], outputs[0].with_name('them.wav'), state


def compare(a, b):
    return max((abs(x-y) for x, y in zip(a, b)), default=0), len(a) == len(b)


def format_check(meeting, name, paths, code):
    info = [header(p) for p in paths]
    row(meeting, name, code == 0 and all(x[0] for x in info),
        'exit=%d; frames=%s; PCM/mono/48000Hz/16bit=%d; RIFF bytes=%s' %
        (code, '/'.join(str(x[1]) for x in info), int(all(x[0] for x in info)), '/'.join(str(x[3]) for x in info)),
        'exit=0; PCM/1ch/48000Hz/16bit; exact bytes')


def levels(paths, windows):
    values = [[], []]
    with wave.open(str(paths[0]), 'rb') as a, wave.open(str(paths[1]), 'rb') as b:
        for group, starts in enumerate(windows):
            for start in starts:
                a.setpos(start * RATE)
                b.setpos(start * RATE)
                # RMS in 16-bit LSB units, floored at one LSB before taking the ratio.
                aa, bb = a.readframes(RATE), b.readframes(RATE)
                values[group].append(20 * math.log10(rms(aa) / rms(bb)))
    return values


def level_check(meeting, paths, fixture_paths, mine, theirs, label='speaker levels'):
    frames = min(header(p)[1] for p in paths)
    windows = [[], []]
    for s in range(frames // RATE):
        for i, (active, quiet) in enumerate(((mine, theirs), (theirs, mine))):
            if overlap(active, s, s+1) >= .5 and overlap(quiet, s-.25, s+1.25) == 0:
                windows[i].append(s)
    output, fixture = levels(paths, windows), levels(fixture_paths, windows)
    means = [sum(v)/len(v) if v else float('nan') for v in output]
    enough = all(len(v) >= 20 for v in output)
    passed = enough and means[0] >= 6 and means[1] <= -6
    def describe(values):
        parts = []
        for i, v in enumerate(values):
            ordered = sorted(v)
            n = len(v)
            median = (ordered[(n-1)//2] + ordered[n//2])/2 if n else float('nan')
            fraction = sum(x > 0 if i == 0 else x < 0 for x in v) / n if n else float('nan')
            parts.append('n=%d mean=%.3fdB med=%.3fdB right-sign=%.3f' % (n, sum(v)/n if n else float('nan'), median, fraction))
        return ' / '.join(parts)
    row(meeting, label, passed, ('not enough windows; ' if not enough else '') +
        'out: ' + describe(output) + '; fixture: ' + describe(fixture), 'n>=20 each; mean me>=+6dB; them<=-6dB')
    return passed


def score(meeting, directory, mine, theirs, keep, selected=None, quick=False):
    def feed(name, me, them, **options):
        if quick:
            inputs = []
            for side, source in enumerate((me, them)):
                path = RUN_ROOT / ('quick-%s-%s-%d.wav' % (meeting, name, side))
                path.parent.mkdir(parents=True, exist_ok=True)
                with wave.open(str(directory / source), 'rb') as f:
                    channels = f.getnchannels()
                    values = pcm(f.readframes(2*RATE))
                if name == 'gap':
                    values = values[:RATE] + array.array('h', [0])*RATE + values[RATE:]
                write(path, values, channels)
                inputs.append(path)
            return run(meeting, name, *inputs, **options)
        return run(meeting, name, directory / me, directory / them, **options)
    def wanted(*checks):
        return selected is None or selected in checks
    try:
        if wanted(1, 6, 7):
            code, a, b, _ = feed('full', 'me.wav', 'them.wav')
            if wanted(1):
                format_check(meeting, 'format', (a, b), code)
            if wanted(6):
                frames = [header(p)[1] for p in (a, b)]
                expected = [header(directory / (side + '.wav'))[1] for side in ('me', 'them')]
                deltas = [(x-y)/48 for x, y in zip(frames, expected)]
                separation = abs(frames[0]-frames[1])/48
                row(meeting, 'length', code == 0 and separation <= 20 and all(abs(d) <= 100 for d in deltas),
                    'exit=%d; me/them=%+.3f/%+.3fms; separation=%.3fms' % (code, *deltas, separation), 'separation<=20ms; each error<=100ms')
            if wanted(7):
                level_check(meeting, (a,b), (directory/'me.wav', directory/'them.wav'), mine, theirs)
            if not keep:
                cleanup(a.parent.parent)
        if wanted(2):
            code, a, b, _ = feed('stereo', 'stereo.wav', 'stereo.wav')
            stereo = samples(directory/'stereo.wav')
            if quick:
                stereo = stereo[:4*RATE]
            expected = array.array('h', (round((x+y)/2) for x,y in zip(stereo[::2], stereo[1::2])))
            results = [compare(samples(p), expected) for p in (a,b)]
            row(meeting, 'stereo to mono', code == 0 and all(e <= 1 and same for e,same in results),
                'exit=%d; max=%dLSB; equal frames=%d' % (code, max(e for e,_ in results), int(all(same for _,same in results))), 'max<=1LSB; frame delta=0')
            if not keep:
                cleanup(a.parent.parent)
        if wanted(3):
            code, a, b, _ = feed('empty', 'me-slice.wav', 'them-slice.wav', empty=True)
            expected = [samples(directory/(side+'-slice.wav')) for side in ('me','them')]
            if quick:
                expected = [v[:2*RATE] for v in expected]
            results = [compare(samples(p), v) for p,v in zip((a,b), expected)]
            row(meeting, 'empty chunks', code == 0 and all(e == 0 and same for e,same in results),
                'exit=%d; max=%dLSB; equal frames=%d' % (code, max(e for e,_ in results), int(all(same for _,same in results))), 'exit=0; max=0LSB; frame delta=0')
            if not keep:
                cleanup(a.parent.parent)
        if wanted(4):
            code, a, b, _ = feed('gap', 'me-gap.wav', 'them-gap.wav')
            gap, rest, counts = [], [], []
            for p, side in zip((a,b), ('me','them')):
                actual, expected = samples(p), samples(directory/(side+'-gap.wav'))
                if quick:
                    expected = expected[:RATE] + array.array('h', [0])*RATE + expected[RATE:2*RATE]
                gap_start, gap_end = (RATE,2*RATE) if quick else (30*RATE,40*RATE)
                gap.append(max(map(abs, actual[gap_start:gap_end]), default=0))
                e, same = compare(actual[:gap_start]+actual[gap_end:], expected[:gap_start]+expected[gap_end:])
                rest.append(e)
                counts.append(same)
            row(meeting, 'silence gap', code == 0 and max(gap) == 0 and max(rest) == 0 and all(counts),
                'exit=%d; gap=%dLSB; rest=%dLSB; equal frames=%d' % (code,max(gap),max(rest),int(all(counts))), 'exit=0; gap=0LSB; rest=0LSB; equal frames=1')
            if not keep:
                cleanup(a.parent.parent)
            code, a, b, _ = feed('zero', 'me-slice.wav', 'zero.wav')
            peak = max(map(abs, samples(b)), default=0)
            expected_frames = (2 if quick else 60)*RATE
            row(meeting, 'zero system', code == 0 and header(b)[0] and peak == 0 and header(b)[1] == expected_frames,
                'exit=%d; peak=%dLSB; frames=%d' % (code,peak,header(b)[1]), 'exit=0; valid WAV; peak=0LSB; exact frames')
            if not keep:
                cleanup(a.parent.parent)
        if wanted(5):
            code, a, b, state = feed('late', 'me-slice.wav', 'them-slice.wav', late=True)
            expected = dict.fromkeys(('me', 'them'), (2 if quick else 60) * RATE)
            proof = json.loads(Path(str(state)+'.proof').read_text())
            stable = all(Path(str(state)+'.closed-'+side).read_bytes() == hashlib.sha256(p.read_bytes()).digest() for p,side in zip((a,b),('me','them')))
            counts = [header(p)[1] for p in (a,b)]
            passed = code == 0 and stable and proof['closedRejected'] and all(header(p)[0] for p in (a,b)) and counts == [expected['me'],expected['them']]
            row(meeting, 'late shutdown', passed,
                'exit=%d; frames=%d/%d; expected=%d/%d; stable=%d; closed rejected=%d' % (code,*counts,expected['me'],expected['them'],int(stable),int(proof['closedRejected'])), 'exit=0; valid WAV; exact pre-stop frames; closed hashes equal; closed writes rejected')
    finally:
        if not keep:
            cleanup(RUN_ROOT / meeting)


def report():
    widths = [max(len(r[i]) for r in [('meeting','check','PASS/FAIL','measured','bar')] + ROWS) for i in range(5)]
    lines = [' | '.join(v.ljust(w) for v,w in zip(r,widths)).rstrip() for r in [('meeting','check','PASS/FAIL','measured','bar')] + ROWS]
    passed = sum(r[2] == 'PASS' for r in ROWS)
    lines.append('Total: %d passed / %d failed' % (passed,len(ROWS)-passed))
    text = '\n'.join(lines) + '\n'
    print(text, flush=True)
    destination = DATA / 'reports'
    destination.mkdir(exist_ok=True)
    path = destination / ('recorded-meeting-' + datetime.datetime.now().strftime('%Y%m%d-%H%M%S') + '.txt')
    path.write_text(text)
    print('Report: ' + str(path), flush=True)


def main():
    global RECORDER
    parser = argparse.ArgumentParser()
    parser.add_argument('--keep', action='store_true')
    parser.add_argument('--self-check', action='store_true')
    parser.add_argument('--meeting', choices=MEETINGS)
    parser.add_argument('--check', type=int, choices=range(1,8))
    parser.add_argument('--recorder', type=Path, default=ROOT / '.build/recorded-test-recorder')
    parser.add_argument('--result', type=Path)
    parser.add_argument('--quick', action='store_true')
    args = parser.parse_args()
    if args.quick and args.check not in (2, 3, 4, 5):
        parser.error('--quick requires --check 2, 3, 4 or 5')
    if not test_data_available():
        return 2
    if not ffmpeg_available():
        return 2
    RECORDER = args.recorder.resolve()
    guard()
    if args.self_check:
        return subprocess.run([sys.executable, str(ROOT / 'scripts/prove-checks-fail.py')], check=False).returncode
    try:
        for meeting in ((args.meeting,) if args.meeting else MEETINGS):
            try:
                channel, mine, theirs = annotation(meeting)
                directory = fixtures(meeting, channel, mine, theirs)
                guard()
                score(meeting,directory,mine,theirs,args.keep,args.check,args.quick)
            except (TimeoutError, subprocess.TimeoutExpired) as error:
                row(meeting, 'timed out', False, str(error), 'completed before deadline', outcome='TIMEOUT')
            except Exception as error:
                row(meeting,'execution',False,'errors=1; '+str(error),'errors=0', outcome='ERROR')
    finally:
        if not args.keep:
            cleanup(RUN_ROOT)
        try:
            guard()
            count = data_guard(ROOT)
            row('repository','content-based data guard',count == 0,'data paths=%d' % count,'data paths=0')
        except Exception as error:
            row('harness','final guards',False,'errors=1; '+str(error),'errors=0', outcome='ERROR')
        report()
        if args.result:
            args.result.write_text(json.dumps([dict(zip(('meeting','check','status','measured','bar'), r)) for r in ROWS]))
    return int(any(r[2] != 'PASS' for r in ROWS))


def terminate_harness(signum, frame):
    raise TimeoutError('Harness terminated by signal %d' % signum)


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, terminate_harness)
    sys.exit(main())
