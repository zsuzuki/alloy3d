"""Compare plans, the actual execution path, prediction latency, and held-out precision."""
import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import xml.etree.ElementTree as ET

import numpy as np

DEVICES = ('cpu', 'gpu', 'ane', 'auto')
MODES = ('keys', 'dense', *DEVICES)
N = 48 * 24 * 48


def plans(root):
    import coremltools as ct
    from coremltools.models.compute_plan import MLComputePlan

    def name(device):
        return type(device).__name__.removeprefix('ML').removesuffix('ComputeDevice')

    result = {'available': [name(d) for d in ct.models.MLModel.get_available_compute_devices()]}
    for tag, unit in zip(DEVICES, ('CPU_ONLY', 'CPU_AND_GPU', 'CPU_AND_NE', 'ALL'), strict=True):
        plan = MLComputePlan.load_from_path(str(root / 'net/Outfitter.mlmodelc'),
                                            compute_units=ct.ComputeUnit[unit])
        rows = []
        for op in plan.model_structure.program.functions['main'].block.operations:
            if op.operator_name == 'const':
                continue
            use = plan.get_compute_device_usage_for_mlprogram_operation(op)
            cost = plan.get_estimated_cost_for_mlprogram_operation(op)
            rows.append(dict(name=op.outputs[0].name, op=op.operator_name,
                             preferred=name(use.preferred_compute_device) if use else None,
                             weight=cost.weight if cost else None))
        result[tag] = rows
        print(tag, [r['preferred'] for r in rows], flush=True)
    return result


def stacks(path):
    # Time Profiler samples are neither durations nor one-to-one request counts.
    tree = ET.parse(path)
    ids = {e.get('id'): e for e in tree.iter() if e.get('id')}

    def resolve(v):
        return ids[v.get('ref')] if v.get('ref') else v

    groups = dict(samples=0, prediction=0, ane_request=0, ane_completion=0)
    for sample in tree.iter('row'):
        trace = sample.find('tagged-backtrace')
        if trace is None:
            continue
        names = [resolve(frame).get('name', '') for frame in resolve(trace).iter('frame')]
        groups['samples'] += 1
        if any('predictionFromFeatures' in s for s in names):
            groups['prediction'] += 1
        if any('EvaluateANERequest' in s or 'ANE_ProgramSendRequest' in s or
               'doEvaluateDirectWithModel' in s for s in names):
            groups['ane_request'] += 1
        if any('syncFrameDone' in s and 'ANE' in s for s in names):
            groups['ane_completion'] += 1
    return groups


def quantiles(a):
    return [round(float(x), 6) for x in np.percentile(a, [50, 95, 99, 100])]


def measure(root, out):
    out.mkdir()
    modes = list(MODES)
    exe = root / 'bin/measure'
    data = {}
    usage = {}
    for i, tag in enumerate(modes + modes[::-1]):
        path = out / f'{i}-{tag}'
        subprocess.run([exe, root, tag, 'bench', path], check=True,
                       env=dict(os.environ, MTL_DEBUG_LAYER='0'))
        with (path / 'times.csv').open() as f:
            rows = list(csv.DictReader(f))
        if len(rows) != 540 or [int(row['index']) for row in rows] != list(range(540)):
            raise ValueError('missing time samples')
        with (path / 'usage.csv').open() as f:
            row, = csv.DictReader(f)
        if int(row['count']) != 500 or not float(row['cpu_ms']) > 0:
            raise ValueError('invalid CPU time')
        usage.setdefault(tag, []).append(float(row['cpu_ms']) / 500)
        data.setdefault(tag, []).extend([[float(r['predict_ms']), float(r['pack_ms'])] for r in rows[40:]])
    result = {}
    for tag in modes:
        x = np.array(data[tag])
        if not np.isfinite(x).all() or (x.sum(1) <= 0).any():
            raise ValueError('invalid times')
        result[tag] = dict(predict=quantiles(x[:, 0]), pack=quantiles(x[:, 1]), total=quantiles(x.sum(1)))
        result[tag]['process_cpu_mean'] = float(np.mean(usage[tag]))
        result[tag]['process_cpu_runs'] = usage[tag]
        print(tag, result[tag])
    return result


def accuracy(root, out):
    out.mkdir()
    result = {}
    ref = np.fromfile(root / 'reference.bin', 'u1').reshape(129, 2, N, 4)
    raw = np.memmap(root / 'reference.f32', '<f4', 'r', shape=(129, N, 6))
    if np.any(ref[..., 3]) or not np.isfinite(raw).all() or not 0 < raw.max() < .5:
        raise ValueError('bad reference')
    for tag in MODES:
        path = out / tag
        subprocess.run([root / 'bin/measure', root, tag, 'export', path], check=True)
        v = np.fromfile(path / 'packed.bin', 'u1').reshape(ref.shape)
        if np.any(v[..., 3]) or np.array_equal(v[0], v[64]):
            raise ValueError('bad field')
        # Identical encoding at runtime. Odd frames are never keys or training inputs.
        diff = v[1::2, :, :, :3].astype('f') - ref[1::2, :, :, :3]
        row = dict(energy_rmse=float(np.sqrt(np.mean(diff[:, 0]**2)) / 510),
                   moment_rmse=float(np.sqrt(np.mean(diff[:, 1]**2)) / 254))
        if tag in DEVICES:
            a = np.fromfile(path / 'raw.f16', '<f2').reshape(129, 6, N).transpose(0, 2, 1)
            if not np.isfinite(a).all():
                raise ValueError('non-finite prediction')
            if tag == 'cpu':
                cpu = a
            row['vs_cpu_rmse'] = float(np.sqrt(np.mean((a.astype('f') - cpu)**2)))
            if row['vs_cpu_rmse'] > .0002:
                raise ValueError('bad device parity')
            error = a[1::2] - raw[1::2]
        else:
            stride = 16 if tag == 'keys' else 2
            if not np.array_equal(v[::stride], ref[::stride]):
                raise ValueError('key frame changed')
            t = np.arange(1, 129, 2)
            left = t // stride * stride
            w = (t - left).astype('f')[:, None, None] / stride
            error = raw[left] * (1 - w) + raw[left+stride] * w - raw[t]
        row['float_rmse'] = float(np.sqrt(np.mean(error**2)))
        result[tag] = row
        print(tag, row, flush=True)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('action', choices=('plan', 'times', 'accuracy', 'stacks'))
    parser.add_argument('output', type=Path)
    a = parser.parse_args()
    if a.action == 'stacks':
        print(stacks(a.output))
        return
    if a.action == 'plan':
        result = plans(a.root)
    else:
        result = (measure if a.action == 'times' else accuracy)(a.root, a.output)
    with a.output.with_name(a.output.name + '.json').open('x') as f:
        json.dump(result, f, indent=2)


if __name__ == '__main__':
    main()
