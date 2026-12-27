"""Convert the trained, shared decoder to Core ML. The probe features are a second runtime input."""
from pathlib import Path
import sys

import coremltools as ct
from coremltools.converters.mil.mil import Builder as mb, types
import numpy as np


def export(root):
    weights = np.load(root / 'weights.npz')

    def conv(x, prefix, name):
        w = weights[prefix + '.weight'].astype('f2')[:, :, None, None]
        b = weights.get(prefix + '.bias')
        return mb.conv(x=x, weight=w, bias=None if b is None else b.astype('f2'), name=name)

    # Pack pairs of 48-wide probe rows into a single 96-wide row. All spatial
    # operations are 1x1, so this does not introduce connections between slices.
    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 32, 576, 96), dtype=types.fp16),
                             mb.TensorSpec(shape=(1, 16, 1, 1), dtype=types.fp16)],
                opset_version=ct.target.macOS15)
    def program(features, phase):
        t = mb.silu(x=conv(phase, 'time.0', 'time_hidden'))
        gates = conv(t, 'time.2', 'time_gates')
        z = conv(features, 'spatial', 'spatial_features')
        return conv(mb.mul(x=z, y=gates), 'out', 'lighting')

    dest = root / 'Outfitter.mlpackage'
    if dest.exists():
        raise FileExistsError(dest)
    model = ct.convert(program, convert_to='mlprogram', minimum_deployment_target=ct.target.macOS15,
                       skip_model_load=True)
    model.save(str(dest))
    print(model.get_spec().description)


if __name__ == '__main__':
    export(Path(sys.argv[1]))
