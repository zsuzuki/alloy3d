"""Assemble two circuit responses from precomputed room_gi fields, in GPU texture order."""
import argparse
import json
from pathlib import Path

import numpy as np

from prepare import CIRCUITS


def join(low, high):
    # Axes are light, component, Y, Z, X. Both tiles sample the same y=5.75 m plane.
    if low.shape != (2, 6, 12, 32, 32) or low.shape != high.shape:
        raise ValueError('unexpected probe layout')
    return np.concatenate((low[:, :, :11], .5*(low[:, :, 11:]+high[:, :, :1]),
                           high[:, :, 1:]), axis=2)


def read(root, method):
    def tile(name):
        path = (root/('pred-'+name)/'field.f32' if method == 'hybrid'
                else root/method/(name+'.f32'))
        data = np.fromfile(path, '<f4').reshape(2, 6, 12, 32, 32)
        if not np.isfinite(data).all() or (data[:, :3] < 0).any():
            raise ValueError(f'invalid field {path}')
        return data
    return join(tile('low'), tile('high'))


def basis(field):
    # Fade the outer cells to zero to avoid a seam on the continuing pavement.
    # Keep the lowest layer at full strength. Texels are cell-centred, X fastest.
    y, z, x = np.indices(field.shape[2:])
    edge = np.minimum.reduce((x, 31-x, 22-y, z, 31-z))
    padded = np.zeros((2, 2, 4, 23, 32, 32), '<f2')
    padded[:, :, :3] = (field*np.minimum(1, edge*.5)).reshape(2, 2, 3, 23, 32, 32)
    return padded.transpose(0, 1, 4, 3, 5, 2).copy()


def tint(white):
    """For each circuit multiply white-light transport by the common light colour."""
    result = white.copy()
    weights = np.array([.2126, .7152, .0722], 'f')
    for field, (_, color, _) in zip(result, CIRCUITS, strict=True):
        before = np.einsum('i,iyzx->yzx', weights, field[:3])
        field[:3] *= np.array(color, 'f')[:, None, None, None]
        after = np.einsum('i,iyzx->yzx', weights, field[:3])
        # The three directional components are for luminance, not per colour.
        # Rescale their magnitude, keeping the direction predicted under white light.
        field[3:] *= after/np.maximum(before, 1e-7)
    return result


def error(field, target):
    delta = np.abs(field[:, :3] - target[:, :3])
    norm = np.abs(target[:, :3]).sum()
    return dict(relative_l1=float(delta.sum()/norm),
                rgb_mean=field[:, :3].mean((2, 3, 4)).tolist())


def assemble(root, with_model):
    reference = read(root, 'reference')
    fields = dict(reference=reference)
    if with_model:
        fields['hybrid'] = read(root, 'hybrid')
        fields['tinted'] = tint(read(root/'white', 'hybrid'))
    if (root/'replica').exists():
        fields['replica'] = read(root, 'replica')
    report = {}
    dest = root/'basis'
    dest.mkdir()
    for key, field in fields.items():
        report[key] = error(field, reference)
        if key != 'replica':
            basis(field).tofile(dest/(key+'.f16'))
    print(json.dumps(report, indent=2))
    (dest/'fields.json').write_text(json.dumps(report, indent=2))


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('out', type=Path)
    ap.add_argument('--model', action='store_true')
    args = ap.parse_args()
    assemble(args.out, args.model)
