"""Compare the moving cab against actual surface rays, independently of the probe grid."""
import argparse
import json
import os
from pathlib import Path
import subprocess as sp

import numpy as np
from scipy.ndimage import map_coordinates

from prepare import LENSES, ORIGIN, SCALE, TICKS
from quality import GAIN, Y, l1
from run import AUDIT, tag


def primary(xs):
    # A 5 cm lattice immediately in front of the cab, looking east (+X) into it.
    z, y = np.meshgrid(np.arange(32)*.05+3.475, np.arange(32)*.05+.375)
    data = np.zeros((len(xs), z.size, 2, 4), '<f4')
    data[:, :, 0, 0] = xs[:, None]-2.35
    data[:, :, 0, 1] = y.ravel()
    data[:, :, 0, 2] = z.ravel()
    data[:, :, 0, :3] = (data[:, :, 0, :3]-ORIGIN)*SCALE
    data[:, :, 1, 0] = 1
    return data


def interpolate(grid, xyz, normal):
    # The same signed moment, clamped first-order cosine response and normal bias as
    # the street renderer. No bloom, fog, glass, direct light or postprocessing.
    q = (xyz+.33*normal-[-40., 0., -2.5])/[.625, .5, .625]
    inside = ((q>=0)&(q<=[32, 12, 32])).all(-1)
    t = np.broadcast_to(np.arange(len(q))[:, None], q.shape[:2])
    coords = np.stack((t, q[..., 2]-.5, q[..., 1]-.5, q[..., 0]-.5))
    def sample(slab):
        return np.stack([map_coordinates(grid[:, slab, ..., c], coords, order=1,
                                         mode='nearest', output=np.float32) for c in range(3)], -1)
    rgb = sample(0)/255
    m = (sample(1)-128)/127
    response = np.clip(1+2*(normal*m).sum(-1)/np.maximum(rgb@Y, .008), 0, 3)
    return rgb[..., 0]*response*GAIN*inside


def compare(root, data, xs):
    # Keep the same surface locations at all ticks. Exclude glass holes, metallic
    # trim and the two self-luminous lenses. Compare diffuse red weighted by albedo.
    xyz, normal = data[:, :, 0, :3]/SCALE+ORIGIN, data[:, :, 1, :3]
    local = xyz.copy()
    local[..., 0] -= xs[:, None]
    color = data[:, :, 1, 3]
    pick = (normal[..., 0]<-.75)&(local[..., 0]<-2.)&(local[..., 0]>-2.22)&(color>.02)
    for lens in LENSES:
        pick &= np.linalg.norm(local[..., 1:]-lens[1:], axis=-1)>.13
    pick = np.all(pick, axis=0)
    if pick.sum()<20:
        raise ValueError('missing front surfaces')
    red = color[:, pick]
    target = data[:, pick, 0, 3]*red
    pulse = target.mean(1)
    if not (np.isfinite(target).all() and pulse.max()>0):
        raise ValueError('no visible bounce')
    def stats(x):
        p = x.mean(1)
        return dict(peak=int(p.argmax()), ratio=float(p.max()/pulse.max()),
                    error=l1(x, target), energy=float(p.sum()/pulse.sum()),
                    curve=p.astype('d').round(9).tolist())
    summary = dict(count=int(pick.sum()), surface=stats(target))
    for key in ['reference', *[tag(m) for m in AUDIT]]:
        src = root/'reference' if key=='reference' else root/'audit'/('van-'+key)
        grid = np.memmap(src/'grid.bin', 'u1', 'r', shape=(TICKS, 2, 32, 12, 32, 4))
        v = interpolate(grid, xyz[:, pick], normal[:, pick])*red
        summary[key] = stats(v)
    return summary


def check(root):
    dest = root/'cab'
    dest.mkdir()
    src = Path(__file__).resolve().parent
    cache = '-fmodules-cache-path='+str(root/'bin/modules')
    sp.run(['xcrun', '-sdk', 'macosx', 'metal', '-std=metal3.1', cache,
            '-DALLOY3D_GI_MATCH_POINT_LIGHT', '-DALLOY3D_GI_SPOT_PAIR', '-c',
            src/'../neon_gi/surface.metal', '-o', dest/'cab.air'], check=True)
    sp.run(['xcrun', '-sdk', 'macosx', 'metallib', dest/'cab.air', '-o',
            dest/'field.metallib'], check=True)
    sp.run(['xcrun', 'clang++', '-std=c++20', '-fobjc-arc', '-Wall', '-Wextra', '-O3', cache,
            '-I'+str(src/'../room_gi'), src/'cab.mm', '-framework', 'Metal',
            '-framework', 'Foundation', '-o', dest/'cab'], check=True)
    states = np.fromfile(root/'scene/van.states', '<f4').reshape(TICKS, 7, 4)
    xs = states[:, 0, 0]/SCALE-9.
    primary(xs).tofile(dest/'primary.f32')
    sp.run([dest/'cab', root/'scene/van', dest/'primary.f32', dest/'samples.f32'],
           env=dict(os.environ, MTL_DEBUG_LAYER='1'), check=True)
    data = np.fromfile(dest/'samples.f32', '<f4').reshape(TICKS, -1, 2, 4)
    result = compare(root, data, xs)
    print('surfaces', result['count'])
    for key, values in result.items():
        if key!='count':
            print(key, values['peak'], round(values['ratio'], 4), round(values['error'], 4))
    with (dest/'check.json').open('x') as f:
        json.dump(result, f, indent=2, allow_nan=False)


if __name__=='__main__':
    arg = argparse.ArgumentParser(description=__doc__)
    arg.add_argument('root', type=Path)
    check(arg.parse_args().root)
