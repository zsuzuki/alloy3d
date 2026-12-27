"""Build a self-contained local comparison directory from compare.py results."""
import argparse
import csv
import json
from itertools import groupby
from pathlib import Path
import shutil
import struct
import subprocess
from uuid import uuid4
from zipfile import ZipFile, ZIP_DEFLATED

import numpy as np
from compare import runs, GROUPED, ORIGINAL


def records(folder, name):
    with (folder / name).open() as f:
        return list(csv.DictReader(f))


def metrics(values):
    return dict(zip(('avg', 'p50', 'p95', 'p99', 'max'),
                    map(float, [np.mean(values), *np.percentile(values, [50, 95, 99, 100])])))


def near_assets(pack):
    # Expanded totals for the 28 high-detail crowns, independent of camera and culling.
    table = (pack / 'trees.bin').read_bytes()
    _, types, trees, per_tree = struct.unpack_from('<4sIII', table)
    per_type = []
    size = len(table)
    for i in range(types):
        glb = (pack / f'branch{i}.glb').read_bytes()
        size += len(glb)
        length, = struct.unpack_from('<I', glb, 12)
        doc = json.loads(glb[20:20+length])
        triangles = leaves = 0
        for mesh in doc['meshes']:
            primitive, = mesh['primitives']
            faces = doc['accessors'][primitive['indices']]['count'] // 3
            triangles += faces
            if mesh['name'] == 'leaves':
                # Each independent fan has two more vertices than triangles.
                vertices = doc['accessors'][primitive['attributes']['POSITION']]['count']
                leaves += (vertices - faces) // 2
        per_type.append((leaves, triangles))
    # Skip the tree sphere before each group of packed 48-byte placements.
    kinds = np.ndarray((trees, per_tree), '<u4', table, 32, (16+48*per_tree, 48))
    leaves, triangles = np.array(per_type)[kinds].sum(axis=(0, 1))
    return dict(bytes=size, leaves=int(leaves), triangles=int(triangles), perTree=per_tree)


def route_stats(fast, paced, worst, sections):
    areas = list(dict.fromkeys(r['area'] for r in fast))
    if len(areas) != sections or [r['area'] for r in fast] != [r['area'] for r in paced]:
        raise ValueError('inconsistent paths')
    groups = {k: metrics([float(r['gpu']) for r in fast if r['area'] == k]) for k in areas}
    stats = {key: metrics([float(r[key]) for r in fast])
             for key in ('cpu', 'encode', 'gpu', 'interval', 'draws', 'instances')}
    latency = np.array([float(r['latency']) for r in paced])
    return dict(count=len(fast), misses=int((latency > 1000 / 120).sum()),
                slow=int((latency > 1000 / 60).sum()), streak=worst,
                latency=metrics(latency), groups=groups, **stats)


def verify_fork_replays(root):
    # Ensure the speed comparison does not silently change visibility, lights or shadow caching.
    keys = ('frame', 'area', 'lights', 'near', 'mid', 'far', 'billboard', 'cached', 'shadows')
    for variant, _, label in runs(GROUPED):
        if variant != 'grove':
            continue
        base = records(root / label, 'frames.csv')
        forks = records(root / (label.removesuffix('grove') + 'forks'), 'frames.csv')
        for a, b in zip(base, forks, strict=True):
            if any(a[k] != b[k] for k in keys) or int(a['instances']) != 5 * int(b['instances']):
                raise ValueError(f"unmatched replay {label} at frame {a['frame']}")


def profile(root, variant, pack, results, pair=ORIGINAL):
    timings = {'fast': [], 'pace': [], 'close': [], 'close-pace': []}
    runs_info = []
    worst = {'pace': 0, 'close-pace': 0}
    assets = near_assets(pack) if pair == GROUPED else None
    for who, mode, label in runs(pair):
        if who != variant:
            continue
        folder = root / label
        info, = records(folder, 'run.csv')
        frames = records(folder, 'frames.csv')
        if (info['variant'] != who or info['mode'] != mode or
                [int(r['frame']) for r in frames] != list(range(60, 1980)) or
                any(r['cached'] != '1' or r['file'] for r in frames)):
            raise ValueError('unexpected run ' + label)
        if assets and any(int(r['instances']) != int(r['near'])*assets['perTree'] for r in frames):
            raise ValueError('unexpected near placements ' + label)
        runs_info.append(info)
        timings[mode].extend(frames)
        for name in ('frames.csv', 'run.csv'):
            results.write(folder / name, f'{label}/{name}')
        if mode in worst:
            misses = (float(r['latency']) > 1000 / 120 for r in frames)
            for exceeded, streak in groupby(misses):
                if exceeded:
                    worst[mode] = max(worst[mode], len(list(streak)))

    stats = route_stats(timings['fast'], timings['pace'], worst['pace'], 8)
    if assets:
        stats['assets'] = assets
        stats['close'] = route_stats(timings['close'], timings['close-pace'], worst['close-pace'], 2)
    memory = {k: metrics([float(r[k]) for r in runs_info])
              for k in ('load_ms', 'collision_ms', 'bytes', 'rss')}
    files = [p for p in pack.iterdir() if p.suffix in ('.bin', '.glb', '.png', '.ibl')]
    device, = {r['device'] for r in runs_info}
    return dict(device=device, loads=len(runs_info), size=sum(p.stat().st_size for p in files),
                **memory, **stats)


def report(root, grove, out, forks=None):
    if forks:
        verify_fork_replays(root)
    out.mkdir()
    info, images = {}, {}
    pair = GROUPED if forks else ORIGINAL
    packs = {'natural': root / 'natural', 'grove': grove, 'forks': forks}
    with ZipFile(out / 'measurements.zip', 'x', compression=ZIP_DEFLATED) as results:
        for variant in pair:
            info[variant] = profile(root, variant, packs[variant], results, pair)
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

    def copy_movie(prefix):
        movie, = root.glob(prefix + '-*.mp4')
        shutil.copyfile(movie, out / movie.name)
        return movie.name

    (out / 'stats.json').write_text(json.dumps(info, indent=2))
    media = dict(movie=copy_movie('approach'), closeMovie=copy_movie('close') if forks else None)
    data = json.dumps(dict(images=images, **media, **info)).replace('<', r'\u003c')
    html = Path(__file__).with_name('report.html').read_text()
    (out / 'index.html').write_text(html.replace('/*DATA*/', data))
    print(out / 'index.html')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('grove', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--forks', type=Path)
    args = parser.parse_args()
    report(args.root, args.grove, args.out, args.forks)
