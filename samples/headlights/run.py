"""Repeat the same 30 m pass. Separate diagnostic grid copies, timing, and power runs."""
import argparse
import csv
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess as sp
import time

from prepare import HZ

# Each entry is method, update period in ticks, history policy.
BASE = ('base', 1, 'sync')
KEYS = ('keys', 1, 'sync')
SYNC = ('ane', 1, 'sync')
HOLD = [('ane', k, 'hold') for k in (1, 2, 4)]
LEAD = [('ane', k, 'lead') for k in (1, 2, 4)]
GRAPHICS = [('blur', 1, 'lead'), ('blur32', 1, 'lead')]
BENCH = [BASE, KEYS, ('blur', 1, 'sync'), *GRAPHICS, SYNC, *HOLD, *LEAD, ('cpu', 1, 'lead')]
AUDIT = [SYNC, *HOLD, *LEAD, *GRAPHICS, KEYS]
CONTROL = [BASE, SYNC, LEAD[0], LEAD[-1], BENCH[-1], GRAPHICS[0]]
LOW_RAYS = [GRAPHICS[1], LEAD[0]]
RESTART = ('ane', 4, 'adaptive')
ENV = dict(os.environ, MTL_DEBUG_LAYER='0')


def tag(mode):
    method, k, policy = mode
    return f'{method}-{HZ//k}-{policy}'


def drive(root, res, models, dest, mode, route='van', loops=1, audit=False):
    method, k, policy = mode
    return [root/'bin/drive', root, res, models, dest, method, str(k), policy, str(loops),
            route, *(['--audit'] if audit else [])]


def power(args, target, mode):
    # Let the paced warmup start, then take 32 half-second samples.
    command = drive(args.root, args.resources, args.models, target, mode, loops=7)
    fields = ('ane_power', 'cpu_power', 'gpu_power')
    with sp.Popen(command, env=ENV) as player:
        try:
            until = time.monotonic()+20
            while not (target/'started').exists():
                if time.monotonic()>until or player.poll() is not None:
                    raise RuntimeError('no paced frames')
                time.sleep(.05)
            start = time.monotonic()
            readings = []
            with sp.Popen([args.macmon, 'pipe', '--interval', '500', '--samples', '32'],
                          stdout=sp.PIPE, text=True) as meter:
                for line in meter.stdout:
                    sample = json.loads(line)
                    readings.append((time.monotonic()-start, *(float(sample[k]) for k in fields)))
            if meter.returncode or len(readings) != 32 or player.poll() is not None:
                raise RuntimeError('incomplete sample window')
        finally:
            if player.wait():
                raise RuntimeError('power run failed')
    with (target/'power.csv').open('x') as f:
        csv.writer(f).writerows([('seconds', *fields), *readings])


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    for key in ('root', 'resources', 'models', 'dest'):
        cli.add_argument(key, type=Path)
    cli.add_argument('task', choices=('export', 'audit', 'bench', 'restart', 'power', 'power32'))
    cli.add_argument('--macmon', type=Path)
    args = cli.parse_args()
    out, root, res, models = args.dest, args.root, args.resources, args.models
    if args.task in ('power', 'power32') and not args.macmon:
        cli.error('--macmon is required to sample SoC power')
    out.mkdir()
    weights = models/'hybrid/Room.mlmodelc/weights/weight.bin'
    (out/'weights.sha256').write_text(sha256(weights.read_bytes()).hexdigest()+'\n')
    if args.task == 'export':
        for kind, device in [('hybrid', 'ane'), ('hybrid', 'cpu'), ('direct', 'ane'),
                             ('8', 'ane'), ('256', 'ane'), ('blur', 'ane')]:
            sp.run([root/'bin/measure', root/'scene/van', models, kind, device, 'export', '1',
                    out/f'{kind}-{device}'], env=ENV, check=True)
        return
    if args.task in ('power', 'power32'):
        modes = CONTROL if args.task=='power' else LOW_RAYS
        version = sp.check_output([args.macmon, '--version'], text=True)
        (out/'version.txt').write_text(version)
        for i, mode in enumerate(modes+modes[::-1]):
            target = out/f'{i}-{tag(mode)}'
            print(target.name, flush=True)
            power(args, target, mode)
        return
    if args.task == 'restart':
        sp.run(drive(root, res, models, out/'audit', RESTART, 'stop', audit=True), env=ENV, check=True)
        runs = [(mode, 'stop') for mode in [LEAD[-1], RESTART, RESTART, LEAD[-1]]]
    elif args.task == 'audit':
        runs = [(mode, 'van') for mode in AUDIT]+[(mode, 'stop') for mode in LEAD]
    else:
        runs = [(mode, 'van') for mode in (BENCH+BENCH[::-1])*2]
        runs += [(mode, 'stop') for mode in LEAD+LEAD[::-1]]
    for i, (mode, route) in enumerate(runs):
        target = out/(f'{route}-{tag(mode)}' if args.task=='audit' else f'{i:02}-{route}-{tag(mode)}')
        print(target.name, flush=True)
        sp.run(drive(root, res, models, target, mode, route, audit=args.task=='audit'),
               env=ENV, check=True)


if __name__ == '__main__':
    main()
