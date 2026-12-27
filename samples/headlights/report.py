"""Assemble an offline viewer with exact Metal captures and per-frame telemetry."""
import argparse
import json
from pathlib import Path

import numpy as np

from media import METHODS, WIDTH, HEIGHT
from metrics import table
from prepare import HZ, TICKS


def load(path):
    return json.loads(path.read_text())


def delay(values):
    # Compare the time centroid of the light curves over the same finite pass.
    # The moving surface sees a different part of the grid at each tick.
    def center(signal):
        return float(np.average(np.arange(TICKS)*1000/HZ, weights=signal))
    baseline = center(values['ane-120-sync'])
    return {k: center(v)-baseline for k, v in values.items()}


def make(root, folder):
    info = load(root/'reference/quality.json')
    benchmark = load(root/'bench/results.json')
    power = load(root/'power/results.json')
    second = load(root/'power32/results.json')
    for method in ('blur32-120-lead', 'ane-120-lead'):
        power[method+'-pair'] = second[method]
    cab = load(root/'cab/check.json')
    for key in ('surface', *METHODS[1:]):
        if len(cab[key]['curve'])!=TICKS:
            raise ValueError('incomplete cab check for '+key)
    delays = dict(stripe=delay({k: v['pulse'] for k, v in info['packed'].items()}),
                  cab=delay({k: v['curve'] for k, v in cab.items() if k!='count'}))
    matched = load(root/'matched/results.json')
    restart = load(root/'restart/results.json')
    hashes = {(root/sub/'weights.sha256').read_text()
              for sub in ('export', 'audit', 'restart', 'bench', 'power', 'power32')}
    if len(hashes)!=1:
        raise ValueError('weights changed between runs')
    clip, = folder.glob('*.mp4')
    images = load(folder/'pixels.json')
    if images['methods']!=METHODS or len(images['frames'])!=TICKS:
        raise ValueError('incomplete images')
    for i in range(TICKS):
        if not (folder/'frames'/f'{i}.js').is_file():
            raise FileNotFoundError(f'missing tick {i}')
    shift, ages = {}, {}
    for mode in METHODS[2:]:
        f = table(root/'audit'/f'van-{mode}'/'frames.csv')
        f = f[f['tick']>=0]
        np.testing.assert_array_equal(f['tick'], np.arange(TICKS))
        shift[mode] = (100*(f['at']-f['x'])).round(3).tolist()
        ages[mode] = f['source_age_ms'].round(3).tolist()
    launch = []
    for data in [root/'audit/stop-ane-30-lead', root/'restart/audit']:
        records = table(data/'frames.csv')
        sl = records[(records['tick']>=300) & (records['tick']<=312)]
        np.testing.assert_array_equal(sl['tick'], np.arange(300, 313))
        launch.append((np.abs(sl['at']-sl['x'])*100).round(3).tolist())
    if images['mae'][0]<=0 or images['mae'][1]!=0:
        raise ValueError('invalid direct and reference pair')
    data = dict(quality=info, bench=benchmark, power=power, cab=cab, restart=restart, images=images,
                dx=shift, ages=ages, launch=launch, ticks=TICKS, w=WIDTH, h=HEIGHT,
                delays=delays, matched=matched, weights=next(iter(hashes)).strip())
    payload = json.dumps(data, ensure_ascii=False, separators=(',', ':'), allow_nan=False)
    page = Path(__file__).with_name('viewer.html').read_text()
    for key, val in [('DATA', payload), ('ANCHOR', (folder/'anchor.txt').read_text()),
                     ('MOVIE', clip.name)]:
        if '{{'+key+'}}' not in page:
            raise ValueError('missing placeholder '+key)
        page = page.replace('{{'+key+'}}', val)
    with (folder/'index.html').open('x') as f:
        f.write(page)
    print(folder/'index.html')


if __name__=='__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('root', type=Path)
    args = cli.parse_args()
    make(args.root, args.root/'viewer')
