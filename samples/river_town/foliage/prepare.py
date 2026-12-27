"""Extract the finished quarter's broadleaf shoots. No edits or regeneration in the art project."""
import argparse
from copy import deepcopy
from hashlib import sha256
from pathlib import Path
import shutil
import struct

import numpy as np
from PIL import Image, ImageDraw
from alloymodel import Mesh, Node, export
from alloymodel.glb import pack_glb
from alloymodel.readback import decode, layout

LEAVES = ('canopy', 'sunleaf', 'shadeleaf')
REMOVED = {'garden.' + name for name in (*LEAVES, 'twig')}
SHOOTS = 9 * 6 * 5  # crowns per tree, forks per crown, shoots per fork
TYPES = 32


def require(condition, msg):
    if not condition:
        raise ValueError(msg)


def unit(v):
    length = np.linalg.norm(v, axis=-1, keepdims=True)
    require(np.all(length > 1e-8), 'degenerate shoot')
    return v / length


def geometry(doc, data, name):
    node = next(n for n in doc['nodes'] if n['name'] == 'garden.' + name)
    require(not any(node.get('translation', [])), 'expected world-space garden')
    (p,) = doc['meshes'][node['mesh']]['primitives']
    a = layout(doc, data, p['attributes']['POSITION'])
    i = layout(doc, data, p['indices'])
    require(a.stride == 32 and i.component == 5125 and i.stride == 4, 'unexpected vertex format')
    return (np.frombuffer(data, '<f4', a.count * 8, a.offset).reshape(-1, 8),
            np.frombuffer(data, '<u4', i.count, i.offset).reshape(-1, 3))


def separate(doc, data, out):
    # Preserve the original buffers for every surviving mesh, including the collision surfaces.
    d = deepcopy(doc)
    require(len(d['scenes']) == 1 and d['scenes'][0]['nodes'] == list(range(len(d['nodes'])))
            and all('children' not in n for n in d['nodes']), 'expected a flat quarter GLB')
    d['nodes'] = [n for n in d['nodes'] if n['name'] not in REMOVED]
    d['scenes'][0]['nodes'] = list(range(len(d['nodes'])))
    d['meshes'] = [d['meshes'][n['mesh']] for n in d['nodes']]
    d['accessors'], d['bufferViews'] = [], []
    buf = bytearray()
    indices = {}

    def copy_view(i):
        if i not in indices:
            v = doc['bufferViews'][i]
            start = v.get('byteOffset', 0)
            indices[i] = len(d['bufferViews'])
            buf.extend(bytes(-len(buf) % 4))
            d['bufferViews'].append(dict(v, byteOffset=len(buf)))
            buf.extend(data[start:start + v['byteLength']])
        return indices[i]

    def copy_access(i):
        a = doc['accessors'][i]
        d['accessors'].append(dict(a, bufferView=copy_view(a['bufferView'])))
        return len(d['accessors']) - 1

    for j, node in enumerate(d['nodes']):
        node['mesh'] = j
        (p,) = d['meshes'][j]['primitives']
        p['indices'] = copy_access(p['indices'])
        p['attributes'] = {k: copy_access(v) for k, v in p['attributes'].items()}
    for image in d['images']:
        i = image['bufferView']
        if image['name'] in ('lamina', 'boughs'):
            v = doc['bufferViews'][i]
            start = v['byteOffset']
            name = image['name'] + '.png'
            (out / name).write_bytes(data[start:start + v['byteLength']])
            image.pop('bufferView')
            image['uri'] = name
        else:
            image['bufferView'] = copy_view(i)
    d['buffers'] = [dict(byteLength=len(buf))]
    (out / 'quarter.glb').write_bytes(pack_glb(d, buf))


def extract(doc, data):
    wood, _ = geometry(doc, data, 'twig')
    # Each shoot starts with two tapered triangular tubes meeting at their mid-point.
    tubes = wood[:, :3].reshape(-1, 2, 3, 3).mean(axis=2, dtype=float)
    starts = np.flatnonzero(np.linalg.norm(tubes[1:, 0] - tubes[:-1, 1], axis=1) < .0002)
    stops = np.r_[starts[1:], len(tubes)]
    require(len(starts) == 28 * SHOOTS and starts[0] == 0 and
            np.all(np.isin(stops - starts, [6, 7, 8])), 'unexpected quarter twig topology')
    bases, tips = tubes[starts, 0], tubes[starts + 1, 1]
    z = unit(tips - bases)
    side = tubes[starts + 2, 1] - tubes[starts + 2, 0]
    y = unit(np.cross(z, side))
    axes = np.stack((np.cross(y, z), y, z), axis=1)
    # One terminal leaf is rooted at each tip. Match it across the three material batches.
    lookup = {}
    sources = []
    for name in LEAVES:
        v, ix = geometry(doc, data, name)
        sources.append((v, ix))
        first = np.r_[0, 1 + np.flatnonzero(np.diff(ix[:, 0]))]
        require(np.all(np.isin(np.diff(np.r_[first, len(ix)]), [2, 4])), 'unexpected leaf fan')
        p = v[ix[first, 0], :3]
        order = np.argsort(p[:, 0])
        lo, hi = np.searchsorted(p[order, 0], [tips[:, 0] - .0001, tips[:, 0] + .0001])
        matches = []
        for j in np.flatnonzero(hi > lo):
            ids = order[lo[j]:hi[j]]
            for end in ids[np.linalg.norm(p[ids] - tips[j], axis=1) < .0001]:
                matches.append((end + 1, j))
        begin = 0
        for end, j in sorted(matches):
            require(j not in lookup and 25 <= end - begin <= 67, 'ambiguous terminal leaf')
            last = first[end] if end < len(first) else len(ix)
            lookup[j] = (len(sources) - 1, first[begin], last)
            begin = end
        require(begin == len(first), 'unmatched leaf range')
    require(len(lookup) == len(starts), 'missing foliage')

    def parts(j):
        material, first, last = lookup[j]
        v, ix = sources[material]
        faces = ix[first:last]
        low = faces[0, 0]
        return v[low:faces.max() + 1], faces - low

    color = np.array([lookup[j][0] for j in range(len(starts))])
    return bases, tips, axes, color, parts, wood, starts, stops


def choose(features, types=TYPES):
    # Offline k-means, then pick an actual source shoot nearest each centre.
    f = (features - features.mean(0)) / np.maximum(features.std(0), 1e-5)
    centres = f[np.random.default_rng(50).choice(len(f), types, replace=False)]
    for _ in range(12):
        error = ((f[:, None, :] - centres) ** 2).sum(2)
        group = error.argmin(1)
        for i in range(types):
            require(np.any(group == i), 'empty branch type')
            centres[i] = f[group == i].mean(0)
    return group, error.argmin(0)


def write_model(path, nodes, texture, mask=False):
    palette = {n.material: (1., 1., 1., 1.) for n in nodes}
    if 'twig' in palette:
        palette['twig'] = (.18, .091, .044, 1.)
    doc, data = decode(export(nodes, palette, None, textured=set()))
    doc.update(images=[dict(uri=texture)], textures=[dict(source=0)])
    for m in doc['materials']:
        if m['name'] == 'twig':
            continue
        m['doubleSided'] = True
        m['pbrMetallicRoughness'].update(baseColorTexture=dict(index=0), roughnessFactor=.86)
        if mask:
            m.update(alphaMode='MASK', alphaCutoff=.26 if texture == 'sprays.png' else .38)
    path.write_bytes(pack_glb(doc, data))


def local_mesh(vertices, indices, base, basis):
    v = vertices.astype(float)
    v[:, :3] = (v[:, :3] - base) @ basis.T
    v[:, 3:6] = unit(v[:, 3:6] @ basis.T)
    return Mesh(v.tolist(), indices.ravel().tolist())


class Atlas:
    """Project the two sides of each 3D prototype into independent cutouts with a clear gutter."""
    def __init__(self):
        self.image = Image.new('RGBA', (1024, 1024), (94, 141, 54, 0))
        self.rects = []

    def add(self, leaves, twigs):
        p = np.array(leaves.vertices)[:, :3]
        stem = np.array(twigs.vertices)[:, :3].reshape(-1, 2, 3, 3).mean(axis=2)
        ix = np.array(leaves.indices).reshape(-1, 3)
        first = np.r_[0, 1 + np.flatnonzero(np.diff(ix[:, 0]))]
        rng = np.random.default_rng(len(self.rects))
        draw = ImageDraw.Draw(self.image)
        for axis in (0, 1):
            tile = len(self.rects)
            origin = np.array([tile % 8, tile // 8]) * 128
            xy = p[:, [axis, 2]]
            low, high = xy.min(0), xy.max(0)
            self.rects.append((low, high))
            def project(points):
                uv = (points - low) / (high - low)
                return (origin + [6, 122] + uv * [116, -116]).ravel().tolist()
            for edge in stem:
                draw.line(project(edge[:, [axis, 2]]), (76, 51, 32), 1)
            for start in first[np.argsort(p[ix[first, 0], 1-axis])]:
                leaf = ix[start, 0]
                n = 4 if start+2 == len(ix) or ix[start+2, 0] != leaf else 6
                shade = rng.uniform(.52, 1.20)
                color = tuple(int(c * shade) for c in (114, 166, 54))
                draw.polygon(project(xy[leaf:leaf+n]), color)

    def cards(self, bases, axes, scales, types, bounds, distant):
        mesh = Mesh()
        for j in range(0, len(bases), 2 if distant else 1):
            for axis in (0, 1):
                k = 2 * types[j] + axis
                low, high = self.rects[k]
                side, forward = axes[j, axis], axes[j, 2]
                normal = unit(np.cross(side, forward))
                sx, sz = scales[j]
                offset = len(mesh.vertices)
                for u, v in ((0, 0), (1, 0), (1, 1), (0, 1)):
                    x, z = low + (high - low) * [u, v]
                    point = bases[j] + forward * z * sz + side * x * sx * (1.34 if distant else 1)
                    point[::2] = np.clip(point[::2], *bounds)
                    uv = ((k % 8 + (6 + 116*u)/128) / 8, (k // 8 + (122 - 116*v)/128) / 8)
                    mesh.vertices.append((*point, *normal, *uv))
                mesh.indices.extend(offset + i for i in (0, 1, 2, 0, 2, 3))
        return [Node('shoots', mesh, 'leaves')]


def billboard(positions, center, radius):
    # Splat the original leaf samples in eight orthographic directions into one MASK atlas.
    res = 96
    tiles = []
    for a in np.arange(8) * (np.pi / 4):
        p = (positions - center) / radius
        x = p[:, 0] * np.cos(a) - p[:, 2] * np.sin(a)
        u, v = ((np.stack((x, -p[:, 1])) * .47 + .5) * res).astype(int)
        pixels = np.bincount(v * res + u, minlength=res * res).reshape(res, res)
        tile = np.zeros((res, res, 4), dtype=np.uint8)
        tile[:, :, :3] = np.array([102, 142, 53]) * (1.13 - np.minimum(pixels, 35) / 90)[:, :, None]
        tile[:, :, 3] = np.minimum(pixels * 110, 255)
        tiles.append(tile)
    return np.concatenate(tiles, axis=1)


def write_crowns(out, rows):
    tex = 'crowns.png'
    Image.fromarray(np.concatenate(rows, axis=0)).save(out / tex)
    r = 1 / .94
    mesh = Mesh([(x*r, y*r, 0, 0, .8, .6, (x+1)/2, (1-y)/2)
                 for x, y in [(-1,-1), (1,-1), (1,1), (-1,1)]], [0,1,2,0,2,3])
    write_model(out / 'crown.glb', [Node('crown', mesh, 'leaves')], tex, True)


def fit(prototype, basis, root, scale, bounds):
    # Keep the shoot root attached and respect the original tree's clearance from buildings.
    delta = ((prototype * scale[[0, 0, 1]]) @ basis)[:, ::2]
    room = np.array([root[::2] - bounds[0], bounds[1] - root[::2]])
    extent = np.array([-delta.min(0), delta.max(0)])
    require(room.min() > 0, 'shoot root outside original crown')
    return min(1., (room / np.maximum(extent, 1e-9)).min())


def prepare(source, out):
    blob = (source / 'quarter.glb').read_bytes()
    doc, data = decode(blob)
    print('source', sha256(blob).hexdigest(), len(blob), 'bytes')
    bases, tips, axes, colors, parts, wood, starts, stops = extract(doc, data)
    out.mkdir(parents=True)
    separate(doc, data, out)
    shutil.copyfile(source / 'daylight.ibl', out / 'daylight.ibl')
    count = len(bases)
    tint = {m['name']: m['pbrMetallicRoughness']['baseColorFactor'][:3] for m in doc['materials']}
    sizes = np.empty((count, 2))
    for j in range(count):
        v, ix = parts(j)
        lengths = (v[:, :3] - bases[j]) @ axes[j].T
        sizes[j] = np.linalg.norm(lengths[:, :2], axis=1).mean() * 3, (len(v) - len(ix)) // 2
    length = np.linalg.norm(tips - bases, axis=1)
    width = sizes[:, 0]
    types, examples = choose(np.column_stack((length, width, sizes[:, 1], axes[:, 2, 1])))
    atlas = Atlas()
    prototypes, crowns = [], []
    for i, j in enumerate(examples):
        leaves = local_mesh(*parts(j), bases[j], axes[j])
        tube = np.array([[0,1,3], [1,4,3], [1,2,4], [2,5,4], [2,0,5], [0,3,5]])
        indices = np.arange(stops[j] - starts[j])[:, None, None] * 6 + tube
        twigs = local_mesh(wood[6*starts[j]:6*stops[j]], indices, bases[j], axes[j])
        prototypes.append(np.array(twigs.vertices + leaves.vertices)[:, :3])
        atlas.add(leaves, twigs)
        write_model(out / f'branch{i}.glb', [Node('twig', twigs, 'twig'),
                    Node('leaves', leaves, 'leaves')], 'lamina.png')
    atlas.image.save(out / "sprays.png")
    # Rotations match Alloy3D's Rx * Ry * Rz model transform. Positive scales preserve winding.
    x, y, z = axes.transpose(1, 2, 0)
    angles = np.column_stack((np.arctan2(-z[1], z[2]), np.arcsin(z[0]), np.arctan2(-y[0], x[0])))
    sx = width / width[examples[types]]
    sz = length / length[examples[types]]
    require(np.isfinite(angles).all() and min(sx.min(), sz.min()) > 0, 'invalid transforms')
    print('leaves', int(sizes[:, 1].sum()), 'shoots', count, 'scale ranges', sx.min(), sx.max(), sz.min(), sz.max())
    scales = np.column_stack((sx, sz))
    with (out / 'trees.bin').open('xb') as stream:
        stream.write(struct.pack('<4sIII', b'GRV1', TYPES, count // SHOOTS, SHOOTS))
        for i, begin in enumerate(range(0, count, SHOOTS)):
            s = slice(begin, begin + SHOOTS)
            points = np.concatenate([parts(j)[0][:, :3] for j in range(s.start, s.stop)])
            bounds = (points.min(0)[::2], points.max(0)[::2])
            center = (points.min(0) + points.max(0)) / 2
            radius = float(np.linalg.norm(points - center, axis=1).max())
            stream.write(struct.pack('<4f', *center, radius))
            for j in range(s.start, s.stop):
                scales[j] *= fit(prototypes[types[j]], axes[j], bases[j], scales[j], bounds)
                stream.write(struct.pack('<I11f', types[j], *bases[j], *angles[j],
                                         *scales[j], *tint[LEAVES[colors[j]]]))
            for level in ('mid', 'far'):
                nodes = atlas.cards(bases[s], axes[s], scales[s], types[s], bounds, level == 'far')
                write_model(out / f'{level}{i}.glb', nodes, 'sprays.png', True)
            crowns.append(billboard(points, center, radius))
    write_crowns(out, crowns)
    print('total bytes including IBL', sum(p.stat().st_size for p in out.iterdir()))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    prepare(args.source, args.out)
