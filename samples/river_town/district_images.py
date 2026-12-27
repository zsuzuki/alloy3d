"""Compare displayed and requested LOD images from a district.py stream CSV."""
import argparse
import csv
from itertools import zip_longest
from pathlib import Path
import subprocess

from district import WARMUP, active_cells, summarize
from district_variants import verify_pack


def select_frames(rows, *, include_late=False):
    # Keep the final pose of every movement, including a reversal at the same
    # shop. A later untimed door sample observes the state left by that pose.
    keep = {}
    previous = None
    moving = False
    seen_cells = set()
    for row in rows:
        late = False
        if include_late and previous and int(row['frame']) >= WARMUP:
            # Use the same clock and interval as district.timeline_spans.
            start = row['target_ms'] if 'target_ms' in row else previous['gpu_end_ms']
            late = float(row['gpu_end_ms']) - float(start) > 1000/120
        if include_late:
            row = dict(row, over_120=int(late))
        if previous:
            changed = row['shop_doors'] != previous['shop_doors']
            if moving and (not changed or row['visit_shop'] != previous['visit_shop'] or
                           row['door_target_open'] != previous['door_target_open']):
                keep[int(previous['frame'])] = previous
            moving = changed
        if late or not previous or row['building_levels'] != row['requested_levels']:
            keep[int(row['frame'])] = row
        if row.get('area') == 'sweep' and previous and previous.get('area') == 'overview':
            seen_cells.clear()
        if row.get('area') == 'sweep' and len(seen_cells) < 64 and (
                not previous or previous['building_levels'] != row['building_levels']):
            active = active_cells(row['building_levels'])
            if active - seen_cells:
                keep[int(row['frame'])] = row
                seen_cells.update(active)
        previous = row
    if previous:
        keep[int(previous['frame'])] = previous
    return [keep[i] for i in sorted(keep)]


def replay(command, out, frames, levels, *, reference=False, occlusion=False, share_positions=False):
    trace = out / f'{levels}.txt'
    with trace.open('x') as f:
        for row in frames:
            print(row['sample'], row[levels], file=f)
    path = out / f'{levels}.csv'
    with path.open('x') as f:
        flags = ['--all-placements'] if reference else []
        if occlusion:
            flags.append('--occlusion')
        if share_positions:
            flags.append('--share-positions')
        status = subprocess.run([*command, *flags, '--lod-reference', trace], stdout=f).returncode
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
                if share_positions:
                    fields += ('shared_position_draws',)
                if original['reused'] == '0':
                    fields += ('shadow_draws',)
            if (rendered.get('variant_id') != original.get('variant_id') or
                    not rendered['pixel_hash'] or rendered['building_levels'] != original[levels] or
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
    parser.add_argument('--variants', type=Path, help='same variant pack as the measured CSV')
    parser.add_argument('--include-late', action='store_true',
                        help='also check every frame over the 120 Hz budget in a --timeline CSV')
    args = parser.parse_args()
    with args.csv.open(newline='') as source:
        reader = csv.DictReader(source)
        paced = 'pace_hz' in (reader.fieldnames or ())
        if args.hz is not None and (paced or not 3 <= args.hz <= 120):
            parser.error('--hz requires an unpaced CSV and a rate between 3 and 120')
        run = summarize(reader, True, paced)
        profile = verify_pack(args.town, args.variants) if args.variants else None
        if run.get('variant_id') != (profile and profile['id']):
            parser.error('--variants must match the measured CSV')
        if args.include_late and 'timeline' not in run:
            parser.error('--include-late requires a --timeline CSV')
        source.seek(0)
        frames = select_frames(csv.DictReader(source), include_late=args.include_late)
        if args.include_late:
            budget = 'target_to_end_ms' if paced else 'gpu_interval_ms'
            count = sum(row['over_120'] for row in frames)
            if count != run['timeline']['all'][budget]['over_120']:
                raise ValueError('late-frame count differs from timeline')
            print(count, 'late frames included in', len(frames), 'checks')
    hz = 120 if paced else args.hz or 3
    command = [args.build / 'alloy3d_town_bench', args.build / 'shaders/shaders.metallib',
               args.town / 'assets/town.json', '--district', '8', '--hz', str(hz),
               '--verify', '--world-shadows']
    if args.variants:
        command.extend(('--variants', args.variants))
    if 'sweep' in run:
        command.append('--double-sweep' if 'revisit' in run else '--sweep')
    args.out.mkdir(parents=True)
    # Complete one run before starting the other. Do not time either replay.
    shown = list(replay(command, args.out, frames, 'building_levels', reference=True))
    if args.include_late or 'occlusion' in run or 'shared_positions' in run:
        # Compare the rendering options at the actual LOD before checking loading delays.
        selected = args.out / 'selected'
        selected.mkdir()
        images = replay(command, selected, frames, 'building_levels',
                        occlusion='occlusion' in run, share_positions='shared_positions' in run)
        for i, actual in enumerate(images):
            if actual != shown[i]:
                raise ValueError(f"rendering options changed the image at frame {frames[i]['frame']}")
        print(len(shown), 'images matched at the displayed LOD with the selected rendering options')
    wanted = list(replay(command, args.out, frames, 'requested_levels', reference=True))
    changed = 0
    with (args.out / 'comparison.csv').open('x', newline='') as output:
        writer = csv.writer(output)
        extra = ('over_120',) if args.include_late else ()
        writer.writerow(('index', 'frame', 'sample', 'time_s', 'area', 'lod_diff', 'pixel_diff',
                         *extra))
        for i, row in enumerate(frames):
            lag = row['building_levels'] != row['requested_levels']
            different = shown[i] != wanted[i]
            if different and not lag:
                raise ValueError(f"same LOD produced different images at frame {row['frame']}")
            changed += different
            writer.writerow((i, row['frame'], row['sample'], row['time_s'], row['area'],
                             int(lag), int(different), *(row[k] for k in extra)))
    print(run['frames'], 'frames,', run['lag_frames'], 'LOD mismatches,', changed, 'image mismatches')


if __name__ == '__main__':
    main()
