"""Opt-in, asset-independent checks for the probe experiment. Use the training interpreter."""
from hashlib import sha256
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import numpy as np
import torch

import assess
import extract
import motion
import states
import train


class Rooms(unittest.TestCase):
    def test_split_and_switches(self):
        self.assertFalse(set(extract.TRAIN) & set(extract.TEST))
        self.assertEqual((len(set(extract.TRAIN)), len(set(extract.TEST))), (13, 3))
        self.assertTrue(set(states.VALIDATION) <= set(extract.TRAIN))
        lamp = dict(position=[.5, 2.5, -2.3], intensity=180, radius=4, color=[.75, 1, .5])
        def examples(n, train_mode):
            return list(states.settings('test', {'lamps': [lamp]*n}, train_mode))
        self.assertEqual(len(examples(1, True)), 32)
        self.assertEqual(len(examples(2, False)), 18)
        rows = examples(3, False)
        self.assertEqual(len(rows), 36)
        for i in range(9):
            main, candle, both, dark = rows[4*i:4*i+4]
            self.assertEqual(main[2]+candle[2], both[2])
            self.assertEqual(dark[2], [])
            self.assertEqual([e[1] for e in rows[4*i:4*i+4]], [i/8]*4)

    def test_features_and_moments(self):
        x = np.zeros((1, 24, 12, 32, 32), 'f')
        x[:, 0] = np.arange(12)[:, None, None]
        x[:, 1] = 12
        y = np.random.default_rng(21).random((1, 6, 12, 32, 32), dtype='f')
        y[:, 3:] -= .5
        np.testing.assert_allclose(train.decode(train.encode(y)), y, atol=1e-6)
        a, b = train.slabs(x, y)
        np.testing.assert_array_equal(a[0, :4, 0, 0], [0, 0, 1, 2])
        np.testing.assert_array_equal(a[5, :4, 0, 0], [9, 10, 11, 11])
        self.assertTrue(np.all(a[:, 4:8] == 12))
        code = b.reshape(1, 6, 6, 2, 32, 32).transpose(0, 2, 1, 3, 4, 5).reshape(y.shape)
        np.testing.assert_array_equal(code, train.encode(y))

    def test_rigid_transforms(self):
        for channels, output, depth in ((16, False, 4), (24, False, 4), (6, True, 2)):
            x = torch.arange(channels*depth*9).float().reshape(1, channels*depth, 3, 3)
            def transform(value, rotation):
                params = train.transforms(channels, output, rotation)
                return train.augment(value, rotation, [torch.tensor(v) for v in params])
            for t in range(8):
                undo = t if not t & 1 else (t & 1) | ((t & 2) << 1) | ((t & 4) >> 1)
                self.assertTrue(torch.equal(transform(transform(x, t), undo), x))
            if not output:
                # A +X surface on the right becomes a -Z surface at the top.
                z = transform(x, 5)
                self.assertEqual(z[0, 5*4, 0, 1], x[0, 0, 1, 2])
                self.assertEqual(z[0, 14*4, 0, 1], -x[0, 12*4, 1, 2])

    def test_measurement(self):
        masks = assess.regions([-3.5, -8])
        self.assertFalse(np.any(masks['outside'] & masks['room']))
        self.assertTrue(all(mask.any() for mask in masks.values()))
        x = np.ones((9, 6, 12, 32, 32), 'f')[:, :, masks['entry']]
        self.assertEqual(assess.metrics(x, x)['relative_l1'], 0)
        self.assertEqual(assess.metrics(x*0, x)['relative_l1'], 1)

    def test_paced_door(self):
        full, held = motion.motion_indices(12)
        self.assertEqual((full[0], full[60], full[-1]), (0, 60, 1))
        self.assertEqual((held[59], held[60], held[-1]), (48, 60, 12))
        np.testing.assert_array_equal(full[::12], held[::12])
        self.assertEqual(int(abs(full-held).max()), 11)
        np.testing.assert_array_equal(motion.motion_indices(1)[1], full)

    def test_freeze_rejects_changed_or_leaked_fit(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            for model in assess.NETWORKS:
                d = root/'models'/model
                (d/'Room.mlmodelc').mkdir(parents=True)
                (d/'Room.mlpackage').mkdir()
                (d/'Room.mlpackage/Manifest.json').write_text('{}')
                (d/'weights.npz').write_bytes(b'initial')
                training = dict(model=model, train=sorted(extract.TRAIN), validation=[],
                                history=[dict(step=4000)], weights_sha256=sha256(b'initial').hexdigest())
                (d/'training.json').write_text(json.dumps(training))
            hashes = assess.frozen(root)
            (d/'Room.mlpackage/Manifest.json').write_text('{"changed":true}')
            self.assertNotEqual(hashes, assess.frozen(root))
            (d/'weights.npz').write_bytes(b'altered')
            with self.assertRaisesRegex(ValueError, 'weights changed'):
                assess.frozen(root)
            (d/'weights.npz').write_bytes(b'initial')
            training['train'].append('court202')
            (d/'training.json').write_text(json.dumps(training))
            with self.assertRaisesRegex(ValueError, 'full fits'):
                assess.frozen(root)


if __name__ == '__main__':
    unittest.main()
