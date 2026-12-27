"""Optional surface check for the thin awning. Compare red-only bounce at a fixed camera."""
import argparse
import json
import os
from pathlib import Path
import subprocess

import numpy as np
from scipy.ndimage import map_coordinates

from demo import camera


def rays():
    # Crop the awning from a 160 x 90 ray grid, with the same perspective as the fixed capture.
    view = np.array(camera('awning', .5))
    forward = view[3:6]-view[:3]
    forward /= np.linalg.norm(forward)
    right = np.cross(forward, [0, 1, 0])
    right /= np.linalg.norm(right)
    up = np.cross(right, forward)
    y, x = np.mgrid[0:45, 69:80]
    screen = (x+.5-80)[:, :, None]*right + (45-y-.5)[:, :, None]*up
    d = forward + np.tan(view[6]/2)*screen/45
    data = np.zeros((*x.shape, 2, 4), '<f4')
    data[:, :, 0, :3] = (view[:3]+[12, 0, 9])*.5
    data[:, :, 1, :3] = d/np.linalg.norm(d, axis=-1, keepdims=True)
    return data


def probe(basis, xyz, n, bias):
    # Reproduce the RGB8 and signed moment lookup in simple3d.metal for the red circuit.
    coords = (xyz+bias*n-[-22, 0, -19])/[.625, .5, .625]-.5
    coords = coords[:, [2, 1, 0]].T

    def sample(slab, scale, lo, hi):
        field = np.clip(np.floor(slab*scale/.25+.5), lo, hi)/scale
        return np.stack([map_coordinates(field[..., k], coords, order=1) for k in range(3)], axis=1)

    rgb = sample(basis[0], 255, 0, 255)
    moment = sample(basis[1], 127, -128, 127)
    lum = rgb@[.2126, .7152, .0722]
    response = np.clip(1+2*(moment*n).sum(1)/np.maximum(lum, .008), 0, 3)
    return .25*rgb[:, 0]*response


def check(root, dest):
    dest.mkdir(parents=True)
    src = Path(__file__).resolve().parent
    cache = '-fmodules-cache-path='+str(root/'bin/modules')
    subprocess.run(['xcrun', '-sdk', 'macosx', 'metal', '-std=metal3.1', cache,
                    '-DALLOY3D_GI_MATCH_POINT_LIGHT', '-c', src/'surface.metal',
                    '-o', dest/'check.air'], check=True)
    subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', dest/'check.air', '-o',
                    dest/'field.metallib'], check=True)
    subprocess.run(['xcrun', 'clang++', '-O3', '-std=c++20', '-fobjc-arc', cache,
                    src/'surface.mm', '-framework', 'Foundation', '-framework', 'Metal',
                    '-o', dest/'surface'], check=True)
    rays().tofile(dest/'primary.f32')
    subprocess.run([dest/'surface', root/'scene/low', dest/'primary.f32', dest/'surface.f32'],
                   env=dict(os.environ, MTL_DEBUG_LAYER='1'), check=True)
    data = np.fromfile(dest/'surface.f32', '<f4').reshape(-1, 2, 4)
    # Downward-facing light stripes only, excluding dark trim and sky.
    subset = data[(data[:, 1, 1] < -.1) & (data[:, 1, 3] > .12)]
    if len(subset) < 200:
        raise ValueError('unexpected geometry in the awning test')
    xyz, normal = subset[:, 0, :3]*2+[-12, 0, -9], subset[:, 1, :3]
    surface = subset[:, 0, 3]
    field = np.fromfile(root/'basis/reference.f16', '<f2').reshape(2, 2, 32, 23, 32, 4)[0].astype('f')
    result = dict(count=len(subset), surface=float(np.median(surface)))
    for b in (.30, .60):
        values = probe(field, xyz, normal, b)
        result[str(b)] = dict(median=float(np.median(values)), mae=float(np.abs(surface-values).mean()))
    if not result['0.6']['mae'] < result['0.3']['mae']*.25:
        raise ValueError('excessive light leaking through awning')
    print(result)
    (dest/'check.json').write_text(json.dumps(result, indent=2))


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('root', type=Path)
    ap.add_argument('destination', type=Path)
    args = ap.parse_args()
    check(args.root, args.destination)
