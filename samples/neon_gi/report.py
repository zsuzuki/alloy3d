"""Validate paired captures and write a portable, offline viewer. No browser-side relighting."""
import argparse
import base64
import csv
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path

import numpy as np
from PIL import Image

from demo import CAMERAS, STATES, camera, command


def compare(a, b):
    delta = np.abs(a.astype('i2') - b)
    peak = delta.max(axis=-1)
    return dict(mean=round(float(delta.mean()), 4), maximum=int(peak.max()),
                changed=round(float(100*np.mean(peak >= 5)), 2))


def encode(rgb):
    stream = BytesIO()
    Image.fromarray(rgb).save(stream, 'WEBP', lossless=True, method=3)
    data = stream.getvalue()
    if not np.array_equal(rgb, np.asarray(Image.open(BytesIO(data)))):
        raise ValueError('lossless encoding failed')
    return base64.b64encode(data).decode('ascii')


def load(captures):
    with (captures/'captures.csv').open() as f:
        index = list(csv.DictReader(f))
    with (captures/'frames.csv').open() as f:
        rows = list(csv.DictReader(f))
    shots = (captures/'shots.txt').read_text().splitlines()
    images, lookup, metrics, seen = {}, {}, {}, set()
    methods = ['direct', 'signs', 'reference', 'boost']
    if any(rec['method'] == 'hybrid' for rec in index):
        methods.extend(('hybrid', 'tinted'))
    for rec, row, shot in zip(index, rows, shots, strict=True):
        view, state, mode = [rec[k] for k in ('view', 'state', 'method')]
        power = STATES[state]
        key = (view, state, mode)
        if key in seen or mode not in methods or shot != command(mode, power, camera(view, .5)):
            raise ValueError(f'camera or method mismatch {key}')
        if (int(row['active']) != (0 if mode == 'signs' else 2*sum(power))
                or (float(row['red']), float(row['cyan'])) != power):
            raise ValueError(f'wrong circuit state {key}')
        seen.add(key)
        lookup[key] = captures/rec['file']
    cache = {}
    for view in CAMERAS:
        for state in STATES:
            frames = {}
            for mode in methods:
                pixels = np.asarray(Image.open(lookup[view, state, mode]).convert('RGB'))
                if pixels.shape != (810, 1440, 3):
                    raise ValueError('wrong image size')
                frames[mode] = pixels
                digest = sha256(pixels).hexdigest()
                if digest not in images:
                    images[digest] = encode(pixels)
                cache[f'{view}-{state}-{mode}'] = digest
            for mode in methods[1:]:
                result = compare(frames['direct'], frames[mode])
                if state == 'off' and result['maximum'] > 1:
                    raise ValueError('residual glow while both lamps are off')
                if state != 'off' and mode == 'reference' and not result['maximum']:
                    raise ValueError('missing indirect light')
                metrics[f'{view}-{state}-{mode}'] = result
            if 'hybrid' in methods:
                for mode in ('hybrid', 'tinted'):
                    metrics[f'{view}-{state}-{mode}_error'] = compare(frames['reference'], frames[mode])
    return dict(images=images, keys=cache, metrics=metrics, model='hybrid' in methods)


def report(root, dest):
    data = load(dest/'captures')
    data['quality'] = json.loads((root/'basis/fields.json').read_text())
    with (dest/'bench/summary.csv').open() as f:
        data['timings'] = {r['method']: [round(float(r[k]), 3) for k in ('p50', 'p95', 'p99')]
                           for r in csv.DictReader(f)
                           if r['scope'] == 'all' and r['metric'] == 'wall_ms'}
    with (dest/'metrics.json').open('x') as f:
        json.dump({k: data[k] for k in ('quality', 'metrics', 'timings')}, f, indent=2)
    template = Path(__file__).with_name('report.html').read_text()
    if template.count('@@NEON_DATA@@') != 1:
        raise ValueError('missing payload slot')
    with (dest/'index.html').open('x') as f:
        f.write(template.replace('@@NEON_DATA@@', json.dumps(data, separators=(',', ':'))))
    print(dest/'index.html')


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('root', type=Path)
    ap.add_argument('destination', type=Path)
    args = ap.parse_args()
    report(args.root, args.destination)
