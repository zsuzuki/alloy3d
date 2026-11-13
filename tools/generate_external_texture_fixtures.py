"""Derive loader regression fixtures from existing Alloy tests; no game artwork."""
import copy
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import zlib


def read_glb(path):
    raw = path.read_bytes()
    count = struct.unpack_from('<I', raw, 12)[0]
    doc = json.loads(raw[20:20 + count])
    start = 20 + count
    count = struct.unpack_from('<I', raw, start)[0]
    return doc, raw[start + 8:start + 8 + count]


def write_glb(path, doc, binary):
    encoded = json.dumps(doc, separators=(',', ':')).encode()
    encoded += b' ' * (-len(encoded) % 4)
    binary += b'\0' * (-len(binary) % 4)
    raw = struct.pack('<III', 0x46546C67, 2, 28 + len(encoded) + len(binary))
    raw += struct.pack('<II', len(encoded), 0x4E4F534A) + encoded
    raw += struct.pack('<II', len(binary), 0x004E4942) + binary
    path.write_bytes(raw)


def main():
    source, destination = map(Path, sys.argv[1:])
    models = destination / 'assets/models'
    chunks, maps = models / 'chunks/detail', models / 'maps'
    chunks.mkdir(parents=True, exist_ok=True)
    maps.mkdir(parents=True, exist_ok=True)
    original = None
    for name, relative in [('shared', 'pbr/shared_texture.glb'),
                           ('packed', 'pbr/packed.glb'),
                           ('normal', 'normals/tilted.glb'),
                           ('mirror', 'normals/mirrored_uv.glb')]:
        path = source / relative
        shutil.copy2(path, chunks / f'{name}_embedded.glb')
        doc, binary = read_glb(path)
        for i, image in enumerate(doc.get('images', [])):
            view = doc['bufferViews'][image['bufferView']]
            data = binary[view.get('byteOffset', 0):view.get('byteOffset', 0) + view['byteLength']]
            filename = f'{name}_{i}.png'
            (maps / filename).write_bytes(data)
            image.pop('bufferView')
            image['uri'] = '../../maps/' + filename
        write_glb(chunks / f'{name}_external.glb', doc, binary)
        if name == 'shared':
            original = doc, binary
            (destination / 'assets/secret.png').write_bytes(data)

    doc, binary = original
    shutil.copy2(maps / 'shared_0.png', maps / 'with space.png')
    (maps / 'corrupt.png').write_bytes(b'not an image')
    (maps / 'directory.png').mkdir(exist_ok=True)
    link = maps / 'escape.png'
    if link.is_symlink():
        link.unlink()
    link.symlink_to(destination.resolve() / 'assets/secret.png')
    cases = {
        'missing': '../../maps/missing.png',
        'absolute': str((maps / 'shared_0.png').resolve()),
        'network': 'https://example.invalid/image.png',
        'escape': '../../../secret.png',
        'encoded_escape': '%2e%2e/%2e%2e/%2e%2e/secret.png',
        'symlink': '../../maps/escape.png',
        'corrupt': '../../maps/corrupt.png',
        'directory': '../../maps/directory.png',
        'nul': '../../maps/shared_0.png%00.png',
        'bad_encoding': '../../maps/%ZZ.png',
        'backslash': '..\\..\\maps\\shared_0.png',
        'query': '../../maps/shared_0.png?ignored',
        'encoded_space': '../../maps/with%20space.png',
    }
    for name, uri in cases.items():
        variant = copy.deepcopy(doc)
        for image in variant['images']:
            image['uri'] = uri
        write_glb(chunks / f'{name}.glb', variant, binary)

    # Valid indexed PNGs must match truecolor pixels, including packed 1/2/4-bit
    # rows. Synthetic loader fixtures only; no production artwork is changed.
    def png(width, height, depth, indexed):
        palette = [(255, 94, 216), (128, 128, 255), (33, 223, 10), (0, 17, 91)]
        colors = min(1 << depth, len(palette))
        def chunk(kind, payload):
            return struct.pack('>I', len(payload)) + kind + payload + struct.pack('>I', zlib.crc32(kind + payload) & 0xffffffff)
        rows = bytearray()
        for y in range(height):
            ids = [(x + y * 3) % colors for x in range(width)]
            rows.append(0)
            if indexed:
                row = bytearray((width * depth + 7) // 8)
                for x, value in enumerate(ids):
                    row[x * depth // 8] |= value << (8 - depth - (x * depth % 8))
                rows.extend(row)
            else:
                rows.extend(v for i in ids for v in palette[i])
        header = struct.pack('>IIBBBBB', width, height, depth if indexed else 8, 3 if indexed else 2, 0, 0, 0)
        result = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header)
        if indexed:
            result += chunk(b'PLTE', bytes(v for rgb in palette[:colors] for v in rgb))
        return result + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b'')
    for depth, size in [(1, 16), (2, 16), (4, 16), (8, 16), (1, 1)]:
        label = f'palette_{depth}_{size}'
        for indexed in [True, False]:
            name = label + ('_indexed' if indexed else '_rgb')
            (maps / (name + '.png')).write_bytes(png(size, size, depth, indexed))
            variant = copy.deepcopy(doc)
            for image in variant['images']:
                image['uri'] = '../../maps/' + name + '.png'
            variant['materials'][0]['normalTexture'] = {'index': 0}
            write_glb(chunks / (name + '.glb'), variant, binary)

    # Exercise JPEG decode using the same existing tiny image, converted only for tests.
    jpeg = maps / 'shared.jpg'
    subprocess.run(['sips', '-s', 'format', 'jpeg', str(maps / 'shared_0.png'),
                    '--out', str(jpeg)], check=True, stdout=subprocess.DEVNULL)
    variant = copy.deepcopy(doc)
    for image in variant['images']:
        image['uri'] = '../../maps/shared.jpg'
        image['mimeType'] = 'image/jpeg'
    write_glb(chunks / 'jpeg_external.glb', variant, binary)
    embedded = copy.deepcopy(variant)
    binary += b'\0' * (-len(binary) % 4)
    image_bytes = jpeg.read_bytes()
    index = len(embedded['bufferViews'])
    embedded['bufferViews'].append({'buffer': 0, 'byteOffset': len(binary),
                                  'byteLength': len(image_bytes)})
    for image in embedded['images']:
        image.pop('uri')
        image['bufferView'] = index
    binary += image_bytes
    embedded['buffers'][0]['byteLength'] = len(binary)
    write_glb(chunks / 'jpeg_embedded.glb', embedded, binary)
    print(f'external texture fixtures: {chunks}')


if __name__ == '__main__':
    main()
