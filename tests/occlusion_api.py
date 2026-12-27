"""Use the real renderer with small, self-contained AlloyModel-style fixtures."""
from hashlib import sha256
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory


def large_panel(path, alpha='OPAQUE'):
    # Scale the shared unit quad via its node so extraction must use the model transform.
    data = path.read_bytes()
    end = 20 + struct.unpack_from('<I', data, 12)[0]
    model = json.loads(data[20:end])
    model['nodes'][0]['scale'] = [6, 6, 1]
    model['materials'][0]['alphaMode'] = alpha
    header = json.dumps(model).encode()
    header += b' ' * (-len(header) % 4)
    return (struct.pack('<4sIII4s', b'glTF', 2, 20 + len(header) + len(data) - end,
                        len(header), b'JSON') + header + data[end:])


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
