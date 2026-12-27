"""Check frame, request and consumption logs separately. Do not treat update time as frame time."""
import argparse
from collections import defaultdict
import json
from pathlib import Path

import numpy as np

from prepare import HZ, TICKS, SPEED, START, crossing
from run import BENCH, CONTROL, LEAD, LOW_RAYS, RESTART, tag


def table(path):
    a = np.atleast_1d(np.genfromtxt(path, delimiter=',', names=True))
    if not len(a) or not all(np.isfinite(a[k]).all() for k in a.dtype.names):
        raise ValueError(f'bad timing data in {path}')
    return a


def percentiles(a):
    return [round(float(x), 6) for x in np.percentile(a, (50, 95, 99, 100))]


def validate(row, requests, mode, stopped):
    method, period, policy = mode
    times = np.arange(len(row))
    np.testing.assert_array_equal(row['tick'], times)
    expected = crossing() if stopped else START-np.arange(TICKS)*SPEED/HZ
    np.testing.assert_allclose(row['x'], expected, atol=3e-6)
    if not (np.min(row['draws']) > 0 and np.min(row['render_gpu_ms']) > 0):
        raise ValueError('no rendering')
    np.testing.assert_allclose(row['frame_ms']+row['wake_ms'], row['complete_ms'], atol=.2)
    if method in ('base', 'keys'):
        return 0
    sync = policy=='sync'
    due = np.arange(0, len(row), period)
    if policy=='adaptive':
        due = np.union1d(due, [301, 302, 303])
    measured = requests[requests['tick']>=0]
    tick = measured['tick']
    if (not np.all(np.diff(tick)>0) or not np.isin(tick, due).all()
            or (sync and not np.array_equal(tick, due))):
        raise ValueError('missing or duplicate update')
    if ((row['lo']>row['hi']).any() or (row['hi']>times-(not sync)).any()
            or (np.diff(row['hi'])<0).any() or not np.isin(row['hi'], requests['tick']).all()):
        raise ValueError('out-of-order or unrequested result')
    if method in ('ane', 'cpu') and not (measured['predict_ms']>0).all():
        raise ValueError('missing prediction')
    if method.startswith('blur') and measured['predict_ms'].any():
        raise ValueError('unexpected prediction')
    np.testing.assert_allclose(row['source_age_ms'], (times-row['hi'])*1000/HZ, atol=1e-5)
    at = dict(zip(requests['tick'], requests['x']))
    at[-100] = START
    prior = np.array([at[i] for i in row['lo']])
    newest = np.array([at[i] for i in row['hi']])
    np.testing.assert_allclose(row['at'], prior+(newest-prior)*row['q']/256, atol=4e-6)
    return len(due)-len(tick)


def summarize(runs, mode, stopped=False):
    frames, jobs, cpu, rss, passes = [], [], [], [], []
    skipped = 0
    for folder in runs:
        f = table(folder/'frames.csv')
        f = f[f['tick']>=0]
        a = None if mode[0] in ('base', 'keys') else table(folder/'updates.csv')
        skipped += validate(f, a, mode, stopped)
        if a is not None:
            jobs.append(a[a['tick']>=0])
        usage, = table(folder/'usage.csv')
        if usage['frames'] != len(f):
            raise ValueError('invalid run length')
        cpu.append(usage['cpu_ms']/len(f))
        rss.append(usage['peak_rss']/2**20)
        frames.append(f)
        passes.append(percentiles(f['frame_ms']))
    f = np.concatenate(frames)
    shift = np.abs(f['x']-f['at'])*100
    budget = 1000/HZ
    stats = dict(n=len(f), runs=passes, cpu_ms=float(np.mean(cpu)), rss_mib=float(max(rss)),
                 miss8=int(np.sum(f['complete_ms']>budget)), miss16=int(np.sum(f['complete_ms']>2*budget)),
                 work8=int(np.sum(f['frame_ms']>budget)), shift_cm=percentiles(shift),
                 mean_shift_cm=float(np.mean(shift)), skipped=int(skipped))
    for k in ('frame_ms', 'render_gpu_ms', 'submit_ms', 'upload_ms', 'complete_ms',
              'wake_ms', 'draw_ms', 'source_age_ms'):
        stats[k] = percentiles(f[k])
    if jobs:
        a = np.concatenate(jobs)
        stats['updates'] = len(a)
        for k in ('queue_ms', 'ready_ms', 'input_gpu_ms', 'input_ms', 'predict_ms', 'pack_ms'):
            stats[k] = percentiles(a[k])
        stats['input_per_frame_ms'] = float(a['input_gpu_ms'].sum()/len(f))
    if stopped:
        stats['brake_cm'] = percentiles(shift[f['tick']<300])
        stats['restart_cm'] = percentiles(shift[(f['tick']>=300) & (f['tick']<312)])
    return stats


def timings(path, restart=False):
    modes = (LEAD[-1], RESTART) if restart else BENCH+LEAD
    result = {}
    for i, mode in enumerate(modes):
        stop = restart or i>=len(BENCH)
        name = ('stop-' if stop else 'van-')+tag(mode)
        dirs = sorted(path.glob('??-'+name))
        if len(dirs)!=(2 if stop else 4):
            raise ValueError('incomplete passes for '+name)
        a = result[name] = summarize(dirs, mode, stop)
        print(name, *(round(x, 3) for x in (a['frame_ms'][0], a['complete_ms'][2], a['cpu_ms'],
                                            a['render_gpu_ms'][0], a.get('input_per_frame_ms', 0))),
              a['miss8'], a['miss16'], a['skipped'], a['shift_cm'])
    return result


def power(path):
    results = defaultdict(list)
    modes = CONTROL if path.name=='power' else LOW_RAYS
    for i, mode in enumerate(modes+modes[::-1]):
        folder = path/f'{i}-{tag(mode)}'
        f = table(folder/'frames.csv')
        if (f['tick']>=0).sum()!=7*TICKS:
            raise ValueError('incomplete power run')
        y = table(folder/'power.csv')
        if len(y)!=32 or not 14 < y['seconds'][-1] < 18 or np.min(np.diff(y['seconds']))<.2:
            raise ValueError('bad power window')
        # Same final 8 s as the room test. Power is an aggregate SoC estimate.
        m = {k: float(y[k][-16:].mean()*1000) for k in ('ane_power','cpu_power','gpu_power')}
        m['updates'] = 0
        if mode[0]!='base':
            updates = table(folder/'updates.csv')
            m['updates'] = int(np.sum(updates['tick']>=0))
        results[tag(mode)].append(m)
        print(tag(mode), round(m['ane_power'], 2), m['updates'])
    return dict(results)


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('task', choices=('bench', 'power', 'power32', 'restart'))
    args = parser.parse_args()
    path = args.root/args.task
    result = power(path) if args.task.startswith('power') else timings(path, args.task=='restart')
    with (path/'results.json').open('x') as f:
        json.dump(result, f, indent=2, allow_nan=False)
