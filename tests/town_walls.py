"""Offline occluders and performance controls without AlloyModel or a GPU."""
import sys
import unittest

sys.path.insert(0, sys.argv.pop(1))
from author_walls import panels, wall_faces
from measure_walls import compare


class Walls(unittest.TestCase):
    def test_door_and_window(self):
        triangles = []
        holes = {(1, 0), (1, 1), (3, 1)}
        for x in range(5):
            for y in range(3):
                if (x, y) not in holes:
                    a, b, c, d = (x, y), (x+1, y), (x+1, y+1), (x, y+1)
                    triangles.extend([[a, b, c], [a, c, d]])
        rects = list(panels(triangles))
        self.assertEqual(rects, list(panels([t[1:]+t[:1] for t in reversed(triangles)])))
        for a, b, low, high in rects:
            for x, y in holes:
                self.assertTrue(b < x or x+1 < a or high < y or y+1 < low)
        self.assertIn((.002, .998, .002, 2.998), rects)
        self.assertIn((.002, 4.998, 2.002, 2.998), rects)
        self.assertIn((2.002, 4.998, .002, .998), rects)

    def test_sloped_edge(self):
        # One side of an arched opening slopes outwards above the spring line.
        a, b, c, d = (0, 0), (1, 0), (2, 1), (0, 1)
        self.assertEqual(list(panels([[a, b, c], [c, d, a]])), [(.002, .998, .002, .998)])
        with self.assertRaises(ValueError):
            list(panels([[a, b, c]] * 3))

    def test_both_faces_and_winding(self):
        points = [(x, y, z) for z in (-.1, .1) for x, y in ((0, 0), (2, 0), (2, 3), (0, 3))]
        indices = [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7]
        for axis in (2, 0):
            solid = points if axis == 2 else [(z, y, -x) for x, y, z in points]
            faces = list(wall_faces(solid, indices))
            self.assertEqual(len(faces), 2)
            for (p, q, r, s), plane in zip(faces, (-.1, .1)):
                self.assertEqual({v[axis] for v in (p, q, r, s)}, {plane})
                self.assertGreater((q[2-axis]-p[2-axis])*(r[1]-p[1])*(axis-1)*plane, 0)
            with self.assertRaises(ValueError):
                list(wall_faces(solid, indices[:6]))
            with self.assertRaises(ValueError):
                list(wall_faces(solid, indices[::-1]))

    def test_controls(self):
        runs = dict(off=[(4, 0, 5)], current=[(4, 1, 4)], authored=[(4, 2, 3)], both=[(4, 3, 2)])
        compare(runs)
        with self.assertRaises(ValueError):
            compare(dict(runs, both=runs['current']))
        with self.assertRaises(ValueError):
            compare({k: runs['off'] * 1440 + v for k, v in runs.items()})


if __name__ == '__main__':
    unittest.main()
