"""Flatten the GRV2 quarter and the same mid-distance casters used by the sun pass."""
from hashlib import sha256
from io import BytesIO
from pathlib import Path
import json
import struct
import sys

import numpy as np
from PIL import Image


def geometry(root, out):
    if (root / 'trees.bin').read_bytes()[:4] != b'GRV2':
        raise ValueError('expected a GRV2 pack')
    vertices, images, metadata, hashes = [], [], [], {}
    pixels = 0
    for path in [root / 'quarter.glb', *(root / f'mid{i}.glb' for i in range(28))]:
        data = path.read_bytes()
        hashes[path.name] = sha256(data).hexdigest()
        magic, version, size, length, kind = struct.unpack_from('<4sIII4s', data)
        if (magic, version, size, kind) != (b'glTF', 2, len(data), b'JSON'):
            raise ValueError(path)
        doc = json.loads(data[20:20 + length])
        blob = memoryview(data)[28 + length:]
        if doc['scenes'][0]['nodes'] != list(range(len(doc['nodes']))):
            raise ValueError('expected a single flat scene')

        def array(index):
            acc = doc['accessors'][index]
            buf = doc['bufferViews'][acc['bufferView']]
            dtype = np.dtype({5123: '<u2', 5125: '<u4', 5126: '<f4'}[acc['componentType']])
            width = {'VEC2': 2, 'VEC3': 3, 'SCALAR': 1}[acc['type']]
            return np.ndarray((acc['count'], width), dtype, blob,
                              buf.get('byteOffset', 0) + acc.get('byteOffset', 0),
                              (buf.get('byteStride', width * dtype.itemsize), dtype.itemsize))

        base = len(images)
        for mat in doc['materials']:
            pbr = mat['pbrMetallicRoughness']
            tex = np.ones((1, 1, 4), np.float32)
            if 'baseColorTexture' in pbr:
                image = doc['images'][doc['textures'][pbr['baseColorTexture']['index']]['source']]
                if 'uri' in image:
                    src = root / image['uri']
                    if src.resolve().parent != root.resolve():
                        raise ValueError('expected a local texture')
                    raw = src.read_bytes()
                    hashes[src.name] = sha256(raw).hexdigest()
                else:
                    view = doc['bufferViews'][image['bufferView']]
                    start = view.get('byteOffset', 0)
                    raw = blob[start:start + view['byteLength']]
                tex = np.asarray(Image.open(BytesIO(raw)).convert('RGBA'), np.float32) / 255
                c = tex[..., :3]
                c[:] = np.where(c <= .04045, c / 12.92, ((c + .055) / 1.055) ** 2.4)
            tex *= pbr.get('baseColorFactor', [1, 1, 1, 1])
            tex[..., :3] *= 1 - pbr.get('metallicFactor', 1)
            tex[..., 3] = (tex[..., 3] >= mat.get('alphaCutoff', .5)
                           if mat.get('alphaMode') == 'MASK' else 1)
            h, w = tex.shape[:2]
            metadata.append((pixels, w, h, 0))
            images.append(tex.astype('<f2'))
            pixels += w * h
        for node in doc['nodes']:
            if set(node) - {'name', 'mesh', 'translation', 'extensions'}:
                raise ValueError('unexpected transform')
            for p in doc['meshes'][node['mesh']]['primitives']:
                if p.get('mode', 4) != 4:
                    raise ValueError('expected triangles')
                attr = p['attributes']
                xyz = array(attr['POSITION']) + np.array(node['translation'], np.float32)
                uv = array(attr['TEXCOORD_0'])
                v = np.empty((len(xyz), 6), '<f4')
                v[:, :3], v[:, 3:5] = xyz, uv
                v.view('<u4')[:, 5] = base + p['material']
                vertices.append(v[array(p['indices']).ravel()])
    count = sum(map(len, vertices))
    if count % 3:
        raise ValueError('incomplete triangle')
    with out.open('xb') as f:
        f.write(struct.pack('<4sIII', b'GI01', count, len(images), pixels))
        for v in vertices:
            v.tofile(f)
        np.asarray(metadata, '<u4').tofile(f)
        for im in images:
            im.tofile(f)
    for name in ('trees.bin', 'daylight.ibl'):
        hashes[name] = sha256((root / name).read_bytes()).hexdigest()
    out.with_suffix('.json').write_text(json.dumps(hashes, indent=2))
    print(count // 3, 'triangles,', pixels, 'material texels')


if __name__ == '__main__':
    geometry(*map(Path, sys.argv[1:]))
