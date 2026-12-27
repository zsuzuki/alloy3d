"""Check for stale indirect light during the exact door motion used in paced rendering."""
import argparse
import json
from pathlib import Path

import numpy as np

from assess import field, frozen, lum, metrics, regions, run
from timing import rows


def motion_indices(period):
    # One full cycle, starting from fully closed. The measured segment starts 48 ticks later.
    tick = np.arange(120)
    def shift(t):
        return np.minimum(t, 120-t)
    return shift(tick), shift((tick//period)*period)


def verify_motion(root, poses):
    for folder, period in [('paced', 1), ('paced30', 4), ('paced10', 12)]:
        logs = sorted((root/folder).glob('*-hybrid/frames.csv'))
        if len(logs) != 2:
            raise ValueError('expected a forward and reverse benchmark')
        for log in logs:
            events = rows(log)[48:]
            i = (np.arange(480)+48)%120
            ticks, held = motion_indices(period)
            np.testing.assert_allclose([float(e['shift']) for e in events],
                                       poses[ticks[i], 0, 0], atol=.00001)
            np.testing.assert_array_equal([float(e['update_ms']) > 0 for e in events],
                                          ticks[i]==held[i])


def sweep(root):
    if frozen(root) != json.loads((root/'frozen.json').read_text()):
        raise ValueError('unfrozen model')
    name = 'court202'
    scene = json.loads((root/'test/scenes.json').read_text())['rooms'][name]
    travel = scene['travel']
    dest = root/'motion'
    dest.mkdir()
    base = root/'test'/name
    (dest/(name+'.bin')).symlink_to(Path(str(base)+'.bin').resolve())
    states = np.fromfile(str(base)+'.states', '<f4').reshape(-1, 7, 4)
    if states[0, 0, 0] != 0 or states[0, 0, 1] != 2:
        raise ValueError('expected a closed door and two lamps')
    poses = np.repeat(states[:1], 61, axis=0)
    poses[:, 0, 0] = travel*(1-np.abs(np.arange(61, dtype='f')/60-1))
    poses.tofile(dest/(name+'.states'))
    verify_motion(root, poses)
    for label, seed in [('a', 123019), ('b', 709031)]:
        run(root/'bin/bake', dest, dest/label, 131072, seed, name)
    ref = sum(field(dest/d/(name+'.f32'), 61) for d in ('a', 'b'))*.5
    run(root/'bin/measure', dest/name, root/'models', 'hybrid', 'ane', 'export', '1',
        dest/'hybrid', debug=True)
    predicted = field(dest/'hybrid/field.f32', 61)
    # The five poses shared with the static test must agree in both pipelines.
    for sequence, saved in [(ref, root/'refined/court202.f32'),
                            (predicted, root/'outputs/court202/hybrid-ane/field.f32')]:
        np.testing.assert_allclose(sequence[::15], field(saved, len(states))[::8],
                                   atol=.00001, rtol=.001)
    masks = regions(scene['corner'])
    result = {}
    for period in (1, 2, 4, 6, 12):
        actual, held = motion_indices(period)
        report = result[120//period] = {}
        for key in ('entry', 'outside'):
            y = ref[:, :, masks[key]][actual]
            x = predicted[:, :, masks[key]][held]
            report[key] = dict(relative=metrics(x, y)['relative_l1'],
                               stale=metrics(x, predicted[:, :, masks[key]][actual])['relative_l1'],
                               baseline=metrics(ref[:, :, masks[key]][held], y)['relative_l1'],
                               peak_jump=float(np.max(abs(np.diff(lum(x).mean(1), append=lum(x[:1]).mean())))))
        if period == 1:
            result['reference'] = [float(v) for v in lum(ref[:, :, masks['outside']][actual]).mean(1)]
        report['brightness'] = [float(v) for v in lum(predicted[:, :, masks['outside']][held]).mean(1)]
        print(120//period, report['entry'], report['outside'], flush=True)
    with (dest/'quality.json').open('x') as f:
        json.dump(result, f, indent=2, allow_nan=False)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    sweep(parser.parse_args().root)
