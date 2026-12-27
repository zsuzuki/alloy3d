"""Replay the registered grids in Alloy3D. Nothing here feeds back into the measured runs."""
from argparse import ArgumentParser
from contextlib import contextmanager
from io import BytesIO
import json
import os
from pathlib import Path
import subprocess as sp
from tempfile import TemporaryFile
import uuid
from base64 import b64encode

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from prepare import TICKS
from quality import GAIN

STREET = (-37, 1.60, -.7, -26, 1.95, 6.3, .86)
KERB = (-34.7, .96, 6.7, -25, 1.1, 4.5, .85)
NEAR = (-31.5, 1.52, 8.5, -25, .86, 4.25, .76)
CAB = (-34.7, 1.19, 6.45, -25., 1.15, 4.35, .49)

METHODS = ['direct', 'reference', 'ane-120-sync', 'ane-120-hold', 'ane-30-hold', 'ane-120-lead',
           'ane-30-lead', 'blur-120-lead', 'blur32-120-lead', 'keys-120-sync']
WIDTH, HEIGHT = 1024, 576


def positions(root, route):
    return np.fromfile(root/'scene'/(route+'.states'), '<f4').reshape(-1, 7, 4)[:, 0, 0]*2-9


def shot(x, t, method, camera):
    folder = {'reference': 'reference', 'direct': '-', 'off': '-',
              'restart': 'restart/audit'}.get(method, 'audit/van-'+method)
    return ' '.join(map(str, [float(x), int(method!='off'), GAIN if folder!='-' else 0,
                              folder, t, *camera]))+'\n'


@contextmanager
def frames(root, res, shots, w, h):
    with TemporaryFile() as queue:
        queue.writelines(cmd.encode('ascii') for cmd in shots)
        queue.seek(0)
        cmd = [root/'bin/capture', root, res, str(w), str(h)]
        with sp.Popen(cmd, stdin=queue, stdout=sp.PIPE, env=dict(os.environ, MTL_DEBUG_LAYER='0')) as job:
            def read():
                px = job.stdout.read(4*w*h)
                if len(px)!=4*w*h:
                    raise ValueError('short capture')
                return np.frombuffer(px, 'u1').reshape(h, w, 4)[:, :, 2::-1]
            try:
                yield read
                if job.stdout.read(1) or job.wait():
                    raise RuntimeError('capture count or renderer failure')
            finally:
                job.stdout.close()


def encode(rgb):
    stream = BytesIO()
    Image.fromarray(rgb).save(stream, 'WEBP', lossless=True, method=1)
    data = stream.getvalue()
    if not np.array_equal(rgb, np.asarray(Image.open(BytesIO(data)))):
        raise ValueError('not lossless')
    return b64encode(data).decode('ascii')


def distances(images):
    direct, truth = images[:2]
    target = truth.astype('i2')
    diff = np.abs(target-direct)
    den = int(diff.sum())
    return dict(signal=den, changed=int(np.count_nonzero(diff.max(-1)>=5)),
                peak=int(diff.max()), errors=[int(np.abs(target-im).sum()) for im in images])


def comparison(root, res, out):
    # A common backdrop, one moving base and byte deltas vs that base. The modulo-256
    # subtraction is lossless even where exposure and bloom make deltas negative.
    folder = out/'frames'
    folder.mkdir(parents=True)
    xs = positions(root, 'van')
    shots = (shot(x, t, name, KERB) for t, x in enumerate(xs) for name in METHODS)
    records = []
    with frames(root, res, shots, WIDTH, HEIGHT) as read:
        for t in range(TICKS):
            images = np.stack([read() for _ in METHODS])
            records.append(distances(images))
            if t==0:
                backdrop = images[0].copy()
                (out/'anchor.txt').write_text(encode(backdrop))
            stacked = np.empty_like(images)
            stacked[0] = images[0]-backdrop
            stacked[1:] = images[1:]-images[0]
            if not np.array_equal(backdrop+stacked[0]+stacked[1:], images[1:]):
                raise ValueError('pixel reconstruction failed')
            payload = encode(stacked.reshape(-1, WIDTH, 3))
            with (folder/f'{t}.js').open('x') as f:
                f.write(f'frameReady({t},"{payload}");\n')
            if not t%30:
                print('capture', t, flush=True)
    n = WIDTH*HEIGHT*TICKS
    errors = np.array([r['errors'] for r in records]).sum(0)
    metrics = dict(width=WIDTH, height=HEIGHT, methods=METHODS, frames=records,
                   mae=(errors/(3*n)).tolist(), relative=(errors/errors[0]).tolist(),
                   changed=sum(r['changed'] for r in records)/n)
    with (out/'pixels.json').open('x') as f:
        json.dump(metrics, f, allow_nan=False)
    print(dict(zip(METHODS, metrics['mae'])))


def plate(text):
    font = ImageFont.truetype('/System/Library/Fonts/ヒラギノ角ゴシック W6.ttc', 28)
    w = int(font.getlength(text))+55
    image = Image.new('RGB', (w, 62), '#0b1421')
    painter = ImageDraw.Draw(image)
    painter.rectangle((0, 0, 6, 61), '#ffc474')
    painter.text((28, 31), text, font=font, anchor='lm', fill='#fff5df')
    return np.asarray(image)


def timeline():
    # 3 s + 4 s at normal speed. Repeat the crossing at half and quarter speed.
    for i in range(0, 360, 2):
        yield 'van', i, STREET, 'ane-30-lead', '波音大通り　時速 36 km　／　間接光 30 Hz ＋ 先読み'
    for i in range(0, 480, 2):
        yield 'stop', i, KERB, 'restart', '減速・停止・再発進　／　発進時に 3 回追加更新'
    for i in range(84, 324):
        yield 'van', i, NEAR, 'ane-120-lead', '横断歩道　1/2 倍速　／　間接光 120 Hz ＋ 先読み'
    for i in range(124, 244):
        yield 'van', i, CAB, 'split', ''


def label(frame, badge, x=36, y=36):
    h, w, _ = badge.shape
    frame[y:y+h, x:x+w] = badge


def movie(root, res, out):
    w, h, fps = 1920, 1080, 60
    xs = {r: positions(root, r) for r in ('van', 'stop')}
    out.mkdir(exist_ok=True, parents=True)
    plan = list(timeline())
    shots = [shot(xs[route][t], t, mode, cam) for route, t, cam, method, _ in plan
             for mode in (['direct', 'ane-30-lead'] if method=='split' else [method])]
    badges = {text: plate(text) for text in {s[-1] for s in plan} if text}
    panels = [plate(x) for x in ('直射光まで', '間接光あり', '差分 × 16')]
    note = plate('白線から運転席への反射　1/4 倍速　／　30 Hz ＋ 先読み')
    file = out/f'namioto-van-{uuid.uuid4()}.mp4'
    cmd = ['ffmpeg', '-v', 'error', '-n', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', f'{w}x{h}',
           '-r', str(fps), '-i', '-', '-an', '-vf', 'scale=out_color_matrix=bt709:out_range=tv',
           '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709',
           '-pix_fmt', 'yuv420p', '-c:v', 'libx264', '-preset', 'medium', '-crf', '13',
           '-movflags', '+faststart', file]
    count = 0
    with frames(root, res, shots, w, h) as read, sp.Popen(cmd, stdin=sp.PIPE) as encoder:
        for route, t, cam, method, text in plan:
            if method=='split':
                before, after = read(), read()
                # Centre on the moving cab by projecting the lens midpoint into this camera.
                eye, aim = np.array(cam[:3]), np.array(cam[3:6])
                fwd = aim-eye
                fwd /= np.linalg.norm(fwd)
                right = np.cross(fwd, [0., 1., 0.])
                right /= np.linalg.norm(right)
                v = np.array([xs[route][t]-2.17, 1., 4.25])-eye
                px = w/2+h/2/np.tan(cam[6]/2)*np.dot(v, right)/np.dot(v, fwd)
                x = int(np.clip(np.round(px-w/6), 0, w*2//3))
                a, b = (im[:, x:x+w//3] for im in (before, after))
                delta = np.minimum(255, np.abs(a.astype('i2')-b)*16).astype('u1')
                rgb = np.concatenate((a, b, delta), 1)
                for i, badge in enumerate(panels):
                    label(rgb, badge, x=i*w//3+36)
                    if i:
                        rgb[:, i*w//3-1:i*w//3+1] = [243, 208, 155]
                label(rgb, note, y=h-98)
                copies = 2
            else:
                rgb = read().copy()
                label(rgb, badges[text])
                copies = 1
            encoder.stdin.write(rgb.tobytes()*copies)
            count += copies
        encoder.stdin.close()
        if encoder.wait():
            raise RuntimeError('encoding failed')
    report = json.loads(sp.check_output(['ffprobe', '-v', 'error', '-count_frames', '-show_streams',
                                         '-of', 'json', file]))
    stream, = report['streams']
    if (stream['width'], stream['height'], stream['avg_frame_rate'], int(stream['nb_read_frames'])) != (
            w, h, '60/1', count) or count!=900:
        raise ValueError('incomplete film')
    print(file, flush=True)


if __name__=='__main__':
    cli = ArgumentParser(description=__doc__)
    for key in ('root', 'resources', 'dest'):
        cli.add_argument(key, type=Path)
    cli.add_argument('action', choices=('movie', 'comparison'))
    args = cli.parse_args()
    (movie if args.action=='movie' else comparison)(args.root, args.resources, args.dest)
