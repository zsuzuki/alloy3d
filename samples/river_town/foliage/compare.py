"""Run a local pair of Metal captures, timed replays and a silent side-by-side camera move."""
import argparse
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4


def runs():
    for repeat, prefix in enumerate(('', 'r2-')):
        for mode in ('fast', 'pace'):
            for order in ('ab', 'ba'):
                variants = ['natural', 'grove']
                if (order == 'ba') != bool(repeat):
                    variants.reverse()
                for variant in variants:
                    label = prefix + ('pace-' if mode == 'pace' else '') + order + '-' + variant
                    yield variant, mode, label


def compare(root, grove, movie_only):
    def bench(variant, mode, label, stream=None):
        pack = root / 'natural' if variant == 'natural' else grove
        subprocess.run([root / 'native/bench', root / 'release/shaders/shaders.metallib',
                        pack, variant, mode, root / label], check=True, stdout=stream,
                       env=dict(os.environ, MTL_DEBUG_LAYER='1' if mode == 'check' else '0'))

    if not movie_only:
        for variant, pack in [('natural', root / 'natural'), ('grove', grove)]:
            subprocess.run([root / 'native/visit', pack / 'quarter.glb'], check=True)
            bench(variant, 'check', 'check-' + variant)
        for args in runs():
            bench(*args)

    with TemporaryDirectory(dir=root) as scratch:
        command = ['ffmpeg', '-nostdin', '-v', 'error', '-n']
        for variant in ('natural', 'grove'):
            raw = Path(scratch) / f'{variant}-{uuid4()}.bgra'
            with raw.open('xb') as f:
                bench(variant, 'sweep', 'sweep-' + variant, f)
            if raw.stat().st_size != 960 * 600 * 4 * 240:
                raise ValueError('incomplete sweep')
            command.extend(['-f', 'rawvideo', '-pixel_format', 'bgra', '-s', '960x600',
                            '-framerate', '48', '-i', raw])
        movie = root / f'approach-{uuid4()}.mp4'
        subprocess.run(command + ['-filter_complex', 'hstack=inputs=2,format=yuv420p',
                                  '-c:v', 'libx264', '-crf', '15', '-movflags', '+faststart',
                                  movie], check=True)
        print(movie)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('grove', type=Path)
    parser.add_argument('--movie-only', action='store_true')
    args = parser.parse_args()
    compare(args.root, args.grove, args.movie_only)
