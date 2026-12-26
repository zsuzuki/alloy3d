"""Exercise shared morph data and an external geometry buffer in the A3M loader."""
import base64
import json
from pathlib import Path
import struct
import sys


def write(path, doc, binary=b''):
    meta = json.dumps(doc, separators=(',', ':')).encode()
    meta += b' ' * (-len(meta) % 4)
    binary += b'\0' * (-len(binary) % 4)
    chunk = struct.pack('<I4s', len(binary), b'BIN\0') + binary if binary else b''
    path.write_bytes(struct.pack('<4sIII4s', b'glTF', 2, 20+len(meta)+len(chunk), len(meta), b'JSON')
                     + meta + chunk)


folder = Path(sys.argv[1])
folder.mkdir(parents=True, exist_ok=True)
doc = json.loads(Path(__file__).with_name('rain_street.gltf').read_text())
buffer = doc['buffers'][0]
binary = base64.b64decode(buffer.pop('uri').split(',')[1])
# Reuse the same accessor in both a base attribute and a morph. Another
# attribute uses a different accessor sharing the morph's buffer view.
primitive = doc['meshes'][0]['primitives'][0]
primitive['targets'][1]['NORMAL'] = primitive['attributes']['NORMAL']
primitive['attributes']['_SHARED'] = len(doc['accessors'])
doc['accessors'].append(dict(doc['accessors'][primitive['targets'][0]['POSITION']]))
write(folder / 'shared-morph.glb', doc, binary)
buffer['uri'] = 'geometry.bin'
(folder / buffer['uri']).write_bytes(binary)
write(folder / 'external-buffer.glb', doc)

# A single triangle spans the full range, after an unused leading vertex.
# Truncating 65536 to zero collapses the triangle and changes exact bounds.
for count in (65536, 65537):
    positions = bytearray(12 * (count + 1))
    struct.pack_into('<6f', positions, 12, -1, -1, 0, 1, -1, 0)
    struct.pack_into('<3f', positions, count * 12, 0, 1, 0)
    binary = positions + struct.pack('<3I', 1, 2, count)
    doc = dict(asset=dict(version='2.0'), scene=0, scenes=[dict(nodes=[0])],
               nodes=[dict(mesh=0)], buffers=[dict(byteLength=len(binary))],
               bufferViews=[dict(buffer=0, byteLength=len(positions)),
                            dict(buffer=0, byteOffset=len(positions), byteLength=12)],
               accessors=[dict(bufferView=0, componentType=5126, count=count+1, type='VEC3',
                               min=[-1, -1, 0], max=[1, 1, 0]),
                          dict(bufferView=1, componentType=5125, count=3, type='SCALAR')],
               meshes=[dict(primitives=[dict(attributes=dict(POSITION=0), indices=1)])])
    write(folder / f'index-{count}.glb', doc, binary)
