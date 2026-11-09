import struct
import unittest
import zlib

import numpy as np

from map_platform.terrain_preview import NO_SHADE, SIDE, encode_shade, shade_from_halo


class TerrainPreviewTests(unittest.TestCase):
    def test_nodata_is_not_turned_into_shadow(self):
        halo = np.ones((SIDE + 2, SIDE + 2), dtype=float)
        halo[11, 11] = np.nan
        shade = shade_from_halo(halo, 0)
        self.assertEqual(shade[10, 10], NO_SHADE)
        self.assertEqual(shade[0, 0], round(254 / np.sqrt(2)))
        self.assertEqual(np.count_nonzero(shade == NO_SHADE), 9)

    def test_shared_nodes_use_identical_relief(self):
        cols = np.arange(2 * SIDE + 1)
        heights = np.broadcast_to(np.sin(cols / 12) * 200, (SIDE + 2, cols.size))
        left = shade_from_halo(heights[:, :SIDE + 2], 0)
        right = shade_from_halo(heights[:, SIDE - 1:], 0)
        np.testing.assert_array_equal(left[:, -1], right[:, 0])
        self.assertGreater(len(np.unique(left)), 16)
        data = encode_shade(-2, 0, left.tobytes())
        self.assertEqual(data[:4], b"FMH1")
        self.assertEqual(struct.unpack_from("<iiI", data, 4),
                         (-2, 0, zlib.crc32(data[16:])))
