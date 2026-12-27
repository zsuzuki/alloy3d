"""Build a local comparison page. No network, model, Python or server needed to open it."""
import json
from pathlib import Path
import sys
from uuid import uuid4

from PIL import Image

from compare import captures, STILLS

PHASES = (9, 39, 63, 87, 105, 121)


def render(root, out):
    scenes = captures(root)
    out.mkdir()
    files = out / 'frames'
    files.mkdir()
    data = {k: json.loads((root / f'{k}.json').read_text()) for k in
            ('screen', 'timing', 'accuracy', 'plan', 'solo')}
    confirmation = root / 'confirm/screen.json'
    if confirmation.exists():
        data['confirmation'] = json.loads(confirmation.read_text())['overall']
    data['images'] = {}
    data['phases'] = PHASES
    for view, series in scenes.items():
        images = {}
        for phase, paths in series:
            if phase not in PHASES:
                continue
            images[phase] = {}
            for tag in STILLS:
                pic = Image.frombytes('RGBA', (1600, 1000), paths[tag].read_bytes(), 'raw', 'BGRA')
                path = files / f'{view}-{phase}-{tag}-{uuid4()}.png'
                pic.convert('RGB').save(path, compress_level=2)
                images[phase][tag] = str(path.relative_to(out))
        data['images'][view] = images
        print(view, len(images)*len(STILLS), 'lossless PNG files', flush=True)
    source = Path(__file__).with_name('report.html').read_text()
    content = json.dumps(data, ensure_ascii=False, separators=(',', ':')).replace('<', r'\u003c')
    if source.count('/*RESULTS*/') != 1:
        raise ValueError('invalid report template')
    (out / 'index.html').write_text(source.replace('/*RESULTS*/', content))


if __name__ == '__main__':
    render(*map(Path, sys.argv[1:]))
