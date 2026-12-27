"""Read a local YanagiWalk 9304 bundle. Write only cropped, door-local RT scenes."""
from argparse import ArgumentParser
from hashlib import sha256
from io import BytesIO
import json
import mmap
from pathlib import Path
import struct

import numpy as np
from PIL import Image
from scipy.spatial.transform import Rotation

# The split is defined here, before ray tracing. The station also contains shops.
PILOT = ('A201', 'A202', 'A301', 'A302', 'B104', 'B203', 'B204', 'B303', 'B304')
TRAIN = tuple('rain' + str(i) for i in range(201, 205)) + PILOT
TEST = ('court201', 'court202', 'court203')
VERTEX = np.dtype([('p', '<f4', 3), ('uv', '<f4', 2), ('color', 'u1', 4), ('texture', '<u4')])
assert VERTEX.itemsize == 28


class Asset:
    """Read the static environment in its default pose, excluding actors."""
    def __init__(self, path):
        with path.open('rb') as f:
            buf = self.buf = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        magic, version, length, n, kind = struct.unpack_from('<4sIII4s', buf)
        if (magic, version, length, kind) != (b'glTF', 2, len(buf), b'JSON'):
            raise ValueError(path)
        self.base = n + 28
        if struct.unpack_from('<I4s', buf, n+20) != (length-self.base, b'BIN\0'):
            raise ValueError('missing binary chunk')
        g = self.doc = json.loads(buf[20:n+20])
        self.parts, self.lights, self.names, self.images = [], {}, {}, {}

        def walk(i, parent):
            node = g['nodes'][i]
            local = np.eye(4)
            if 'matrix' in node:
                local = np.reshape(node['matrix'], (4, 4)).T
            else:
                if 'rotation' in node:
                    local[:3, :3] = Rotation.from_quat(node['rotation']).as_matrix()
                local[:3, :3] *= node.get('scale', [1]*3)
                local[:3, 3] = node.get('translation', [0]*3)
            world = parent @ local
            name = node.get('name', '')
            for k in node.get('children', []):
                walk(k, world)
            idx = node.get('extensions', {}).get('KHR_lights_punctual', {}).get('light')
            if idx is not None:
                light = g['extensions']['KHR_lights_punctual']['lights'][idx]
                self.lights[idx] = (world[:3, 3], light)
                self.names[name] = idx
            if 'mesh' not in node or 'skin' in node:
                return
            for r in g['meshes'][node['mesh']]['primitives']:
                if r.get('mode', 4) != 4:
                    raise ValueError('triangle meshes required')
                a = g['accessors'][r['attributes']['POSITION']]
                low, high = np.array(a['min']), np.array(a['max'])
                center = world[:3, :3] @ ((low + high)/2) + world[:3, 3]
                radii = abs(world[:3, :3]) @ ((high-low)/2)
                self.parts.append((center-radii, center+radii, name, world, r))

        for i in g['scenes'][g.get('scene', 0)]['nodes']:
            walk(i, np.eye(4))
        self.lo = np.array([x[0] for x in self.parts])
        self.hi = np.array([x[1] for x in self.parts])

    def data(self, i):
        a = self.doc['accessors'][i]
        v = self.doc['bufferViews'][a['bufferView']]
        if 'sparse' in a or v['buffer'] != 0:
            raise ValueError('unexpected accessor')
        kind = np.dtype({5121: 'u1', 5123: '<u2', 5125: '<u4', 5126: '<f4'}[a['componentType']])
        k = {'SCALAR': 1, 'VEC2': 2, 'VEC3': 3, 'VEC4': 4}[a['type']]
        start = self.base + v.get('byteOffset', 0) + a.get('byteOffset', 0)
        x = np.ndarray((a['count'], k), kind, self.buf, start,
                       (v.get('byteStride', kind.itemsize*k), kind.itemsize))
        return x.astype('f') / np.iinfo(kind).max if a.get('normalized') else x

    def image(self, i):
        if i not in self.images:
            if i is None:
                return np.ones((1, 1, 4), '<f2')
            img = self.doc['images'][self.doc['textures'][i]['source']]
            v = self.doc['bufferViews'][img['bufferView']]
            start = self.base + v.get('byteOffset', 0)
            data = self.buf[start:start+v['byteLength']]
            im = np.asarray(Image.open(BytesIO(data)).convert('RGBA'), 'f') / 255
            c = im[..., :3]
            c[:] = np.where(c <= .04045, c/12.92, ((c+.055)/1.055)**2.4)
            self.images[i] = im.astype('<f2')
        return self.images[i]

    def travel(self, leaf):
        offsets = []
        for clip in self.doc['animations']:
            for c in clip['channels']:
                n = self.doc['nodes'][c['target']['node']]
                if n.get('name') == leaf and c['target']['path'] == 'translation':
                    x = self.data(clip['samplers'][c['sampler']]['output'])
                    np.testing.assert_allclose(x[0], n.get('translation', [0]*3), atol=.0001)
                    offsets.append(x[-1] - x[0])
        delta, = offsets
        np.testing.assert_allclose(delta[1:], 0, atol=.0001)
        return float(delta[0])

    def geometry(self, origin, sign, leaf, lo, hi):
        """Clip to local bounds, splitting one named node into a separate acceleration structure."""
        axis = np.array([sign, 1, sign])
        a, b = origin + lo*axis, origin + hi*axis
        ids = np.flatnonzero(((self.hi >= np.minimum(a, b)) & (self.lo <= np.maximum(a, b))).all(1))
        static, moving, images, offsets, index = [], [], [], [], {}
        total = 0
        for i in ids:
            _, _, name, transform, r = self.parts[i]
            m = self.doc['materials'][r['material']]
            if m.get('alphaMode', 'OPAQUE') == 'BLEND':
                continue  # clear glazing, no refraction
            if m.get('alphaMode', 'OPAQUE') != 'OPAQUE':
                raise ValueError('cutout not supported')
            attr = r['attributes']
            xyz = self.data(attr['POSITION']) @ transform[:3, :3].T + (transform[:3, 3]-origin)
            xyz *= axis
            ix = (self.data(r['indices']) if 'indices' in r else np.arange(len(xyz))).reshape(-1, 3)
            tri = xyz[ix]
            keep = ((tri.max(1) >= lo) & (tri.min(1) <= hi)).all(1)
            if not keep.any():
                continue
            ix = ix[keep].ravel()
            pbr = m['pbrMetallicRoughness']
            texture = pbr.get('baseColorTexture', {})
            if texture.get('texCoord', 0) or 'extensions' in texture:
                raise ValueError('expected unmodified UV0')
            j = texture.get('index')
            if j not in index:
                image = self.image(j)
                index[j] = len(images)
                h, w = image.shape[:2]
                offsets.append((total, w, h, 0))
                images.append(image)
                total += w*h
            v = np.zeros(len(ix), VERTEX)
            v['p'] = xyz[ix]
            if j is not None:
                v['uv'] = self.data(attr['TEXCOORD_0'])[ix]
            rgb = np.ones((len(ix), 3), 'f')
            if 'COLOR_0' in attr:
                rgb *= self.data(attr['COLOR_0'])[ix, :3]
            rgb *= pbr.get('baseColorFactor', [1]*4)[:3]
            rgb *= 1 - pbr.get('metallicFactor', 1)
            v['color'][:, :3] = np.rint(np.clip(rgb, 0, 1)*255)
            v['texture'] = index[j]
            (moving if name == leaf else static).append(v)
        return np.concatenate(static), np.concatenate(moving), np.asarray(offsets, '<u4'), images, total

    def crop(self, origin, sign, leaf, corner):
        # Retain a margin on every side to include ceilings, the balcony and next-door walls.
        lo = np.array([corner[0]-1, -.4, corner[1]-1])
        hi = lo + [12, 4.7, 12]
        fixed, door, atlas, images, total = self.geometry(origin, sign, leaf, lo, hi)
        extent = np.ptp(door['p'], axis=0)
        center = door['p'].min(0) + extent/2
        if not (1.30 < extent[0] < 1.43 and 2 < extent[1] < 2.5 and
                abs(center[0]) < .01 and abs(center[2]) < .01):
            raise ValueError('unexpected door bounds')
        return fixed, door, atlas, images, total

    def lamp(self, i, origin, sign):
        p, light = self.lights[i]
        if light['type'] != 'point':
            raise ValueError('expected point light')
        pos = (p-origin)*[sign, 1, sign]
        if not (pos[2] < 0 and 0 < pos[1] < 4):
            raise ValueError('lamp outside room')
        return dict(id=i, position=pos.tolist(), color=light['color'], intensity=light['intensity'],
                    radius=light['range'])


def sources(asset, key, walk, root):
    if key == 'station':
        doors = {v['name']: v for v in walk['doors']}
        switches = {n.get('name'): n.get('extras', {}) for n in asset.doc['nodes']}
        for rec in walk['rooms'][:12]:
            name = rec['name']
            if name not in PILOT:
                continue
            d = doors[rec['door']]
            origin = np.array(d['center'])
            sign = 1 if rec['inside'][2] < origin[2] else -1
            switch = switches['Switch_'+name]
            if switch['interaction'] != 'toggle' or switch['light'] != 'Lamp_'+name:
                raise ValueError(name)
            yield name, origin, sign, d['leaf'], [asset.names[switch['light']]], [-5, -6.5]
        return
    rain = key == 'ame50'
    info = walk['rain50' if rain else 'waka52']
    fades = json.loads((root/('lights50.json' if rain else 'lights52.json')).read_text())
    if fades != info['fades']:
        raise ValueError('switch table mismatch')
    for i in range(4 if rain else 3):
        k = i + (4 if rain else 0)
        d = info['doors'][k]
        channel = i + (16 if rain else 17)
        controls = [v for v in info['devices'] if v[3 if rain else 0] == channel]
        if len(controls) != 1 or ('傘の灯り' if rain else '部屋の灯り') not in controls[0]:
            raise ValueError('switch mismatch')
        lamps = [j for j, ch in fades if ch == channel]
        if len(lamps) != (1 if rain else 2):
            raise ValueError('wrong lamp count')
        if not rain and i == 1:
            if not any(v[0] == 20 and 'お祝いのろうそく' in v for v in info['devices']):
                raise ValueError('candle control missing')
            candle, = [j for j, ch in fades if ch == 20]
            lamps.append(candle)
        yield (('rain' if rain else 'court') + str(201+i), np.array(d[:3]), 1,
               ('KT_RainSlider' if rain else 'KT_WakaSlider')+str(k), lamps,
               [-3, -8] if rain else [-3.5, -8])


def extract(src, dest, split):
    dest.mkdir(parents=True)
    walk = json.loads((src/'walk.json').read_text())
    records, hashes = {}, {}
    for key in (['ame50', 'station'] if split == 'train' else ['waka52']):
        asset = Asset(src/(key+'.glb'))
        hashes[key+'.glb'] = sha256(asset.buf).hexdigest()
        for name, origin, sign, leaf, ids, corner in sources(asset, key, walk, src):
            travel = sign*asset.travel(leaf)
            fixed, door, atlas, images, total = asset.crop(origin, sign, leaf, corner)
            lamps = [asset.lamp(i, origin, sign) for i in ids]
            meta = dict(source=key, origin=origin.tolist(), sign=sign, leaf=leaf, corner=corner,
                        travel=travel, lamps=lamps, static=len(fixed)//3, moving=len(door)//3)
            records[name] = meta
            with (dest/(name+'.bin')).open('xb') as f:
                f.write(struct.pack('<4s4I3f', b'RGI1', len(fixed), len(door), len(atlas), total,
                                    *corner, travel))
                for data in (fixed, door, atlas, *images):
                    data.tofile(f)
            print(name, 'triangles', meta['static'], '+', meta['moving'], 'lights', ids, flush=True)
    if set(records) != set(TRAIN if split == 'train' else TEST):
        raise ValueError('unexpected split')
    for name in (['walk.json', 'lights50.json'] if split == 'train' else ['walk.json', 'lights52.json']):
        hashes[name] = sha256((src/name).read_bytes()).hexdigest()
    (dest/'scenes.json').write_text(json.dumps(dict(split=split, rooms=records, sha256=hashes), indent=2))


if __name__ == '__main__':
    ap = ArgumentParser(description=__doc__)
    ap.add_argument('resources', type=Path)
    ap.add_argument('out', type=Path)
    ap.add_argument('split', choices=('train', 'test'))
    args = ap.parse_args()
    extract(args.resources, args.out/args.split, args.split)
