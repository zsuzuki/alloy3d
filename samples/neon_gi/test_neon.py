"""Small CPU-only checks. No street GLB, training environment or Metal required."""
import json
import struct
from types import SimpleNamespace
import unittest

import numpy as np

import demo
import fields
import prepare
import report


class Neon(unittest.TestCase):
    def test_circuits_match_glb_and_both_volumes(self):
        fixture = prepare.light_model(SimpleNamespace(lights={}))
        magic, version, length, size = struct.unpack_from('<4sIII', fixture)
        self.assertEqual((magic, version, length), (b'glTF', 2, len(fixture)))
        doc = json.loads(fixture[20:20+size])
        lights = doc['extensions']['KHR_lights_punctual']['lights']
        self.assertEqual(len(lights), 4)
        for y in prepare.LAYERS.values():
            frames = prepare.frames(y)
            white = prepare.frames(y, white=True)
            np.testing.assert_array_equal(frames[:, 0], [[0, 2, -5, -5]]*2)
            for i, lamp in enumerate(lights):
                self.assertEqual(lamp['type'], 'point')
                j, k = divmod(i, 2)
                pos, power = frames[j, 1+2*k:3+2*k]
                world = pos[:3]/prepare.SCALE+prepare.ORIGIN+[0, y, 0]
                np.testing.assert_allclose(world, doc['nodes'][1+i]['translation'], atol=1e-5)
                self.assertAlmostEqual(pos[3]/prepare.SCALE, lamp['range'], places=5)
                np.testing.assert_allclose(power[:3], white[j, 2+2*k, :3]*lamp['color'])
                np.testing.assert_allclose(power[:3]/prepare.SCALE**2,
                                           np.array(lamp['color'])*lamp['intensity']*.001)

    def test_y_overlap_and_texture_order(self):
        low = np.zeros((2, 6, 12, 32, 32), 'f')
        high = low.copy()
        low[0, 0, 11, 7, 4] = .50
        high[0, 0, 0, 7, 4] = 1
        high[1, 4, 2, 8, 9] = -.25
        low[1, 1, 0, 5, 8] = 1
        low[1, 1, 0, 0, 4] = 1
        packed = fields.basis(fields.join(low, high))
        self.assertEqual(packed.nbytes, 736*1024)
        self.assertEqual(packed[0, 0, 7, 11, 4, 0], .75)
        self.assertEqual(packed[1, 1, 8, 13, 9, 1], -.25)
        self.assertEqual(packed[1, 0, 5, 0, 8, 1], 1)
        self.assertEqual(np.count_nonzero(packed), 3)

    def test_neutral_light_chromaticity_and_moment(self):
        white = np.zeros((2, 6, 1, 1, 2), 'f')
        white[:, :, 0, 0, 0] = [1, 1, 1, -.1, .2, .3]
        tinted = fields.tint(white)
        self.assertTrue(np.isfinite(tinted).all())
        self.assertFalse(tinted[..., 1].any())
        for j, (_, color, _) in enumerate(prepare.CIRCUITS):
            lum = np.dot(color, [.2126, .7152, .0722])
            np.testing.assert_allclose(tinted[j, :3, 0, 0, 0], color)
            np.testing.assert_allclose(tinted[j, 3:, 0, 0, 0], np.array([-.1, .2, .3])*lum, rtol=2e-6)

    def test_loop_and_direct_control(self):
        samples = [demo.lamps(i/60) for i in range(60*demo.SECONDS)]
        self.assertTrue(set(demo.STATES.values()).issubset(samples))
        self.assertEqual(samples[0], samples[-1])
        self.assertTrue(all(0 <= value <= 1 for pair in samples for value in pair))
        self.assertTrue(any(0 < value < 1 for pair in samples for value in pair))
        direct = list(demo.timeline('direct', 60))
        reference = list(demo.timeline('reference', 60))
        self.assertEqual(len(direct), 1080)
        for a, b in zip(direct, reference, strict=True):
            self.assertEqual(a.split()[1:], b.split()[1:])

    def test_absolute_difference_uses_signed_arithmetic(self):
        a = np.array([[[0, 0, 0], [0, 5, 4], [255, 0, 0]]], 'u1')
        b = np.array([[[4, 0, 0], [0, 0, 0], [0, 0, 0]]], 'u1')
        self.assertEqual(report.compare(a, b), report.compare(b, a))
        self.assertEqual(report.compare(a, b)['changed'], 66.67)
        self.assertEqual(report.compare(a, b)['maximum'], 255)


if __name__ == '__main__':
    unittest.main()
