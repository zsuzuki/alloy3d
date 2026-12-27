"""Two topologies for the same opaque buildings. No external city assets."""
import struct
import zlib

from alloymodel import Mesh, Node, box, export
from reference.grain import chunk


def facade_texture():
    # One tile per bay. These windows are painted, not openings.
    size = 128
    pixels = bytearray()
    for y in range(size):
        pixels.append(0)
        for x in range(size):
            color = (192, 201, 207)
            if 12 <= x < 116 and 16 <= y < 104:
                color = (35, 52, 72) if x//4 in (15, 16) or y//4 == 10 else (68, 106, 133)
            elif y < 6 or 104 <= y < 109:
                color = (100, 110, 118)
            pixels.extend(color)
    header = struct.pack('>IIBBBBB', size, size, 8, 2, 0, 0, 0)
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) +
            chunk(b'IDAT', zlib.compress(pixels)) + chunk(b'IEND', b''))


def facade(size, tiled):
    """Subdivide both large faces. Keep UVs, winding and physical shape."""
    axis = 0 if size[0] < size[2] else 2
    source = box(size)
    mesh = Mesh()
    for start in range(0, len(source.vertices), 4):
        a, b, c, _ = source.vertices[start:start+4]
        normal = a[3:6]
        cols, rows = 1, 1
        if tiled and normal[axis]:
            # Local u/v swap between opposite faces of an AlloyModel box.
            cols, rows = (size[1]//4, 4) if b[1] != a[1] else (4, size[1]//4)
        for j in range(rows+1):
            for i in range(cols+1):
                p = tuple(a[k]+(b[k]-a[k])*i/cols+(c[k]-a[k])*j/rows for k in range(3))
                u, v = p[2-axis]*4/size[2-axis], -p[1]/4
                mesh.vertices.append((*p, *normal, u, v))
                if i and j:
                    n = len(mesh.vertices)-1
                    mesh.indices.extend((n-cols-2, n-cols-1, n, n-cols-2, n, n-1))
    return mesh


def generate(asset):
    texture = facade_texture()
    accents = [(1., .21, .04), (.04, .76, .72), (.98, .66, .08), (.54, .18, .91)]
    tints = [(.95, .8, .7), (.56, .71, .82), (.7, .8, .76), (.94, .91, .85)]
    for kind in ('plain', 'tiled'):
        for index in range(8):
            width, depth, height = 16+index%3*2, 20-(index//2)%3*2, 24+12*index
            tint, light = tints[index%4], accents[(index*3+1)%4]
            palette = dict(wall=(*tint, 1), trim=(.19, .24, .28, 1), light=(*light, 1),
                           stone=(.41, .42, .43, 1), dark=(.08, .12, .16, 1))
            nodes = []
            for sign in (-1, 1):
                nodes.append(Node(f'z{sign}', facade((width, height, .25), kind == 'tiled'),
                                  'wall', (0, height/2, sign*(depth/2-.125))))
                nodes.append(Node(f'x{sign}', facade((.25, height, depth-.5), kind == 'tiled'),
                                  'wall', (sign*(width/2-.125), height/2, 0)))
            walls = [n.name for n in nodes]
            nodes.extend([
                Node('roof', box((width+.3, .4, depth+.3)), 'trim', (0, height+.2, 0)),
                Node('plant', box((7, 3, 5)), 'stone', (-2, height+1.9, 1)),
                Node('shop', box((width+.18, 3.8, depth+.18)), 'dark', (0, 1.9, 0)),
                Node('awning', box((width+.9, .38, depth+.9)), 'light', (0, 3.99, 0)),
                Node('walk', box((width+2, .18, depth+2)), 'stone', (0, .09, 0)),
                Node('blade', box((.45, 8, 1.4)), 'light', (width/2-2, 8.7, depth/2+.7)),
            ])
            blob = export(nodes, palette, texture, textured={'wall'}, emission={'light': light})
            asset(f'{kind}{index}', blob, walls)
    asset('ground', export([Node('ground', box((1000, .2, 1000)), 'road', (0, -.1, 0))],
                           {'road': (.115, .13, .155, 1)}, None, textured=set()))
