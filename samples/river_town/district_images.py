"""Compare displayed and requested LOD images from a district.py stream CSV."""
import argparse
import csv
from itertools import zip_longest
from pathlib import Path
import subprocess

from district import summarize


def select_frames(rows):
    # Keep the final pose of every movement, including a reversal at the same
    # shop. A later untimed door sample observes the state left by that pose.
    keep = {}
    previous = None
    moving = False
    for row in rows:
        if previous:
            changed = row['shop_doors'] != previous['shop_doors']
            if moving and (not changed or row['visit_shop'] != previous['visit_shop'] or
                           row['door_target_open'] != previous['door_target_open']):
                keep[int(previous['frame'])] = previous
            moving = changed
        if not previous or row['building_levels'] != row['requested_levels']:
            keep[int(row['frame'])] = row
        previous = row
    if previous:
        keep[int(previous['frame'])] = previous
    return [keep[i] for i in sorted(keep)]


def replay(command, out, frames, levels, *, occlusion=False):
    trace = out / f'{levels}.txt'
    with trace.open('x') as f:
        for row in frames:
            print(row['sample'], row[levels], file=f)
    path = out / f'{levels}.csv'
    with path.open('x') as f:
        visibility = '--occlusion' if occlusion else '--all-placements'
        status = subprocess.run([*command, visibility, '--lod-reference', trace], stdout=f).returncode
    if status:
        raise SystemExit(status)
    with path.open(newline='') as source:
        for original, rendered in zip_longest(frames, csv.DictReader(source)):
            if original is None or rendered is None:
                raise ValueError(f'wrong frame count for {levels}')
            fields = ('sample', 'time_s', 'area', 'visit_cell', 'visit_shop', 'shop_doors',
                      'shop_lamps', 'door_target_open')
            if levels == 'building_levels':
                fields += ('hlod_mask',)
                if occlusion:
                    fields += ('draws', 'hidden_placements', 'hidden_hlods')
                elif 'occlusion_ms' not in original:
                    fields += ('draws',)
                if original['reused'] == '0':
                    fields += ('shadow_draws',)
            if (not rendered['pixel_hash'] or rendered['building_levels'] != original[levels] or
                    any(rendered[k] != original[k] for k in fields)):
                raise ValueError(f"replay mismatch at original frame {original['frame']} ({levels})")
            yield rendered['pixel_hash']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('build', type=Path)
    parser.add_argument('town', type=Path)
    parser.add_argument('csv', type=Path, help='one complete stream timing run')
    parser.add_argument('out', type=Path, help='new directory for traces and comparison.csv')
    parser.add_argument('--hz', type=int, help='route sample rate for unpaced CSVs (default 3)')
    args = parser.parse_args()
    with args.csv.open(newline='') as source:
        reader = csv.DictReader(source)
        paced = 'pace_hz' in (reader.fieldnames or ())
        if args.hz is not None and (paced or not 3 <= args.hz <= 120):
            parser.error('--hz requires an unpaced CSV and a rate between 3 and 120')
        run = summarize(reader, True, paced)
        source.seek(0)
        frames = select_frames(csv.DictReader(source))
    hz = 120 if paced else args.hz or 3
    command = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
               args.town / 'assets/town.json', '--district', '8', '--hz', str(hz),
               '--verify', '--world-shadows']
    args.out.mkdir(parents=True)
    # Complete one run before starting the other. Do not time either replay.
    shown = list(replay(command, args.out, frames, 'building_levels'))
    if 'occlusion' in run:
        # Compare visibility at the actual LOD separately from any loading delay.
        culled = args.out / 'occlusion'
        culled.mkdir()
        images = replay(command, culled, frames, 'building_levels', occlusion=True)
        for i, actual in enumerate(images):
            if actual != shown[i]:
                raise ValueError(f"occlusion changed the image at frame {frames[i]['frame']}")
        print(len(shown), 'occlusion images matched at the displayed LOD')
    wanted = list(replay(command, args.out, frames, 'requested_levels'))
    changed = 0
    with (args.out / 'comparison.csv').open('x', newline='') as output:
        writer = csv.writer(output)
        writer.writerow(('index', 'frame', 'sample', 'time_s', 'area', 'lod_diff', 'pixel_diff'))
        for i, row in enumerate(frames):
            lag = row['building_levels'] != row['requested_levels']
            different = shown[i] != wanted[i]
            if different and not lag:
                raise ValueError(f"same LOD produced different images at frame {row['frame']}")
            changed += different
            writer.writerow((i, row['frame'], row['sample'], row['time_s'], row['area'],
                             int(lag), int(different)))
    print(run['frames'], 'frames,', run['lag_frames'], 'LOD mismatches,', changed, 'image mismatches')


if __name__ == '__main__':
    main()
