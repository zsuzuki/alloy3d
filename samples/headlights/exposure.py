"""Optional diagnostic. Keep the network frozen, vary only its input intensity and chromaticity."""
import argparse
import json
from pathlib import Path
import subprocess

import numpy as np

from prepare import COLOR, TICKS
from quality import raw, reference, l1, pulse
from run import ENV


def compare(root, models):
    dest = root/'exposure'
    dest.mkdir()
    states = np.fromfile(root/'scene/van.states', '<f4').reshape(TICKS, 7, 4)
    truth = reference(root)[0][:, :3]
    results = {}
    # Uniformly scaling both sources preserves linear, one-bounce diffuse transport.
    # Compare RGB only. No per-probe calibration, no use of target data as input.
    for white in (False, True):
        for k in (1., .25, 4., 16.):
            tag = ('neutral' if white else 'original')+'-'+str(k)
            if not white and k==1:
                rgb = raw(root/'export/hybrid-ane/field.f32')[:, :3]
            else:
                work = dest/tag
                work.mkdir()
                (work/'van.bin').symlink_to((root/'scene/van.bin').resolve())
                test = states.copy()
                for j in (2, 4):
                    if white:
                        test[:, j, :3] = test[:, j, :1]
                    test[:, j, :3] *= k
                test.tofile(work/'van.states')
                subprocess.run([root/'bin/measure', work/'van', models, 'hybrid', 'ane',
                                'export', '1', work/'prediction'], env=ENV, check=True)
                rgb = raw(work/'prediction/field.f32')[:, :3]/k
                if white:
                    rgb *= COLOR[None, :, None, None, None]
            result = dict(full=l1(rgb, truth), first=l1(rgb[:180], truth[:180]),
                          second=l1(rgb[180:], truth[180:]),
                          peak=float(pulse(rgb).max()/pulse(truth).max()))
            print(tag, result, flush=True)
            results[tag] = result
    with (dest/'metrics.json').open('x') as f:
        json.dump(results, f, indent=2, allow_nan=False)


if __name__=='__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('root', type=Path)
    cli.add_argument('models', type=Path)
    args = cli.parse_args()
    compare(args.root, args.models)
