"""Run the actual Metal renderer. The movie and the lossless switches use the same shots."""
import argparse
import csv
import math
import os
from pathlib import Path
import subprocess
import uuid

import numpy as np
from PIL import Image

# Each row has eye, target, vertical FOV in radians. All positions are in avenue78 world space.
CAMERAS = {
    'avenue': ((-22., 1.45, -4.78, -11.45, 4.40, -10.85, 1.09),
               (-19.35, 1.53, -5.04, -11.05, 4.96, -10.39, 1.225)),
    'shops': ((-17.60, 1.50, -6.39, -11.65, 2.64, -11.23, 1.08),
              (-14.60, 1.48, -5.50, -11.95, 2.51, -11.20, 1.08)),
    'awning': ((-12.35, 1.50, -11.20, -15.4, 2.62, -11.95, 1.075),
               (-13.55, 1.58, -11.05, -15.2, 2.52, -11.46, 1.025)),
}
STATES = dict(off=(0, 0), red=(1, 0), cyan=(0, 1), both=(1, 1))
SECONDS = 6


def lamps(t):
    """One slow, continuous circuit cycle. All three lighting stages share this pair."""
    def ramp(a, b):
        x = min(1., max(0., (t-a)/(b-a)))
        return x*x*(3-2*x)
    red = 1-ramp(.70, .86)+ramp(2.38, 2.55)-ramp(4.46, 4.64)+ramp(5.12, 5.31)
    cyan = 1-ramp(1.68, 1.94)+ramp(3.58, 3.87)
    return red, cyan


def camera(name, fraction):
    start, end = CAMERAS[name]
    f = .5-.5*math.cos(math.pi*fraction)
    return [a+(b-a)*f for a, b in zip(start, end, strict=True)]


def command(method, lights, view):
    kind, gain = ('reference', 4) if method == 'boost' else (method, 1)
    return kind+' '+' '.join(f'{v:.8g}' for v in (*lights, gain, *view))


def timeline(method, fps):
    n = SECONDS*fps
    for name in CAMERAS:
        for i in range(n):
            yield command(method, lamps(i/fps), camera(name, i/(n-1)))


def render(root, resources, dest, shots, width, height, *, bench=False, debug=False):
    dest.mkdir(parents=True)
    script, log = dest/'shots.txt', dest/'frames.csv'
    script.write_text('\n'.join(shots)+'\n')
    args = [root/'bin/avenue', root, resources, str(width), str(height), script, log,
            'bench' if bench else 'capture']
    return subprocess.Popen(args, env=dict(os.environ, MTL_DEBUG_LAYER=str(int(debug))),
                            stdout=subprocess.DEVNULL if bench else subprocess.PIPE)


def encode(root, resources, dest, shots, width, height, fps, path, options):
    args = ['ffmpeg', '-nostdin', '-n', '-loglevel', 'error', '-f', 'rawvideo', '-pix_fmt', 'bgra',
            '-s', f'{width}x{height}', '-r', str(fps), '-i', '-', '-an', *options, path]
    with render(root, resources, dest, shots, width, height) as player:
        with subprocess.Popen(args, stdin=player.stdout) as encoder:
            player.stdout.close()
            if encoder.wait() or player.wait():
                raise RuntimeError('movie render failed')
    count = subprocess.check_output(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-count_frames',
                                     '-show_entries', 'stream=nb_read_frames', '-of', 'csv=p=0', path])
    if int(count) != len(shots):
        raise ValueError('incomplete movie')
    print(path, flush=True)


def movie(root, resources, dest):
    options = ['-c:v', 'libx264', '-vf', 'scale=out_color_matrix=bt709:out_range=tv',
               '-pix_fmt', 'yuv420p', '-colorspace', 'bt709', '-color_primaries', 'bt709',
               '-color_trc', 'bt709', '-preset', 'medium', '-crf', '14', '-movflags', '+faststart']
    encode(root, resources, dest, list(timeline('reference', 60)), 1920, 1080, 60,
           dest/f'namioto-{uuid.uuid4()}.mp4', options)


def preview(root, resources, dest):
    view = camera('avenue', .5)
    shots = [command('reference', lamps(i/15), view) for i in range(SECONDS*15)]
    options = ['-filter_complex', 'split[a][b];[a]palettegen[p];'
               '[b][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle', '-loop', '0']
    encode(root, resources, dest, shots, 768, 432, 15, dest/f'avenue-{uuid.uuid4()}.gif', options)


def stills(root, resources, dest):
    width, height = 1440, 810
    methods = ['signs', 'direct', 'reference', 'boost']
    if (root/'basis/hybrid.f16').is_file():
        methods.extend(('hybrid', 'tinted'))
    shots = {(view, state, method): command(method, power, camera(view, .5))
             for view in CAMERAS for state, power in STATES.items() for method in methods}
    with render(root, resources, dest, shots.values(), width, height, debug=True) as player:
        with (dest/'captures.csv').open('x') as table:
            writer = csv.writer(table)
            writer.writerow(['view', 'state', 'method', 'file'])
            for key in shots:
                data = player.stdout.read(width*height*4)
                if len(data) != width*height*4:
                    raise RuntimeError('incomplete capture')
                # Lossless BGRA readback to sRGB PNG, no change in brightness.
                frame = Image.frombytes('RGB', (width, height), data, 'raw', 'BGRX')
                path = dest/('-'.join(key)+f'-{uuid.uuid4()}.png')
                frame.save(path, compress_level=3)
                writer.writerow([*key, path.name])
        if player.stdout.read(1) or player.wait():
            raise RuntimeError('still capture failed')
    print(dest/'captures.csv', flush=True)


def benchmark(root, resources, dest):
    # No readback. Reverse the order, warm each mode and replay identical moving shots.
    dest.mkdir(parents=True)
    results = {m: [] for m in ('direct', 'reference')}
    keys = ('mix_ms', 'upload_ms', 'encode_ms', 'gpu_ms', 'wall_ms')
    for i, mode in enumerate(('direct', 'reference', 'reference', 'direct')):
        shots = list(timeline(mode, 60))
        target = dest/f'{i}-{mode}'
        warmup = 60
        with render(root, resources, target, shots[:warmup]+shots, 1280, 720, bench=True) as player:
            if player.wait():
                raise RuntimeError('timing run failed')
        with (target/'frames.csv').open() as f:
            rows = list(csv.DictReader(f))[warmup:]
        if len(rows) != len(shots):
            raise ValueError('incomplete timing run')
        results[mode].extend(rows)
    if any([r[k] for r in results['direct']] != [r[k] for r in results['reference']]
           for k in ('red', 'cyan', 'active', 'faces', 'draws')):
        raise ValueError('different rendering workload')
    with (dest/'summary.csv').open('x') as f:
        writer = csv.writer(f)
        writer.writerow(['method', 'scope', 'metric', 'n', 'p50', 'p95', 'p99'])
        for method, rows in results.items():
            for scope in ('all', 'shadow_updates'):
                selected = rows if scope == 'all' else [r for r in rows if int(r['faces'])]
                for k in keys:
                    values = [float(row[k]) for row in selected]
                    writer.writerow([method, scope, k, len(values),
                                     *np.percentile(values, [50, 95, 99]).round(5)])
    print((dest/'summary.csv').read_text())


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('root', type=Path)
    ap.add_argument('resources', type=Path)
    tasks = dict(movie=movie, preview=preview, stills=stills, benchmark=benchmark)
    ap.add_argument('task', choices=tasks)
    ap.add_argument('destination', type=Path, help='new directory')
    args = ap.parse_args()
    tasks[args.task](args.root, args.resources, args.destination)
