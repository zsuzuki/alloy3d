"""Offline checks. No window, Metal device or city checkout required."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import display_check as check
import display_walk


def samples(*times):
    return [dict(frame=i + 61, visible=1, target_ms=100 + 16 * i, begin_ms=90 + 16 * i,
                 deadline_ms=95 + 16 * i, host_interval_ms=16, host_ms=1, gpu_ms=.1, presented_ms=t)
            for i, t in enumerate(times)]


class DisplayCheck(unittest.TestCase):
    def test_skipped_and_delayed(self):
        rows = samples(116, 0, 149, 182)
        check.intervals(rows, 100)
        stats = check.summarize(rows, 25)
        self.assertEqual(stats['late_frames'], [63, 64])
        self.assertEqual(stats['gap_spacing_frames'], [1])
        self.assertEqual(stats['gap_spacing_s'], [.016])
        self.assertEqual(stats['skipped'], [62])
        self.assertEqual(stats['timings']['present_interval_ms']['median'], 33)
        self.assertEqual(check.summarize(rows, 41)['late'], 0)

    def test_thresholds(self):
        rows = samples(125, 166, 208)
        check.intervals(rows, 100)
        self.assertEqual(check.summarize(rows, 25)['late_frames'], [62, 63])
        self.assertEqual(check.summarize(rows, 41)['late_frames'], [63])

    def test_partial_report(self):
        rows = samples(116, 149)
        check.intervals(rows, 100)
        stats = check.summarize(rows, 25)
        stats.update(screen=60, chrome=['不明', '不明'])
        results = dict(start='test', macOS='test', requested=['clear', 'usual'],
                       cases=dict(clear=stats, usual=dict(error='missing city')))
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            self.assertIn('有効 1/2条件', check.report(out, results))
            self.assertIn('missing city', (out/'report.md').read_text())
            self.assertEqual(json.loads((out/'summary.json').read_text()), results)
            del results['cases']['clear']
            self.assertIn('集計不可', check.report(out, results))

    def test_invalid_run(self):
        for change in [dict(presented_ms=x) for x in ('', -1, 90, 'nan', 0)] + [
                dict(visible=0), dict(gpu_ms=0), dict(frame=64)]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                rows = samples(0, 133)
                rows[1].update(change)
                check.intervals(rows, 100)

    def test_walk(self):
        plan = display_walk.plan('city', 'out')
        self.assertTrue(plan['nativeTiming'])
        self.assertFalse(plan['audio'])
        steps = plan['steps']
        self.assertEqual(len(steps), 18)
        self.assertEqual(sum(s['frames'] for s in steps[1:-1]), 2126)
        self.assertEqual(steps[2:7], steps[12:17])
        with self.assertRaises(ValueError):
            display_walk.instrument('main.mm', 'unexpected host version')


if __name__ == '__main__':
    unittest.main()
