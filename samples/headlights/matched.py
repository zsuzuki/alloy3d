"""Hold the predictor, interpolation and 30 Hz cadence fixed across GPU and Core ML."""
import argparse
import json
from pathlib import Path
import subprocess as sp

from metrics import summarize
from quality import grid, score
from run import ENV, LEAD, drive, tag

MODES = [('blur32', 4, 'lead'), LEAD[-1], ('blur', 4, 'lead')]


def compare(root, resources, models):
    dest = root/'matched'
    dest.mkdir()
    order = MODES + MODES[::-1]
    for i, mode in enumerate(MODES + order*2):
        audit = i<len(MODES)
        folder = dest/(('audit-' if audit else f'{i:02}-')+tag(mode))
        print(folder.name, flush=True)
        sp.run(drive(root, resources, models, folder, mode, audit=audit), env=ENV, check=True)
    ref = grid(root/'reference/grid.bin')
    rows = {}
    for mode in MODES:
        key = tag(mode)
        audit = dest/('audit-'+key)
        summarize([audit], mode)
        runs = sorted(dest.glob('??-'+key))
        if len(runs)!=4:
            raise ValueError('incomplete comparison')
        stats = rows[key] = summarize(runs, mode)
        light = score(grid(audit/'grid.bin'), ref)
        stats.update(l1=light['l1'], peak=light['peak'])
        print(key, *(round(n, 4) for n in (stats['frame_ms'][0], stats['cpu_ms'],
              stats['input_per_frame_ms'], stats['l1'])), stats['miss8'])
    with (dest/'results.json').open('x') as f:
        json.dump(rows, f, indent=2, allow_nan=False)


if __name__=='__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    for key in ('root', 'resources', 'models'):
        cli.add_argument(key, type=Path)
    args = cli.parse_args()
    compare(args.root, args.resources, args.models)
