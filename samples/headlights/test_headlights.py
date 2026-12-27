"""CPU-only fixtures. Run without access to vehicles, model weights, Core ML or Metal."""
import json
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest

import numpy as np
from scipy.spatial.transform import Rotation

import cab
import prepare as p
import quality
from metrics import validate
from report import delay
from run import HOLD, LEAD


class Headlights(unittest.TestCase):
    def test_light_curve_centroid(self):
        pulse = np.zeros(p.TICKS)
        pulse[100:103] = [1, 3, 1]
        offset = delay({'ane-120-sync': pulse, 'late': np.roll(pulse, 1)*.5,
                        'early': np.roll(pulse, -2), 'same': pulse*1.7})
        self.assertAlmostEqual(offset['late'], 1000/p.HZ)
        self.assertAlmostEqual(offset['early'], -2000/p.HZ)
        self.assertAlmostEqual(offset['same'], 0)

    def test_parallel_spot_pair(self):
        blob = p.lamps()
        magic, version, length, size = struct.unpack_from('<4sIII', blob)
        self.assertEqual((magic, version, length), (b'glTF', 2, len(blob)))
        doc = json.loads(blob[20:20+size])
        lamps = doc['extensions']['KHR_lights_punctual']['lights']
        self.assertEqual(len(lamps), 2)
        xs = np.array([p.START, -21., -38.75])
        frames = p.states(xs)
        np.testing.assert_allclose(frames[:, 0, 0], (xs-p.START)*p.SCALE)
        for x, frame in zip(xs, frames):
            np.testing.assert_array_equal(frame[0, 1:], [2, -5, -5])
            for i, lamp in enumerate(lamps):
                node = doc['nodes'][i+1]
                spot = lamp['spot']
                axis = Rotation.from_quat(node['rotation']).apply([0, 0, -1])
                pos, power = frame[1+2*i:3+2*i]
                np.testing.assert_allclose(axis, frame[5, :3], atol=1.e-6)
                a, b = (np.cos(spot[k+'ConeAngle']) for k in ('outer', 'inner'))
                np.testing.assert_allclose(frame[5, 3], a)
                np.testing.assert_allclose(frame[6, 0], 1/(b-a))
                np.testing.assert_allclose(pos[:3]/p.SCALE+p.ORIGIN,
                                           np.array(node['translation'])+[x, 0, 0], atol=2.e-6)
                self.assertAlmostEqual(pos[3]/p.SCALE, lamp['range'])
                np.testing.assert_allclose(power[:3]/p.SCALE**2,
                                           np.array(lamp['color'])*lamp['intensity']*.001)

    def test_yield_and_restart(self):
        x = p.crossing()
        self.assertEqual(len(x), 480)
        self.assertAlmostEqual(x[300], -23.48, places=3)
        self.assertEqual(x[299], x[300])
        self.assertTrue((np.diff(x)<=0).all())
        np.testing.assert_allclose(np.diff(x[300:])*p.HZ, -10)
        self.assertLess(np.abs(np.diff(x[:301], n=2)).max()*p.HZ, 2.)
        self.assertGreater(abs(x[301]-x[300])*p.HZ, 2.)

    def test_positions_and_moment_slab(self):
        data = np.zeros((1, 6, 12, 32, 32), 'f')
        data[0, :, 1, 10, 17] = quality.GAIN*np.array([1, .5, .2, -1, 0., 1])
        a = quality.pack(data)
        np.testing.assert_array_equal(a[0, 0, 10, 1, 17], [255, 128, 51, 0])
        np.testing.assert_array_equal(a[0, 1, 10, 1, 17], [1, 128, 255, 0])
        with TemporaryDirectory() as folder:
            file = Path(folder)/'grid.bin'
            a.tofile(file)
            b = quality.grid(file, 1)
            np.testing.assert_allclose(b, data[:, :3], atol=quality.GAIN/510+1e-7)
            self.assertGreater(quality.pulse(b)[0], 0.)
            with self.assertRaises(ValueError):
                quality.grid(file)

    def test_delay_audit(self):
        # A perfect one-frame pipeline. The current frame is never available on the worker.
        names = 'tick x lo hi q at source_age_ms draws render_gpu_ms frame_ms wake_ms complete_ms'
        f = np.zeros(p.TICKS, [(n, 'd') for n in names.split()])
        jobs = np.zeros(p.TICKS+1, [(n, 'd') for n in ('tick', 'x', 'predict_ms')])
        f['tick'] = np.arange(p.TICKS)
        f['x'] = p.START-f['tick']/12.
        f['lo'] = f['hi'] = f['tick']-1
        f['q'] = 256
        f['draws'] = f['render_gpu_ms'] = jobs['predict_ms'] = 1.
        f['source_age_ms'] = 1000./p.HZ
        jobs['tick'] = np.arange(-1, p.TICKS)
        for mode in (LEAD[0], HOLD[0]):
            jobs['x'] = p.START-np.maximum(0, jobs['tick']+(mode==LEAD[0]))/12.
            f['at'] = jobs['x'][:-1]
            self.assertEqual(validate(f, jobs, mode, False), 0)
        f['hi'][18] += 1
        with self.assertRaises(ValueError):
            validate(f, jobs, HOLD[0], False)

    def test_surface_coordinates_and_moment(self):
        xyz = np.array([[[-30., 1., 4.25], [-60., 1., 4.25]]])
        normal = np.array([[[-1., 0., 0.], [-1., 0., 0.]]])
        grid = np.zeros((1, 2, 32, 12, 32, 4), 'u1')
        grid[:, 0, ..., :3] = 255
        grid[:, 1, ..., :3] = 128
        np.testing.assert_allclose(cab.interpolate(grid, xyz, normal), [[quality.GAIN, 0]])
        grid[:, 1, ..., 0] = 1
        np.testing.assert_allclose(cab.interpolate(grid, xyz, normal), [[3*quality.GAIN, 0]])
        grid[:, 1, ..., 0] = 255
        np.testing.assert_array_equal(cab.interpolate(grid, xyz, normal), [[0, 0]])
        rays = cab.primary(np.array([p.START, p.START-1.]))
        np.testing.assert_allclose(rays[0, :, 0, 0]-rays[1, :, 0, 0], p.SCALE)
        np.testing.assert_array_equal(rays[..., 1, 0], 1.)


if __name__ == '__main__':
    unittest.main()
