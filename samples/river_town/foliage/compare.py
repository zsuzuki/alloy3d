"""Run a local pair of Metal captures, timed replays and a silent side-by-side camera move."""
import argparse
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4


ORIGINAL = ('natural', 'grove')
GROUPED = ('grove', 'forks')


def runs(pair=ORIGINAL):
    modes = ('close', 'close-pace', 'fast', 'pace') if pair == GROUPED else ('fast', 'pace')
    for repeat, prefix in enumerate(('', 'r2-')):
        for mode in modes:
            for order in ('ab', 'ba'):
                variants = list(pair)
                if (order == 'ba') != bool(repeat):
                    variants.reverse()
                for variant in variants:
                    label = prefix + (mode + '-' if mode != 'fast' else '') + order + '-' + variant
                    yield variant, mode, label


def compare(root, grove, movie_only, forks=None):
    pair = GROUPED if forks else ORIGINAL
    packs = {'natural': root / 'natural', 'grove': grove, 'forks': forks}

    def bench(variant, mode, label, stream=None):
        subprocess.run([root / 'native/bench', root / 'release/shaders/shaders.metallib',
                        packs[variant], variant, mode, root / label], check=True, stdout=stream,
                       env=dict(os.environ, MTL_DEBUG_LAYER='1' if mode == 'check' else '0'))

    if not movie_only:
        for variant in pair:
            subprocess.run([root / 'native/visit', packs[variant] / 'quarter.glb'], check=True)
            bench(variant, 'check', 'check-' + variant)
        for args in runs(pair):
            bench(*args)

    if movie_only != 'close':
        record(root, pair, bench, 'sweep', 'approach')
    if forks and movie_only != 'approach':
        record(root, pair, bench, 'close-sweep', 'close')


def record(root, pair, bench, mode, name):
    with TemporaryDirectory(dir=root) as scratch:
        command = ['ffmpeg', '-nostdin', '-v', 'error', '-n']
        for variant in pair:
            raw = Path(scratch) / f'{variant}-{uuid4()}.bgra'
            with raw.open('xb') as f:
                bench(variant, mode, mode + '-' + variant, f)
            if raw.stat().st_size != 960 * 600 * 4 * 240:
                raise ValueError('incomplete sweep')
            command.extend(['-f', 'rawvideo', '-pixel_format', 'bgra', '-s', '960x600',
                            '-framerate', '48', '-i', raw])
        movie = root / f'{name}-{uuid4()}.mp4'
        subprocess.run(command + ['-filter_complex', 'hstack=inputs=2,format=yuv420p',
                                  '-c:v', 'libx264', '-crf', '15', '-movflags', '+faststart',
                                  movie], check=True)
        print(movie)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('grove', type=Path)
    parser.add_argument('--forks', type=Path, help='compare the grove with this GRV2 pack')
    parser.add_argument('--movie-only', nargs='?', const='all', choices=('all', 'approach', 'close'))
    args = parser.parse_args()
    if args.movie_only == 'close' and not args.forks:
        parser.error('the close replay requires --forks')
    compare(args.root, args.grove, args.movie_only, args.forks)
