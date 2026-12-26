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
