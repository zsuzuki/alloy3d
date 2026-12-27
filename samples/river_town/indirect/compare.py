"""Check matched renders and summarize the shop benchmark. Requires local experiment files only."""
import argparse
import csv
import json
from pathlib import Path
import zlib

import numpy as np
from devices import quantiles, stacks

CAMERAS = ('outfitter', 'key', 'supply', 'doorway')
STILLS = ('base', 'keys', 'ane', 'dense', 'reference')
ORDER = ('base', 'keys', 'ane', 'dense', 'gpu', 'cpu')
PIXELS = 1600 * 1000


def rows(path):
    with path.open() as stream:
        return list(csv.DictReader(stream))


def signature(frames):
    return [tuple(row[k] for k in ('frame', 'view', 'phase', 'reset', 'draws', 'shadows', 'cached', 'lights'))
            for row in frames]


def captures(root):
    files, expected = {}, None
    for tag in STILLS:
        path = root / 'check' / tag
        frames = rows(path / 'frames.csv')
        match = signature(frames)
        if expected is None:
            expected = match
        if match != expected or len(frames) != 259:
            raise ValueError(f'camera, light or draw mismatch in {tag}')
        files[tag] = [path / r['file'] for r in frames]
    baseline = {r['area']: root / 'baseline' / r['file'] for r in rows(root / 'baseline/frames.csv')}
    for tag, paths in files.items():
        if paths[0].read_bytes() != baseline['branches'].read_bytes():
            raise ValueError(f'{tag} affected pixels outside the shop')
        if paths[-1].read_bytes() != baseline['underleaf'].read_bytes():
            raise ValueError(f'{tag} did not restore the original lighting')
    if files['base'][1].read_bytes() != baseline['underleaf'].read_bytes():
        raise ValueError('original lighting changed')

    result = {name: [] for name in CAMERAS}
    for i, row in enumerate(frames[2:-1], 2):
        view, phase = row['view'], int(round(float(row['phase']) * 128))
        if phase != 1 + 2 * ((i-2)//4) or view != CAMERAS[(i-2) % 4] or int(row['reset']):
            raise ValueError('expected all 64 held-out times and four fixed views')
        result[view].append((phase, {tag: files[tag][i] for tag in STILLS}))
    return result


def screen(root):
    # Code values of the final sRGB image, after SSAO, bloom and tone mapping.
    result = {}
    for view, series in captures(root).items():
        data = {}
        for phase, sources in series:
            def pixels(tag):
                return np.fromfile(sources[tag], 'u1').reshape(PIXELS, 4).astype('i2')

            ref = pixels('reference')
            scores = {}
            for tag in STILLS[:-1]:
                d = pixels(tag)
                d -= ref
                d[:, 3] = 0
                np.abs(d, out=d)
                if tag == 'base':
                    # Same mask for all methods. At least two code values on any RGB channel.
                    active = (d[:, 0] >= 2) | (d[:, 1] >= 2) | (d[:, 2] >= 2)
                sq = np.square(d, dtype='i4')
                scores[tag] = dict(sse=int(sq.sum()), active_sse=int(sq[active].sum()),
                                   absolute=int(d.sum()), peak=int(d.max()))
            data[phase] = dict(active=int(active.sum()), errors=scores)
        result[view] = data
        print(view, summarize([data]), flush=True)
    return dict(views={name: summarize([data]) for name, data in result.items()},
                overall=summarize(result.values()), samples=result)


def summarize(items):
    frames = [r for series in items for r in series.values()]
    n = len(frames) * PIXELS
    active = sum(r['active'] for r in frames)
    result = dict(pixels=n, active=active)
    for tag in STILLS[:-1]:
        errors = [r['errors'][tag] for r in frames]
        result[tag] = dict(rmse=(sum(e['sse'] for e in errors) / (3*n))**.5,
                           active_rmse=(sum(e['active_sse'] for e in errors) / (3*active))**.5 if active else None,
                           mae=sum(e['absolute'] for e in errors) / (3*n), peak=max(e['peak'] for e in errors))
    return result


def storage(root):
    files = {'keys': [root / 'keys.bin'], 'dense': [root / 'dense.bin'],
             'ane': [root / 'net/probes.f16', *sorted((root / 'net/Outfitter.mlmodelc').rglob('*'))]}
    result = {}
    for tag, names in files.items():
        data = b''.join(p.read_bytes() for p in names if p.is_file())
        result[tag] = dict(raw=len(data), deflate=len(zlib.compress(data, 6)))
    return result


def timing(root, action):
    expect = None
    groups = {tag: [] for tag in ORDER}
    step = 12 if action == 'walk' else 1
    for i, tag in enumerate(ORDER + ORDER[::-1]):
        folder = root / action / f'{i}-{tag}'
        meta, = rows(folder / 'run.csv')
        frames = rows(folder / 'frames.csv')
        if meta['mode'] != tag or int(meta['width']) != 2560 or len(frames) != 1200:
            raise ValueError(f'bad trial {folder}')
        current = (meta['device'], signature(frames))
        if expect is None:
            expect = current
        if current != expect or any(r['file'] for r in frames):
            raise ValueError(f'input mismatch or readback during replay {folder}')
        for j, row in enumerate(frames):
            changed = j % step == 0
            phase = (j // step + 1) * step / 1200
            if (abs(float(row['phase']) - phase) > 1e-6 or int(row['frame']) != 60+j
                or bool(int(row['cached'])) == changed
                or (float(row['work']) > 0) != (changed and tag != 'base')
                or (float(row['upload']) > 0) != (changed and tag != 'base')
                or (float(row['predict']) > 0) != (changed and tag in ('ane', 'gpu', 'cpu'))):
                raise ValueError(f'missing update in {folder}, frame {j}')
        groups[tag].append((meta, frames))
    result = dict(device=expect[0])
    for tag, pairs in groups.items():
        frames = [r for _, seq in pairs for r in seq]

        def column(name):
            x = np.array([float(r[name]) for r in frames])
            if not np.isfinite(x).all() or (x < 0).any():
                raise ValueError(f'unexpected value in {name}')
            return x

        if (column('latency') < column('gpu') - 1e-4).any() or (column('gpu') <= 0).any():
            raise ValueError('unusable GPU or wall clock timing')
        data = dict(frames=len(frames), rss=max(int(m['rss']) for m, _ in pairs),
                    load_ms=[float(m['load_ms']) for m, _ in pairs],
                    miss=int((column('wait') > 0).sum()),
                    over120=int((column('latency') > 1000/120).sum()),
                    over60=int((column('latency') > 1000/60).sum()))
        for metric in ('cpu', 'gpu', 'interval', 'latency', 'wake', 'wait'):
            data[metric] = quantiles(column(metric))
        data['gpu_runs'] = [quantiles([float(r['gpu']) for r in seq]) for _, seq in pairs]
        data['latency_runs'] = [quantiles([float(r['latency']) for r in seq]) for _, seq in pairs]
        changes = column('cached') == 0
        data['updates'] = int(changes.sum())
        data['gpu_refresh'] = quantiles(column('gpu')[changes])
        if step > 1:
            data['gpu_cached'] = quantiles(column('gpu')[~changes])
        for metric in ('predict', 'pack', 'work', 'upload'):
            data[metric] = quantiles(column(metric)[changes])
        result[tag] = data
        print(action, tag, data['latency'], data['work'], data['miss'], flush=True)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('action', choices=('screen', 'timing'))
    args = parser.parse_args()
    root = args.root
    if args.action == 'screen':
        data = screen(root)
        print('overall', data['overall'])
    else:
        data = {k: timing(root, k) for k in ('walk', 'stress')}
        if data['walk']['device'] != data['stress']['device']:
            raise ValueError('device changed between measurements')
        data['storage'] = storage(root)
        data['traces'] = {p: stacks(root / f'{p}.xml') for p in
                          ('ane-prof', 'walk-ane', 'walk-cpu', 'stress-ane') if (root / f'{p}.xml').exists()}
    with (root / f'{args.action}.json').open('x') as f:
        json.dump(data, f, indent=2)


if __name__ == '__main__':
    main()
