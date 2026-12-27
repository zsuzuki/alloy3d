"""Build two overlapping ray-tracing volumes and a light-only companion to avenue78.glb."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from room_gi.extract import Asset

# The custom shader addresses just four pieces of the shared lettering atlas by world position.
AVENUE = '0c8a74b2ca4e4131e5dbefedbc3ae78d0829f8240fb579dab428c75ca3991be7'
ORIGIN = np.array([-12., 0., -9.])
SCALE = .5
LAYERS = {'low': 0., 'high': 5.5}
# Two artist-placed proxies per circuit, just in front of the fascia and under the hanging sign.
CIRCUITS = (
    ('Yanagi', (1., .034, .012), (([-15., 3.38, -11.43], 8.4, 6700),
                                  ([-13.12, 5.15, -9.65], 10.8, 13900))),
    ('Shiomi', (.009, .69, 1.), (([-6., 3.32, -11.30], 8.4, 5600),
                                 ([-10.88, 5.15, -9.65], 10.8, 11400))),
)


def light_model(asset):
    # Alloy3D loads a model with at least one mesh. A white test panel makes the fixture
    # independently inspectable. Only submitModelLights is used for this GLB in the street.
    ext = 'KHR_lights_punctual'
    nodes = [dict(name='Inspection card', mesh=0)]
    lights = []
    for name, color, lamps in CIRCUITS:
        for i, (pos, radius, power) in enumerate(lamps):
            label = f'{name}_{i}'
            nodes.append(dict(name=label, translation=pos, extensions={ext: dict(light=len(lights))}))
            lights.append(dict(name=label, type='point', color=color, intensity=power, range=radius))
    # A streetlight winning one of the four nearest-point shadow slots when a neon turns
    # off causes unrelated shadow pops. Keep the street fixtures as broad downlights.
    for idx, (pos, lamp) in sorted(asset.lights.items()):
        if lamp['type'] != 'point':
            raise ValueError('unexpected avenue light type')
        nodes.append(dict(name=f'Street_{idx}', translation=pos.tolist(),
                          rotation=[-2**-.5, 0, 0, 2**-.5], extensions={ext: dict(light=len(lights))}))
        lights.append(dict(lamp, type='spot', spot=dict(innerConeAngle=1.18, outerConeAngle=1.56),
                           intensity=lamp['intensity']*.72))
    return fixture(nodes, lights)


def fixture(nodes, lights):
    """Write a light rig with one inspection card. The card is never submitted to the street."""
    ext = 'KHR_lights_punctual'
    xyz = np.array([[-18, 0, -12.5], [-4, 0, -12.5], [-4, 7, -12.5], [-18, 7, -12.5]], '<f4')
    data = xyz.tobytes() + struct.pack('<12f6H', *([0, 0, 1]*4), 0, 1, 2, 2, 3, 0)
    doc = dict(asset=dict(version='2.0'), scene=0, scenes=[dict(nodes=list(range(len(nodes))))],
               nodes=nodes, extensionsUsed=[ext], extensions={ext: dict(lights=lights)},
               buffers=[dict(byteLength=len(data))],
               bufferViews=[dict(buffer=0, byteLength=96),
                            dict(buffer=0, byteOffset=96, byteLength=12)],
               accessors=[dict(bufferView=0, componentType=5126, count=4, type='VEC3',
                               min=xyz.min(0).tolist(), max=xyz.max(0).tolist()),
                          dict(bufferView=0, byteOffset=48, componentType=5126, count=4, type='VEC3'),
                          dict(bufferView=1, componentType=5123, count=6, type='SCALAR')],
               materials=[dict(pbrMetallicRoughness=dict(metallicFactor=0, roughnessFactor=1))],
               meshes=[dict(primitives=[dict(attributes=dict(POSITION=0, NORMAL=1),
                                             indices=2, material=0)])])
    header = json.dumps(doc, separators=(',', ':')).encode()
    header += b' ' * (-len(header) % 4)
    return (struct.pack('<4sIII4s', b'glTF', 2, 28+len(header)+len(data), len(header), b'JSON')
            + header + struct.pack('<I4s', len(data), b'BIN\0') + data)


def frames(y, white=False):
    # Each source is evaluated independently. A zero slider offset keeps both BVHs fixed.
    states = np.zeros((len(CIRCUITS), 7, 4), '<f4')
    for state, (_, color, lamps) in zip(states, CIRCUITS):
        state[0] = [0, len(lamps), -5, -5]
        for i, (position, radius, power) in enumerate(lamps):
            state[1+2*i] = [*((position-ORIGIN-[0, y, 0])*SCALE), radius*SCALE]
            # Inverse-square falloff in the room kernel is in scaled coordinates.
            rgb = np.ones(3) if white else np.array(color)
            state[2+2*i, :3] = rgb*power*.001*SCALE**2
    return states


def prepare(resources, root):
    scene = root/'scene'
    a = Asset(resources/'avenue78.glb')
    if sha256(a.buf).hexdigest() != AVENUE:
        raise ValueError('expected YanagiWalk 9304 avenue78.glb; check sign and light positions')
    # Keep a margin beyond the light radii for ray occluders. The room kernel has two
    # acceleration structures. Here the second holds a fixed building, not a moving door.
    other, building, atlas, images, total = a.geometry(
        ORIGIN, 1, 'KT_AvenueHouse7', np.array([-14, -1, -14]), np.array([14, 15, 14]))
    scene.mkdir(parents=True)
    (root/'white').mkdir()
    (scene/'neon.glb').write_bytes(light_model(a))
    print('triangles', (len(other)+len(building))//3, 'texels', total, flush=True)
    for name, y in LAYERS.items():
        with (scene/(name+'.bin')).open('xb') as f:
            f.write(struct.pack('<4s4I3f', b'RGI1', len(other), len(building), len(atlas), total,
                                -5., -5., 1.))
            for mesh in (other, building):
                scaled = mesh.copy()
                scaled['p'] = (mesh['p'] - [0, y, 0])*SCALE
                scaled.tofile(f)
            for data in (atlas, *images):
                data.tofile(f)
        frames(y).tofile(scene/(name+'.states'))
        (root/'white'/(name+'.bin')).symlink_to(Path('../scene')/(name+'.bin'))
        frames(y, white=True).tofile(root/'white'/(name+'.states'))


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('resources', type=Path)
    ap.add_argument('out', type=Path)
    args = ap.parse_args()
    prepare(args.resources, args.out)
