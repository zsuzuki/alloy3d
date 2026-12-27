"""Convert the frozen weights to a single FP16 Core ML program with six independent slabs."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import subprocess

import coremltools as ct
from coremltools.converters.mil.mil import Builder as mb, types
from coremltools.models.compute_plan import MLComputePlan
import numpy as np


def convert(folder):
    meta = json.loads((folder/'training.json').read_text())
    path = folder/'weights.npz'
    if sha256(path.read_bytes()).hexdigest() != meta['weights_sha256'] or meta['block'] != 2:
        raise ValueError('weights or block mismatch')
    weights = np.load(path)
    shape = (6, 4*meta['channels'], 32, 32)

    @mb.program(input_specs=[mb.TensorSpec(shape=shape, dtype=types.fp16)],
                opset_version=ct.target.macOS15)
    def program(samples):
        x = samples
        for i in range(6):
            name = 'layers.'+str(i*2)
            x = mb.conv(x=x, weight=weights[name+'.weight'].astype('<f2'),
                        bias=weights[name+'.bias'].astype('<f2'), pad_type='same',
                        name='lighting' if i == 5 else 'conv'+str(i))
            if i != 5:
                x = mb.silu(x=x, name='act'+str(i))
        return x

    dest = folder/'Room.mlpackage'
    if dest.exists() or (folder/'Room.mlmodelc').exists():
        raise FileExistsError(dest)
    model = ct.convert(program, convert_to='mlprogram', minimum_deployment_target=ct.target.macOS15,
                       skip_model_load=True)
    model.save(str(dest))
    subprocess.run(['xcrun', 'coremlcompiler', 'compile', str(dest), str(folder)], check=True)


def plans(folder):
    def name(device):
        return type(device).__name__.removeprefix('ML').removesuffix('ComputeDevice')

    data = {'available': [name(d) for d in ct.models.MLModel.get_available_compute_devices()]}
    for tag, units in [('cpu', 'CPU_ONLY'), ('gpu', 'CPU_AND_GPU'), ('ane', 'CPU_AND_NE'), ('auto', 'ALL')]:
        plan = MLComputePlan.load_from_path(str(folder/'Room.mlmodelc'), compute_units=ct.ComputeUnit[units])
        data[tag] = []
        for op in plan.model_structure.program.functions['main'].block.operations:
            if op.operator_name == 'const':
                continue
            device = plan.get_compute_device_usage_for_mlprogram_operation(op)
            cost = plan.get_estimated_cost_for_mlprogram_operation(op)
            data[tag].append(dict(op=op.operator_name,
                                  preferred=name(device.preferred_compute_device) if device else None,
                                  weight=cost.weight if cost else None))
        print(folder.name, tag, [op['preferred'] for op in data[tag]], flush=True)
    with (folder/'plan.json').open('x') as f:
        json.dump(data, f, indent=2)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('model', type=Path, nargs='+')
    parser.add_argument('--plan-only', action='store_true')
    args = parser.parse_args()
    for folder in args.model:
        if not args.plan_only:
            convert(folder)
        plans(folder)
