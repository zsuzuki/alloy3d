#!/usr/bin/env python3
"""Summarize Alloy3D frame profiles. Accept older CSVs without presentation data."""
import argparse
import csv
import json
import math
from pathlib import Path
from statistics import median


TIMINGS = ('interval_ms', 'present_interval_ms', 'inflight_wait_ms', 'setup_ms', 'game_ms',
           'drawable_wait_ms', 'encode_ms', 'gpu_ms', 'driver_ms', 'commit_call_ms',
           'commit_to_driver_ms', 'commit_to_gpu_ms', 'post_commit_gap_ms', 'after_scheduling_ms',
           'frame_to_gpu_end_ms', 'gpu_interval_ms')


def distribution(values):
    values = sorted(values)
    size = len(values)
    if not size:
        return None
    return dict(count=size, median=median(values), p95=values[math.ceil(size * .95) - 1],
                p99=values[math.ceil(size * .99) - 1], maximum=values[-1],
                over_120=sum(x > 1000 / 120 for x in values),
                over_60=sum(x > 1000 / 60 for x in values))


def summarize(reader, skip):
    rows = sorted((r for r in reader if int(r['frame']) > skip), key=lambda r: int(r['frame']))
    if not rows:
        raise ValueError('no frames after warm-up')
    valid = [r for r in rows if r['rendered'] == '1' and r['completed'] == '1']
    result = dict(frames=len(rows), rendered_completed=len(valid),
                  preferred_fps=sorted({int(r['preferred_fps']) for r in rows if r.get('preferred_fps')}),
                  screen_max_fps=sorted({int(r['screen_max_fps']) for r in rows if r.get('screen_max_fps')}))
    if 'window_visible' in rows[0]:
        result['window_hidden'] = sum(r['window_visible'] == '0' for r in rows)
    if 'presented_ms' in rows[0]:
        shown = [int(r['frame']) for r in valid if r['presented_ms'] and float(r['presented_ms']) > 0]
        result['presentation_count'] = len(shown)
        result['presentation_range'] = [shown[0], shown[-1]] if shown else []
        result['presentation_skips'] = sum(float(r['presented_ms']) == 0 for r in valid if r['presented_ms'])
        result['presentation_unknown'] = sum(not r['presented_ms'] for r in valid)
    for key in TIMINGS:
        # Callback intervals include failed drawables. GPU/CPU work is compared
        # only on submitted, successfully completed frames.
        source = rows if key == 'interval_ms' else valid
        times = [float(r[key]) for r in source if r.get(key)]
        if key in ('interval_ms', 'present_interval_ms'):
            times = [x for x in times if x > 0]
        result[key] = distribution(times)
        if key == 'present_interval_ms':
            result['present_fps'] = len(times) * 1000 / sum(times) if times else None
            # A tiny difference between nominal and actual refresh must not
            # turn every 16.667 ms interval into a suspected missed refresh.
            result['gaps_over_25ms'] = sum(x > 25 for x in times) if times else None
            result['gaps_over_12_5ms'] = sum(x > 12.5 for x in times) if times else None
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('files', nargs='+', type=Path)
    parser.add_argument('--skip', type=int, default=60, help='ignore frame numbers 1..N')
    parser.add_argument('--json', action='store_true')
    args = parser.parse_args()
    if args.skip < 0:
        parser.error('--skip must be non-negative')
    reports = {}
    for file in args.files:
        try:
            with file.open(newline='') as stream:
                reports[str(file)] = summarize(csv.DictReader(stream), args.skip)
        except (OSError, ValueError, KeyError, TypeError) as error:
            parser.error(f'{file}: {error}')
    if args.json:
        print(json.dumps(reports, indent=2, allow_nan=False))
        return
    for file, report in reports.items():
        fps = report['present_fps']
        print(f"{file}: {report['rendered_completed']}/{report['frames']} complete, "
              f"preferred={report['preferred_fps']} screen_max={report['screen_max_fps']} "
              f"window_hidden={report.get('window_hidden', '-')}")
        print(f"presented={report.get('presentation_count', '-')}/{report['rendered_completed']} "
              f"range={report.get('presentation_range', [])} "
              f"skipped={report.get('presentation_skips', '-')} unknown={report.get('presentation_unknown', '-')} "
              f"observed_interval_fps={round(fps, 2) if fps else '-'}")
        if fps:
            print(f"presentation gaps: >12.5ms={report['gaps_over_12_5ms']} >25ms={report['gaps_over_25ms']}")
        print('metric                count   median      p95      p99      max  >8.33ms >16.67ms')
        for key in TIMINGS:
            if report[key]:
                print(f'{key:21s}' + ('{count:6d} {median:8.3f} {p95:8.3f} {p99:8.3f} '
                                      '{maximum:8.3f} {over_120:8d} {over_60:8d}').format(**report[key]))


if __name__ == '__main__':
    main()
