"""Optional macmon cross-check. Keep power samples strictly inside the timed door motion."""
import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
from time import monotonic

import numpy as np

from timing import rows

MODES = [('base', 1), ('hybrid-cpu', 1), ('hybrid-ane', 1), ('hybrid-gpu', 1),
         ('hybrid-ane', 4), ('hybrid-ane', 12), ('blur', 1), ('direct', 1)]
KEYS = ('ane_power', 'gpu_power', 'cpu_power')
FRAMES = 2280
SAMPLES = 32


def collect(root, resources, tool, method, period, out):
    args = [root/'bin/play', root, resources, 'court202', method, out, str(FRAMES), str(period), '--pace']
    with subprocess.Popen(args, env=dict(os.environ, MTL_DEBUG_LAYER='0')) as player:
        # Give the player time to finish initialization and its 48 warm-up frames.
        try:
            player.wait(timeout=2.25)
        except subprocess.TimeoutExpired:
            pass
        frame_log = out/'frames.csv'
        if player.poll() is not None or not frame_log.exists() or not frame_log.stat().st_size:
            raise RuntimeError('player not ready')
        start = monotonic()
        data = []
        # Keep only aggregate SoC estimates. Do not store the complete system report.
        with subprocess.Popen([tool, 'pipe', '--interval', '500', '--samples', str(SAMPLES)],
                              text=True, stdout=subprocess.PIPE) as monitor:
            for line in monitor.stdout:
                row = json.loads(line)
                data.append(dict(seconds=monotonic()-start, **{key: float(row[key]) for key in KEYS}))
        if monitor.returncode or player.poll() is not None or len(data) != SAMPLES:
            raise RuntimeError('incomplete power window')
        if player.wait():
            raise RuntimeError('player failed')
    with (out/'power.csv').open('x') as f:
        w = csv.DictWriter(f, fieldnames=['seconds', *KEYS])
        w.writeheader()
        w.writerows(data)


def summarize(folder):
    results = {}
    for i, (method, period) in enumerate(MODES+MODES[::-1]):
        name = method+'-'+str(120//period)
        out = folder/(str(i)+'-'+name)
        frames = rows(out/'frames.csv')[48:]
        if (len(frames) != FRAMES or any(r['lamps'] != '2' or r['image'] for r in frames)
                or sum(float(r['update_ms']) > 0 for r in frames) != (0 if method=='base' else FRAMES//period)):
            raise ValueError('bad update count')
        samples = rows(out/'power.csv')
        t = np.array([float(row['seconds']) for row in samples])
        if len(samples) != SAMPLES or not 14 < t[-1] < 17.5 or np.min(np.diff(t)) < .2:
            raise ValueError('unexpected sample timing')
        # The power domain may stay up for several seconds after loading a model.
        # Keep all readings for inspection, compare the same last eight seconds of each pass.
        tail = samples[-16:]
        result = {}
        for key in KEYS:
            a = np.array([float(row[key]) for row in tail])
            if not np.isfinite(a).all() or np.min(a)<0:
                raise ValueError('invalid power')
            result[key] = dict(mean=float(a.mean()), p50=float(np.median(a)), p95=float(np.percentile(a,95)))
        results.setdefault(name, []).append(result)
        print(name, *[round(result[k]['mean'], 5) for k in KEYS], flush=True)
    with (folder/'results.json').open('x') as f:
        json.dump(results, f, indent=2, allow_nan=False)


def measure(root, resources, tool):
    version = subprocess.check_output([tool, '--version'], text=True).strip()
    folder = root/'power'
    folder.mkdir()
    (folder/'version.txt').write_text(version+'\n')
    for i, (method, period) in enumerate(MODES+MODES[::-1]):
        name = method+'-'+str(120//period)
        out = folder/(str(i)+'-'+name)
        collect(root, resources, tool, method, period, out)
        print(out.name, 'ANE last 16', [round(float(x['ane_power']), 4)
                                       for x in rows(out/'power.csv')[-16:]], flush=True)
    summarize(folder)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('resources', type=Path)
    parser.add_argument('macmon', type=Path)
    args = parser.parse_args()
    measure(args.root, args.resources, args.macmon)
