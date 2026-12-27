"""Validate visibility, controls and route metadata without external GLBs."""
import sys
import unittest

sys.path.insert(0, sys.argv.pop(1))
from measure_walls import AREAS, CITY_AREAS, check, compare, scenes, summarize


class Walls(unittest.TestCase):
    def test_inputs(self):
        self.assertEqual(scenes(dict(clock={}, inn={})), (('clock', 'inn'), AREAS))
        self.assertEqual(scenes(dict(clock={}, inn={}, detail={}))[0][-1], 'detail')
        pairs = {f'{k}{i}': dict(sidecar_sha256=str(i))
                 for k in ('plain', 'tiled') for i in range(8)}
        self.assertEqual(scenes(pairs), (('plain', 'tiled'), CITY_AREAS))
        pairs['tiled7']['sidecar_sha256'] = 'wrong'
        with self.assertRaises(ValueError):
            scenes(pairs)
        with self.assertRaises(ValueError):
            scenes({})

    def test_routes(self):
        for city, areas, frames, count in [(False, AREAS, 360, 216), (True, CITY_AREAS, 160, 1600)]:
            rows = [dict(frame=i, area=areas[i//frames], shadows=0,
                         candidates=count, hidden=int(i < 4*frames), draws=25,
                         cpu_ms=1, gpu_ms=2, interval_ms=3, selection_ms=.1)
                    for i in range(frames*5)]
            expected = {}
            check(rows, 'current', expected, city)
            self.assertEqual(summarize(rows)['hidden'], 4*frames)
            for i, field, value in [(0, 'shadows', 1), (0, 'hidden', 2), (-1, 'hidden', 1),
                                    (0, 'candidates', count+1), (frames, 'area', 'street')]:
                modified = rows.copy()
                modified[i] = dict(rows[i], **{field: value})
                with self.assertRaises(ValueError):
                    check(modified, 'current', expected, city)
            with self.assertRaises(ValueError):
                check(rows, 'off', {}, city)
            with self.assertRaises(ValueError):
                check(rows[:-1], 'current', {}, city)

    def test_controls(self):
        runs = dict(off=[(4, 0, 5)], current=[(4, 1, 4)], authored=[(4, 2, 3)], both=[(4, 3, 2)])
        compare(runs)
        with self.assertRaises(ValueError):
            compare(dict(runs, both=runs['current']))
        with self.assertRaises(ValueError):
            compare({k: runs['off'] * 1440 + v for k, v in runs.items()})

    def test_skip_only_on_lookup(self):
        base, busy = (20, 0, 12), (20, 4, 8)
        adaptive = [busy]*320 + [base]*160 + [busy]*160 + [base]*160
        runs = dict(off=[base]*800, current=[busy]*640 + [base]*160,
                    authored=[busy]*640 + [base]*160, adaptive=adaptive)
        compare(runs, city=True)
        adaptive[400] = busy
        with self.assertRaises(ValueError):
            compare(runs, city=True)


if __name__ == '__main__':
    unittest.main()
