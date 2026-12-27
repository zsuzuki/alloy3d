"""Native measurements on the same fully lit room with a moving slider, in forward/reverse order."""
import argparse
import csv
import json
from pathlib import Path

import numpy as np
from scipy.ndimage import gaussian_filter

from assess import DEVICES, NETWORKS, RAYS, TEST, field, metrics, regions, run

DISPLAY = ('base', 'keys', '64', 'direct', 'hybrid', '256', '512')


def rows(path):
    with path.open() as f:
        return list(csv.DictReader(f))


def quantiles(values):
    if not np.isfinite(values).all():
        raise ValueError('invalid timing')
    return [float(x) for x in np.percentile(values, [50, 95, 99, 100])]


def captures(root, res, parent):
    for room in TEST:
        for method in ('base', 'reference', 'direct', 'hybrid', '64', 'keys', '512'):
            run(root/'bin/play', root, res, room, method, parent/(room+'-'+method), '0', '1', debug=True)


def time_methods(root, res, parent, period, subset=None, paced=False):
    standalone = not period
    n = 500 if standalone else 480
    order = list(RAYS) + [model+'-'+dev for dev in DEVICES for model in NETWORKS] if standalone else list(DISPLAY)
    if subset:
        order = subset
    usage, observations, per_run = {}, {}, {}
    for index, method in enumerate(order+order[::-1]):
        dest = parent/(str(index)+'-'+method)
        if standalone:
            mode, dev = method.split('-') if '-' in method else (method, 'gpu')
            run(root/'bin/measure', root/'test/court202', root/'models', mode, dev, 'bench', str(n), dest)
            events = rows(dest/'times.csv')
            info, = rows(dest/'usage.csv')
            if int(info['measured']) != n:
                raise ValueError('wrong benchmark count')
            cpu = float(info['cpu_ms'])/n
            load = float(info['load_model_ms'])
            latency = 'update_ms'
            if [int(v['i']) for v in events] != list(range(-40, n)):
                raise ValueError('missing warmup or timings')
            events = events[40:]
        else:
            run(root/'bin/play', root, res, 'court202', method, dest, str(n), str(period),
                *(['--pace'] if paced else []))
            events = rows(dest/'frames.csv')
            cpu = float((dest/'cpu.txt').read_text())
            load = 0
            latency = 'complete_ms' if paced else 'frame_ms'
            if [int(v['index']) for v in events] != list(range(-48, n)):
                raise ValueError('missing warmup or frames')
            events = events[48:]
            if paced and (not all(float(v['complete_ms']) > 0 for v in events)
                          or any(a['shift']==b['shift'] for a, b in zip(events, events[1:]))):
                raise ValueError('missing presentation deadline or frozen door')
            if any(v['lamps'] != '2' or v['image'] or not int(v['draws']) for v in events):
                raise ValueError('wrong lighting or capture during measurement')
            if sum(float(v['update_ms'])>0 for v in events) != (0 if method=='base' else n//period):
                raise ValueError('wrong update count')
            if index == 0:
                control = [[v[k] for k in ('view', 'shift', 'draws', 'lamps')] for v in events]
            elif control != [[v[k] for k in ('view', 'shift', 'draws', 'lamps')] for v in events]:
                raise ValueError('unmatched frame comparison')
        if not 0 < cpu < 1000:
            raise ValueError('invalid CPU time')
        usage.setdefault(method, []).append(cpu)
        observations.setdefault(method, []).extend(events)
        per_run.setdefault(method, []).append(dict(cpu_ms=cpu, load_ms=load,
              elapsed=quantiles([float(row[latency]) for row in events])))
    summary = {}
    for method in order:
        data = observations[method]
        t = np.array([float(row[latency]) for row in data])
        if len(t) != 2*n or not np.all(t>0):
            raise ValueError('incomplete timing')
        result = summary[method] = dict(count=len(t), cpu_ms=float(np.mean(usage[method])),
                                       runs=per_run[method], over120=int((t>1000/120).sum()),
                                       over60=int((t>1000/60).sum()))
        for key in data[0]:
            if key.endswith('_ms'):
                values = [float(row[key]) for row in data if float(row[key])>0]
                result[key] = quantiles(values) if values else [0.]*4
        if period > 1:
            result['changed_frames'] = quantiles(t[np.arange(len(t))%period == 0])
        print(method, 'elapsed', result[latency], 'cpu', result['cpu_ms'], flush=True)
    with (parent/'results.json').open('x') as f:
        json.dump(summary, f, indent=2, allow_nan=False)


def control(root, res, parent):
    # Follow-up after the initial comparison. Match the hybrid's approximate
    # update budget with an untrained, separable spatial filter over 256 rays.
    parts = []
    for room in TEST:
        dest = parent/room
        run(root/'bin/measure', root/'test'/room, root/'models', 'blur', 'gpu', 'export', '1', dest, debug=True)
        run(root/'bin/play', root, res, room, 'blur', parent/(room+'-blur'), '0', '1', debug=True)
        states = json.loads((root/'test'/(room+'.json')).read_text())
        lit = [row['label']=='main' for row in states]
        y = field(dest/'field.f32', len(lit))
        raw = field(root/'outputs'/room/'256/field.f32', len(lit))
        np.testing.assert_allclose(y, gaussian_filter(raw, (0, 0, .8, .8, .8), mode='nearest'),
                                   atol=3e-6, rtol=1e-5)
        parts.append((y[lit], field(root/'refined'/(room+'.f32'), len(lit))[lit]))
    a, b = [np.concatenate(s) for s in zip(*parts)]
    masks = regions([-3.5, -8])
    quality = {m: metrics(a[:, :, roi], b[:, :, roi]) for m, roi in masks.items()}
    with (parent/'quality.json').open('x') as f:
        json.dump(quality, f, indent=2, allow_nan=False)
    time_methods(root, res, parent, 1, ['256', 'blur', 'hybrid'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('resources', type=Path)
    parser.add_argument('mode', choices=['captures', 'solo', 'every', 'occasional', 'control',
                                        'paced', 'paced30', 'paced10', 'backends'])
    args = parser.parse_args()
    folder = args.root/args.mode
    folder.mkdir()
    if args.mode == 'captures':
        captures(args.root, args.resources, folder)
    elif args.mode == 'control':
        control(args.root, args.resources, folder)
    elif args.mode == 'backends':
        time_methods(args.root, args.resources, folder, 1,
                     ['hybrid-cpu', 'hybrid-gpu', 'hybrid-ane'], paced=True)
    elif args.mode.startswith('paced'):
        time_methods(args.root, args.resources, folder, {'paced': 1, 'paced30': 4, 'paced10': 12}[args.mode],
                     ['base', 'keys', 'blur', 'hybrid'], paced=True)
    else:
        time_methods(args.root, args.resources, folder,
                     {'solo': 0, 'every': 1, 'occasional': 12}[args.mode])
