"""Generate deterministic local light and slider states. No training input from the test block."""
from argparse import ArgumentParser
import json
from pathlib import Path

import numpy as np

VALIDATION = ('rain204', 'B303')
# Each point light retains the GLB hue and relative intensity. Fit the arbitrary exposure
# of the three source scenes to linear values, with the same gain for every example.
GAIN = .004


def pack(light):
    return [*light['position'], light['radius'],
            *(np.asarray(light['color'])*light['intensity']*GAIN), 0]


def augment(room, rng, n):
    # Relocate the emitter inside the training room. Include a second low lamp
    # so the network can see overlapping light. No assets or lights from the test city.
    p = np.array(room['lamps'][0]['position'])
    pos = p + rng.uniform([-.9, 0, -.85], [.9, 0, .85])
    pos[1] = rng.uniform(.75, 2.65)
    rgb = rng.uniform([.45, .53, .21], [1, .95, 1])
    rgb /= rgb.max()
    light = [*pos, rng.uniform(2.8, 6.4), *(rgb*rng.uniform(.9, 4.8)), 0]
    if n % 2 == 0:
        return [light]
    p += rng.uniform([-1.35, 0, -1.1], [1.35, 0, 1.1])
    p[1] = rng.uniform(.63, 1.48)
    glow = [*p, rng.uniform(.7, 2.4), *(np.array([1, .60, .24])*rng.uniform(.09, .6)), 0]
    return [light, glow]


def settings(name, room, train):
    rng = np.random.default_rng(list(name.encode('ascii'))+[713])
    lamps = [pack(a) for a in room['lamps']]
    n = 5 if train else 9
    for step in range(n):
        opening = step/(n-1)
        yield 'main', opening, lamps[:2]
        if train:
            for j in range(5):
                yield 'extra'+str(j), opening, augment(room, rng, j)
        elif len(lamps) == 3:
            yield 'candle', opening, lamps[2:]
            yield 'both', opening, lamps
        if not train or step in (0, n-1):
            yield 'off', opening, []


def write(root, split):
    path = root/split
    scene = json.loads((path/'scenes.json').read_text())
    if scene['split'] != split:
        raise ValueError('wrong split')
    for name, room in scene['rooms'].items():
        frames, rows = [], []
        for label, opening, lights in settings(name, room, split == 'train'):
            rows.append(dict(label=label, opening=opening, lamps=len(lights)))
            frame = np.zeros((7, 4), '<f4')
            frame[0] = [room['travel']*opening, len(lights), *room['corner']]
            for j, light in enumerate(lights):
                frame[1+2*j:3+2*j] = np.reshape(light, (2, 4))
            frames.append(frame)
        with (path/(name+'.states')).open('xb') as f:
            np.asarray(frames, '<f4').tofile(f)
        (path/(name+'.json')).write_text(json.dumps(rows, indent=2))


if __name__ == '__main__':
    ap = ArgumentParser(description=__doc__)
    ap.add_argument('root', type=Path)
    ap.add_argument('split', choices=('train', 'test'))
    args = ap.parse_args()
    write(args.root, args.split)
