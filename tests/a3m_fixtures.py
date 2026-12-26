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

# Repeated triangle corners must not merge across normal, UV, color or tangent
# seams. A second primitive uses the same base attributes with a morph target.
corners = [(-1, -1, 0), (1, -1, 0), (0, 1, 0)]
attrs = {
    'POSITION': corners * 5,
    'NORMAL': [(0, 0, 1)] * 15,
    'TEXCOORD_0': [(0, 0)] * 15,
    'COLOR_0': [(1, 1, 1, 1)] * 15,
    'TANGENT': [(1, 0, 0, 1)] * 15,
}
attrs['NORMAL'][3] = (0, 1, 0)
attrs['TEXCOORD_0'][6] = (0, 1)
attrs['COLOR_0'][9] = (1, 0, 0, 1)
attrs['TANGENT'][12] = (1, 0, 0, -1)
views, accessors, binary = [], [], bytearray()
for name, values in attrs.items():
    width = len(values[0])
    views.append(dict(buffer=0, byteOffset=len(binary), byteLength=4*width*len(values)))
    accessors.append(dict(bufferView=len(views)-1, componentType=5126,
                          count=len(values), type=f'VEC{width}'))
    for value in values:
        binary.extend(struct.pack(f'<{width}f', *value))
accessors[0].update(min=[-1, -1, 0], max=[1, 1, 0])
base = dict(attributes={name: i for i, name in enumerate(attrs)})
doc = dict(asset=dict(version='2.0'), scene=0, scenes=[dict(nodes=[0, 1])],
           nodes=[dict(mesh=0), dict(mesh=1)], buffers=[dict(byteLength=len(binary))],
           bufferViews=views, accessors=accessors,
           meshes=[dict(primitives=[base]), dict(primitives=[dict(base, targets=[dict(POSITION=0)])])])
write(folder / 'repeated.glb', doc, binary)

# The same index stream must be reordered only for the static opaque primitive.
side = 64  # Two rows cannot fit even in the 64-entry estimate.
positions = b''.join(struct.pack('<3f', x / side, y / side, 0)
                     for y in range(side) for x in range(side))
faces = []
for y in range(side - 1):
    for x in range(side - 1):
        i = y * side + x
        faces.extend([(i, i+1, i+side), (i+side, i+1, i+side+1)])
# Include an isolated component, repeated face and a degenerate triangle.
end = side**2
positions += struct.pack('<9f', -1, -1, 0, 0, -1, 0, -1, 0, 0)
faces.extend([(end, end+1, end+2), faces[0], (1, 1, 2)])
indices = b''.join(struct.pack('<3H', *face) for face in faces)
binary = positions + indices
base = dict(attributes=dict(POSITION=0), indices=1)
doc = dict(asset=dict(version='2.0'), scene=0, scenes=[dict(nodes=[0, 1])],
           nodes=[dict(mesh=0), dict(mesh=1)], buffers=[dict(byteLength=len(binary))],
           bufferViews=[dict(buffer=0, byteLength=len(positions)),
                        dict(buffer=0, byteOffset=len(positions), byteLength=len(indices))],
           accessors=[dict(bufferView=0, componentType=5126, count=end+3, type='VEC3',
                           min=[-1, -1, 0], max=[1, 1, 0]),
                      dict(bufferView=1, componentType=5123, count=3*len(faces), type='SCALAR')],
           materials=[dict(alphaMode=mode) for mode in ('OPAQUE', 'MASK', 'BLEND')],
           meshes=[dict(primitives=[dict(base, material=i) for i in range(3)]),
                   dict(primitives=[dict(base, targets=[dict(POSITION=0)])])])
write(folder / 'order.glb', doc, binary)
