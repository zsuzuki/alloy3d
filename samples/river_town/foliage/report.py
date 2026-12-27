"""Build a self-contained local comparison directory from compare.py results."""
import argparse
import csv
import json
from itertools import groupby
from pathlib import Path
import shutil
import subprocess
from uuid import uuid4
from zipfile import ZipFile, ZIP_DEFLATED

import numpy as np
from compare import runs


def records(folder, name):
    with (folder / name).open() as f:
        return list(csv.DictReader(f))


def metrics(values):
    return dict(zip(('avg', 'p50', 'p95', 'p99', 'max'),
                    map(float, [np.mean(values), *np.percentile(values, [50, 95, 99, 100])])))


def profile(root, variant, pack, results):
    timings = {'fast': [], 'pace': []}
    runs_info = []
    worst = 0
    for who, mode, label in runs():
        if who != variant:
            continue
        folder = root / label
        info, = records(folder, 'run.csv')
        frames = records(folder, 'frames.csv')
        if (info['variant'] != who or info['mode'] != mode or
                [int(r['frame']) for r in frames] != list(range(60, 1980)) or
                any(r['cached'] != '1' or r['file'] for r in frames)):
            raise ValueError('unexpected run ' + label)
        runs_info.append(info)
        timings[mode].extend(frames)
        for name in ('frames.csv', 'run.csv'):
            results.write(folder / name, f'{label}/{name}')
        if mode == 'pace':
            misses = (float(r['latency']) > 1000 / 120 for r in frames)
            for exceeded, streak in groupby(misses):
                if exceeded:
                    worst = max(worst, len(list(streak)))

    fast = timings['fast']
    areas = list(dict.fromkeys(r['area'] for r in fast))
    if len(areas) != 8 or [r['area'] for r in fast] != [r['area'] for r in timings['pace']]:
        raise ValueError('inconsistent paths')
    groups = {k: metrics([float(r['gpu']) for r in fast if r['area'] == k]) for k in areas}
    stats = {key: metrics([float(r[key]) for r in fast])
             for key in ('cpu', 'encode', 'gpu', 'interval', 'draws')}
    latency = np.array([float(r['latency']) for r in timings['pace']])
    memory = {k: metrics([float(r[k]) for r in runs_info])
              for k in ('load_ms', 'collision_ms', 'bytes', 'rss')}
    files = [p for p in pack.iterdir() if p.suffix in ('.bin', '.glb', '.png', '.ibl')]
    device, = {r['device'] for r in runs_info}
    return dict(device=device, count=len(fast), size=sum(p.stat().st_size for p in files),
                misses=int((latency > 1000 / 120).sum()), slow=int((latency > 1000 / 60).sum()),
                streak=worst, latency=metrics(latency), groups=groups, **memory, **stats)


def report(root, grove, out):
    out.mkdir()
    info, images = {}, {}
    with ZipFile(out / 'measurements.zip', 'x', compression=ZIP_DEFLATED) as results:
        for variant, pack in [('natural', root / 'natural'), ('grove', grove)]:
            info[variant] = profile(root, variant, pack, results)
            folder = root / ('check-' + variant)
            shots = records(folder, 'frames.csv')
            if len({s['area'] for s in shots}) != 14:
                raise ValueError('missing captures')
            for s in shots:
                name = s['area']
                dest = out / f'{name}-{variant}-{uuid4()}.png'
                subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-n', '-f', 'rawvideo',
                                '-pixel_format', 'bgra', '-s', '1600x1000', '-i', folder / s['file'],
                                '-frames:v', '1', '-pix_fmt', 'rgb24', dest], check=True)
                images.setdefault(name, []).append(dest.name)
    a, b = info.values()
    if (a['device'] != b['device'] or list(a['groups']) != list(b['groups']) or
            any(len(pair) != 2 for pair in images.values())):
        raise ValueError('unmatched captures or devices')
    movie, = root.glob('approach-*.mp4')
    shutil.copyfile(movie, out / movie.name)
    (out / 'stats.json').write_text(json.dumps(info, indent=2))
    data = json.dumps(dict(images=images, movie=movie.name, **info)).replace('<', r'\u003c')
    html = Path(__file__).with_name('report.html').read_text()
    (out / 'index.html').write_text(html.replace('/*DATA*/', data))
    print(out / 'index.html')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('grove', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    report(args.root, args.grove, args.out)
