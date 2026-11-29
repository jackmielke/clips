#!/usr/bin/env python3
"""Rebuild the tracks of a recording that never got finalized, so it can still be rendered and posted.

AVAssetWriter writes an mp4/m4a's index (the moov box) last. If the app is killed, the Mac sleeps hard
or the disk fills up before finishWriting, every byte of video and audio is on disk but nothing can
open it. That lost a 15 minute recording on Nov 29, 2026. The recorder now writes fragmented files
(a header every 2 s), so this should rarely be needed, but post.sh runs it before every render anyway.

For each track ffprobe can't open:
  audio: the raw AAC frames are wrapped as one giant packet, which ffmpeg's decoder walks frame by
         frame, then re-encoded into a normal m4a.
  video: the H.264 frames (AVCC, length-prefixed NALs) are indexed and a moov is appended to an APFS
         clone of the file (no extra disk used). The SPS/PPS come from a 1 s VideoToolbox encode at the
         recording's size (metadata.json "tracks", or a list of likely sizes, checked by decoding).
         Frame times are lost with the index, so frames are spread evenly over the audio's length.
The original is kept next to it as <name>.unfinished.<ext>; nothing is deleted.

Usage: recover.py <project-dir>     prints RECOVERED/OK lines, exits 1 if a track couldn't be rebuilt
"""
import json, os, struct, subprocess, sys, tempfile

CONT = {b'moov', b'trak', b'mdia', b'minf', b'stbl', b'dinf', b'edts', b'udta'}
VIDEO_SIZES = ['1280x720', '1920x1080', '640x480', '960x540', '1280x960', '1440x1080', '1920x1440',
               '1080x1920', '1024x768', '2560x1662', '3024x1964', '2560x1440', '2560x1600', '1920x1200']
TRACKS = [  # name, kind, channels/bitrate or bitrate, which audio sets the clock
    ('channel-1-system-audio-0.m4a', 'audio', 2, 192_000),
    ('channel-3-microphone-0.m4a', 'audio', 1, 128_000),
    ('channel-2-display-0.mp4', 'video', 'screen', 12_000_000),
    ('channel-4-webcam-0.mp4', 'video', 'camera', 3_000_000),
]


def boxes(path):
    out = []
    size = os.path.getsize(path)
    with open(path, 'rb') as f:
        def walk(start, end, depth):
            pos = start
            while pos + 8 <= end:
                f.seek(pos)
                sz, t = struct.unpack('>I4s', f.read(8)); hdr = 8
                if sz == 1: sz = struct.unpack('>Q', f.read(8))[0]; hdr = 16
                if sz == 0: sz = end - pos
                if sz < 8: break
                out.append((t, pos, sz, hdr))
                if t in CONT: walk(pos + hdr, pos + sz, depth + 1)
                pos += sz
        walk(0, size, 0)
    return out


def get(path, t):
    for tt, pos, sz, hdr in boxes(path):
        if tt == t:
            with open(path, 'rb') as f: f.seek(pos); return f.read(sz)
    raise KeyError(t)


def duration(path):
    try:
        out = subprocess.check_output(['ffprobe', '-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', path],
                                      stderr=subprocess.DEVNULL).decode().strip()
        return float(out) if out and out != 'N/A' else None
    except (subprocess.CalledProcessError, ValueError):
        return None


def decode_errors(path, secs=10):
    r = subprocess.run(['ffmpeg', '-v', 'error', '-t', str(secs), '-i', path, '-f', 'null', '-'], capture_output=True)
    return len(r.stderr.splitlines()) + (100 if r.returncode else 0)


def box(t, payload): return struct.pack('>I4s', 8 + len(payload), t) + payload
def full(t, payload): return box(t, b'\0\0\0\0' + payload)


def mdat_data(path):
    for t, pos, sz, hdr in boxes(path):
        if t == b'mdat': return pos, pos + hdr
    raise ValueError('no mdat')


def video_samples(path, start):
    """(offset, size, keyframe) per frame, from length-prefixed NALs. Stops at the first broken one."""
    with open(path, 'rb') as f:
        f.seek(start); buf = f.read()
    samples, cur, has_slice, p, n = [], None, False, 0, len(buf)
    while p + 5 <= n:
        L = struct.unpack_from('>I', buf, p)[0]
        if L == 0 or p + 4 + L > n or buf[p + 4] & 0x80: break
        t = buf[p + 4] & 0x1f
        if t not in (1, 5, 6, 7, 8, 9, 12): break
        new = has_slice and (t in (6, 7, 8, 9) or (t in (1, 5) and buf[p + 5] & 0x80))  # first_mb_in_slice == 0
        if cur is None or new:
            if cur and has_slice: samples.append(tuple(cur))
            cur, has_slice = [start + p, 0, False], False
        cur[1] += 4 + L
        cur[2] |= t == 5
        has_slice |= t in (1, 5)
        p += 4 + L
    if cur and has_slice: samples.append(tuple(cur))
    return samples, start + p


def moov(ref, kind, sizes, offsets, media_dur, extra=b'', stts=None):
    mvhd, tkhd, mdhd = bytearray(get(ref, b'mvhd')), bytearray(get(ref, b'tkhd')), bytearray(get(ref, b'mdhd'))
    mts = struct.unpack_from('>I', mvhd, 20)[0]; ts = struct.unpack_from('>I', mdhd, 20)[0]
    assert mvhd[8] == 0 and tkhd[8] == 0 and mdhd[8] == 0, 'reference uses 64-bit headers'
    struct.pack_into('>I', mdhd, 24, media_dur)
    struct.pack_into('>I', tkhd, 28, round(media_dur * mts / ts))
    struct.pack_into('>I', mvhd, 24, round(media_dur * mts / ts))
    stbl = box(b'stbl', get(ref, b'stsd') + stts + extra + full(b'stsc', struct.pack('>IIII', 1, 1, 1, 1))
               + full(b'stsz', struct.pack('>II', 0, len(sizes)) + b''.join(struct.pack('>I', s) for s in sizes))
               + full(b'co64', struct.pack('>I', len(offsets)) + b''.join(struct.pack('>Q', o) for o in offsets)))
    minf = box(b'minf', get(ref, b'vmhd' if kind == 'video' else b'smhd') + get(ref, b'dinf') + stbl)
    return box(b'moov', bytes(mvhd) + box(b'trak', bytes(tkhd) + box(b'mdia', bytes(mdhd) + get(ref, b'hdlr') + minf)))


def write_indexed(broken, out, index, data_end):
    """APFS clone of broken + fixed mdat size + new moov. Only the changed blocks take disk space."""
    if os.path.exists(out): os.remove(out)
    subprocess.check_call(['cp', '-c', broken, out])
    mdat_pos, _ = mdat_data(broken)
    with open(out, 'r+b') as f:
        f.truncate(data_end)
        f.seek(mdat_pos)
        if f.read(8)[4:] != b'mdat': raise ValueError('mdat moved')
        f.seek(mdat_pos); f.write(struct.pack('>I', data_end - mdat_pos))
        f.seek(data_end); f.write(index)


def ref_audio(tmp, channels, bitrate):
    p = os.path.join(tmp, f'ref{channels}.m4a')
    subprocess.check_call(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', f'anullsrc=r=48000:cl={"mono" if channels == 1 else "stereo"}',
                           '-t', '1', '-c:a', 'aac', '-b:a', str(bitrate), p])
    return p


def ref_video(tmp, size, bitrate):
    p = os.path.join(tmp, f'ref{size}.mp4')
    if not os.path.exists(p):
        subprocess.check_call(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', f'testsrc=size={size}:rate=30', '-t', '1',
                               '-c:v', 'h264_videotoolbox', '-profile:v', 'high', '-bf', '0', '-b:v', str(bitrate),
                               '-pix_fmt', 'nv12', p])
    return p


def recover_audio(path, channels, bitrate, tmp):
    ref = ref_audio(tmp, channels, bitrate)
    _, start = mdat_data(path)
    end = os.path.getsize(path)
    ts = struct.unpack_from('>I', get(ref, b'mdhd'), 20)[0]
    # One sample holding every frame: the AAC decoder keeps going through the rest of a packet.
    index = moov(ref, 'audio', [end - start], [start], ts * 3600,
                 stts=full(b'stts', struct.pack('>III', 1, 1, ts * 3600)))
    raw = os.path.join(tmp, 'raw.m4a')
    write_indexed(path, raw, index, end)
    fixed = os.path.join(tmp, 'fixed.m4a')
    subprocess.check_call(['ffmpeg', '-v', 'error', '-y', '-i', raw, '-c:a', 'aac', '-b:a', str(bitrate), fixed])
    os.remove(raw)
    return fixed


def recover_video(path, sizes, bitrate, secs, tmp):
    _, start = mdat_data(path)
    samples, data_end = video_samples(path, start)
    if not samples: raise ValueError('no video frames found')
    n = len(samples)
    secs = secs or n / 30
    keys = [i + 1 for i, s in enumerate(samples) if s[2]]
    out = path + '.rebuilt.mp4'
    for size in sizes:
        ref = ref_video(tmp, size, bitrate)
        ts = struct.unpack_from('>I', get(ref, b'mdhd'), 20)[0]
        delta = max(1, round(ts * secs / n))
        index = moov(ref, 'video', [s[1] for s in samples], [s[0] for s in samples], n * delta,
                     extra=full(b'stss', struct.pack('>I', len(keys)) + b''.join(struct.pack('>I', k) for k in keys)),
                     stts=full(b'stts', struct.pack('>III', 1, n, delta)))
        write_indexed(path, out, index, data_end)
        if decode_errors(out) == 0:
            print(f'  {n} frames at {size}, {n / secs:.2f} fps over {secs:.1f}s', flush=True)
            return out
        os.remove(out)
    raise ValueError(f'no known frame size decodes cleanly (tried {", ".join(sizes)})')


def main(proj):
    rec = os.path.join(proj, 'recording') if os.path.isdir(os.path.join(proj, 'recording')) else proj
    meta_path = os.path.join(rec, 'metadata.json')
    meta = json.load(open(meta_path)) if os.path.exists(meta_path) else {}
    tracks = meta.get('tracks') or {}
    ok = True
    clock = {}
    with tempfile.TemporaryDirectory() as tmp:
        for name, kind, a, bitrate in TRACKS:
            path = os.path.join(rec, name)
            if not os.path.exists(path): continue
            d = duration(path)
            if d:
                clock[name] = d
                continue
            print(f'RECOVERING {name} (never finalized)', flush=True)
            base, ext = os.path.splitext(path)
            try:
                if kind == 'audio':
                    fixed = recover_audio(path, a, bitrate, tmp)
                else:
                    t = tracks.get(a) or {}
                    sizes = ([f'{t["width"]}x{t["height"]}'] if t.get('width') else []) + VIDEO_SIZES
                    audio = clock.get('channel-1-system-audio-0.m4a' if a == 'screen' else 'channel-3-microphone-0.m4a') \
                        or max(clock.values(), default=None)
                    fixed = recover_video(path, list(dict.fromkeys(sizes)), bitrate, audio, tmp)
            except Exception as e:
                print(f'error: could not rebuild {name}: {e}', flush=True)
                ok = False
                continue
            os.rename(path, base + '.unfinished' + ext)
            os.replace(fixed, path)
            clock[name] = duration(path)
            print(f'RECOVERED {name} ({clock[name]:.1f}s)', flush=True)
    secs = max(clock.values(), default=0)
    if not meta or meta.get('inProgress') or not meta.get('recorders'):
        # The app writes the real one when recording stops; fill in what render.py needs.
        cam = (meta.get('recorders') or [{}])
        cam_cfg = next((r.get('configuration') for r in cam if r.get('id') == 'channel-4-webcam'), None) \
            or {'size': 0.2, 'x': 0.78, 'y': 0.7}
        session = [{'processTimeStartMs': 0, 'durationMs': secs * 1000}]
        meta.update({'recorders': [{'id': 'channel-2-display', 'configuration': {'pointWidth': 1512}, 'sessions': session},
                                   {'id': 'channel-0-input', 'sessions': session}]
                     + ([{'id': 'channel-4-webcam', 'configuration': cam_cfg, 'sessions': session}]
                        if os.path.exists(os.path.join(rec, 'channel-4-webcam-0.mp4')) else []),
                     'audio': meta.get('audio') or {'systemVolume': 0.5, 'micVolume': 1},
                     'recovered': True})
        meta.pop('inProgress', None)
        json.dump(meta, open(meta_path, 'w'), indent=2)
        print('RECOVERED metadata.json', flush=True)
    if not os.path.exists(os.path.join(rec, 'cursors.json')):
        json.dump([], open(os.path.join(rec, 'cursors.json'), 'w'))
    return ok


if __name__ == '__main__':
    sys.exit(0 if main(sys.argv[1]) else 1)
