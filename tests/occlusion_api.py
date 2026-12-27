"""Use the real renderer with small, self-contained AlloyModel-style fixtures."""
from hashlib import sha256
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory


def large_panel(path, alpha='OPAQUE', span=None):
    # Scale the shared unit quad via its node so extraction must use the model transform.
    data = path.read_bytes()
    end = 20 + struct.unpack_from('<I', data, 12)[0]
    model = json.loads(data[20:end])
    model['nodes'][0]['scale'] = [6, 6, 1]
    model['materials'][0]['alphaMode'] = alpha
    chunk = data[end:]
    if span:
        # Leave vertex zero unused. After rebasing, the shared corner is at
        # index 65535 or 65536. Truncating the latter collapses both triangles.
        points = bytearray(12 * (span + 1))
        original = data[end+8:end+8+48]
        for i, dst in enumerate((1, 2, span, 3)):
            points[12*dst:12*(dst+1)] = original[12*i:12*(i+1)]
        binary = points + struct.pack('<6I', 1, 2, span, 1, span, 3)
        primitive = model['meshes'][0]['primitives'][0]
        primitive.update(attributes={'POSITION': 0}, indices=1)
        model['accessors'] = [dict(model['accessors'][0], count=span+1),
                              dict(bufferView=1, componentType=5125, count=6, type='SCALAR')]
        model['bufferViews'] = [dict(buffer=0, byteLength=len(points)),
                                dict(buffer=0, byteOffset=len(points), byteLength=24)]
        model['buffers'][0]['byteLength'] = len(binary)
        chunk = struct.pack('<I4s', len(binary), b'BIN\0') + binary
    header = json.dumps(model).encode()
    header += b' ' * (-len(header) % 4)
    return (struct.pack('<4sIII4s', b'glTF', 2, 20 + len(header) + len(chunk),
                        len(header), b'JSON') + header + chunk)


def fixtures(root, materials):
    panel = materials/'single_sided.glb'
    glb = large_panel(panel)
    wall = b'-2 -2 0 2 -2 0 2 2 0 -2 2 0\n'
    records = {}
    (root/'separate').mkdir()
    for key in ('good', 'missing', 'stale', 'tampered', 'partial', 'outside', 'invalid',
                'unlisted', 'separate'):
        (root/(key+'.glb')).write_bytes(glb)
        if key == 'missing':
            continue
        data = {'partial': wall + b'1 2\n', 'outside': wall.replace(b'-2', b'-4'),
                'invalid': wall.replace(b'2 2 0', b'2 1 0', 1)}.get(key, wall)
        folder = root/'separate' if key == 'separate' else root
        (folder/(key+'.walls')).write_bytes(data)
        if key != 'unlisted':
            records[key] = dict(sha256=sha256(glb).hexdigest(), sidecar_sha256=sha256(data).hexdigest())
    records['stale']['sha256'] = '0' * 64
    records['tampered']['sidecar_sha256'] = '0' * 64
    (root/'limit.glb').write_bytes(large_panel(panel, span=65536))
    wide = large_panel(panel, span=65537)
    (root/'wide.glb').write_bytes(wide)
    (root/'authored_wide.glb').write_bytes(wide)
    (root/'authored_wide.walls').write_bytes(wall)
    records['authored_wide'] = dict(sha256=sha256(wide).hexdigest(),
                                    sidecar_sha256=sha256(wall).hexdigest())
    (root/'wide_mask.glb').write_bytes(large_panel(panel, 'MASK', span=65537))
    (root/'separate/inputs.json').write_text(json.dumps({'separate': records.pop('separate')}))
    (root/'inputs.json').write_text(json.dumps(records))
    for mode in ('MASK', 'BLEND'):
        (root/(mode+'.glb')).write_bytes(large_panel(panel, mode))
    (root/'animated.glb').write_bytes((materials/'animated_caster.glb').read_bytes())


if __name__ == '__main__':
    with TemporaryDirectory() as tmp:
        fixtures(Path(tmp), Path(sys.argv[2]))
        cache = Path(tmp)/'cache'
        env = dict(os.environ, ALLOY3D_MODEL_CACHE_DIR=str(cache),
                   ALLOY3D_MODEL_CACHE_MIN_GEOMETRY_BYTES='0', ALLOY3D_MODEL_CACHE_MAX_BYTES='1048576')
        result = subprocess.run([sys.argv[1], '--occlusion', tmp], env=env)
        if result.returncode == 0 and not any(cache.iterdir()):
            raise RuntimeError('expected a geometry cache entry')
        sys.exit(result.returncode)
