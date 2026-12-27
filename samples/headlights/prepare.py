"""Build the two moving headlamps and a local, ray-traceable copy of the west crossing."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
import sys

import numpy as np
from scipy.spatial.transform import Rotation

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from neon_gi.prepare import AVENUE, fixture
from room_gi.extract import Asset

ORIGIN = np.array([-30., 0., 7.5])
SCALE = .5
HZ = 120
SPEED = 10.
START = -9.
TICKS = 360
TRUCK = 'KT_AvenueTruck'
# Asset space, before the X translation of KT_AvenueTruck. In front of the domed glass.
LENSES = np.array([[-2.22, .801, 4.25+s*.595] for s in (-1, 1)])
PITCH = .095
AXIS = np.array([-np.cos(PITCH), -np.sin(PITCH), 0.])
INNER, OUTER, RADIUS, POWER = .27, .62, 22., 24000.
COLOR = np.array([1., .865, .68])


def lamps():
    ext = 'KHR_lights_punctual'
    nodes = [dict(name='Inspection card', mesh=0)]
    lights = []
    # glTF emits along local -Z.
    turn = Rotation.from_rotvec([0, np.pi/2, 0])*Rotation.from_rotvec([-PITCH, 0, 0])
    for i, p in enumerate(LENSES):
        name = f'Headlamp_{i}'
        nodes.append(dict(name=name, translation=p.tolist(), rotation=turn.as_quat().tolist(),
                          extensions={ext: dict(light=i)}))
        lights.append(dict(name=name, type='spot', color=COLOR.tolist(), intensity=POWER,
                           range=RADIUS, spot=dict(innerConeAngle=INNER, outerConeAngle=OUTER)))
    return fixture(nodes, lights)


def states(xs):
    # The second BVH is pre-positioned at START. All positions are in half metres per world metre.
    a = np.zeros((len(xs), 7, 4), '<f4')
    a[:, 0] = [0, 2, -5, -5]
    a[:, 0, 0] = (xs-START)*SCALE
    for j, p in enumerate(LENSES):
        a[:, 1+j*2, :3] = (p-ORIGIN)*SCALE
        a[:, 1+j*2, 0] += xs*SCALE
        a[:, 1+j*2, 3] = RADIUS*SCALE
        a[:, 2+j*2, :3] = COLOR*POWER*.001*SCALE**2
    a[:, 5] = [*AXIS, np.cos(OUTER)]
    a[:, 6, 0] = 1/(np.cos(INNER)-np.cos(OUTER))
    return a


def crossing():
    """Walk78.yield78 with a pedestrian at X=-30 until 2.5 s, then a clear crossing."""
    xs = [START]
    for i in range(479):
        gap = xs[-1]+30.-6.52
        speed = min(1., np.sqrt(max(0., gap/9.))) if i < 300 else 1.
        xs.append(xs[-1]-speed*SPEED/HZ)
    return np.array(xs)


def scene(resources, out):
    a = Asset(resources/'avenue78.glb')
    if sha256(a.buf).hexdigest() != AVENUE:
        raise ValueError('expected YanagiWalk 9304 avenue78.glb')
    seen = set()
    # Use both BVHs from the sliding-door experiment. Move the four wheels with the truck.
    for i, (lo, hi, name, m, r) in enumerate(a.parts):
        if name == TRUCK or name.startswith('KT_AvenueVanHub'):
            seen.add(name)
            delta, tag = START, TRUCK
        elif name.startswith('KT_AvenueBus'):
            delta, tag = 90., name
        else:
            continue
        m = m.copy()
        m[0, 3] += delta
        a.lo[i, 0] += delta
        a.hi[i, 0] += delta
        a.parts[i] = (a.lo[i], a.hi[i], tag, m, r)
    if seen != {TRUCK, *(f'KT_AvenueVanHub{i}' for i in range(4))}:
        raise ValueError('unexpected vehicle nodes')
    fixed, moving, atlas, images, total = a.geometry(
        ORIGIN, 1, TRUCK, np.array([-31, -1., -22]), np.array([24, 13., 22]))
    for lamp in LENSES:
        p = lamp-ORIGIN+[START, 0, 0]
        if np.linalg.norm(moving['p']-p, axis=1).min() > .08:
            raise ValueError('headlamp is detached from the lens')
    out.mkdir(parents=True)
    (out/'lamps.glb').write_bytes(lamps())
    with (out/'van.bin').open('xb') as f:
        f.write(struct.pack('<4s4I3f', b'RGI1', len(fixed), len(moving), len(atlas), total,
                            -5., -5., -16.))
        for mesh in (fixed, moving):
            mesh['p'] *= SCALE
            mesh.tofile(f)
        for data in (atlas, *images):
            data.tofile(f)
    xs = START-np.arange(TICKS)*SPEED/HZ
    states(xs).tofile(out/'van.states')
    (out/'stop.bin').symlink_to('van.bin')
    states(crossing()).tofile(out/'stop.states')
    (out/'check.bin').symlink_to('van.bin')
    states(xs[::30]).tofile(out/'check.states')
    info = dict(avenue=AVENUE, fixed=len(fixed)//3, moving=len(moving)//3, texels=total,
                origin=ORIGIN.tolist(), tick_rate=HZ, speed=SPEED, first=START, ticks=TICKS,
                lenses=LENSES.tolist(), axis=AXIS.tolist(), inner=INNER, outer=OUTER,
                power=POWER, color=COLOR.tolist(), radius=RADIUS)
    (out/'scene.json').write_text(json.dumps(info, indent=2))
    print(info)


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('resources', type=Path)
    cli.add_argument('out', type=Path)
    args = cli.parse_args()
    scene(args.resources, args.out/'scene')
