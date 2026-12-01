import unittest
from pathlib import Path

import crossing_steps
import road_steps

STEP = crossing_steps.STEP


def profile(*pieces):
    """Heights every STEP metres: each piece is (metres, grade)."""
    import numpy as np

    heights = [100.0]
    for metres, grade in pieces:
        for _ in range(int(metres / STEP)):
            heights.append(heights[-1] + grade * STEP)
    heights = np.array(heights)
    return STEP * np.arange(len(heights)), heights


def judged(positions, heights, opened=None):
    import numpy as np

    cores = road_steps.cores_of(road_steps.steep_windows(heights, np.zeros(len(heights), dtype=bool)))
    return cores, [road_steps.judge(positions, heights, opened, core, cores) for core in cores]


class RoadStepTests(unittest.TestCase):
    def test_a_pit_between_two_rims_is_one_stretch_on_a_plausible_line(self):
        positions, heights = profile((200, 0.02), (20, -1.0), (20, 0), (20, 1.0), (200, 0.02))
        cores, results = judged(positions, heights)
        self.assertEqual(len(cores), 1)
        own = results[0]["own"]
        self.assertEqual(own["shape"], "dip")
        self.assertLessEqual(own["lineGrade"], 0.03)
        self.assertGreaterEqual(own["below"], 19)
        self.assertEqual(road_steps.pick(results[0], "line", 150), "own")
        # Its line climbs 2%, under Valhalla's clamp: nothing real is lost.
        self.assertEqual(own["hiddenRise"], 0.0)

    def test_a_slot_along_the_road_is_joined_from_its_two_walls(self):
        positions, heights = profile((200, 0), (40, -1.0), (300, 0), (40, 1.0), (200, 0))
        cores, results = judged(positions, heights)
        self.assertEqual(len(cores), 2)
        for result in results:
            # Each wall alone is a step no line makes plausible.
            self.assertGreater(result["own"]["lineGrade"], 0.2)
            joined = result["joined"]
            self.assertEqual(joined["shape"], "dip")
            # The walls, the floor between them and the steep windows that begin before each wall.
            self.assertTrue(380 <= joined["length"] <= 430, joined)
            self.assertLessEqual(joined["lineGrade"], 0.01)
            self.assertEqual(road_steps.pick(result, "line", 300), None)
            self.assertEqual(road_steps.pick(result, "line", 600), "joined")

    def test_one_wall_with_no_other_within_reach_is_left(self):
        positions, heights = profile((200, 0), (40, -1.0), (1200, 0))
        _, results = judged(positions, heights)
        self.assertEqual(len(results), 1)
        self.assertIsNone(results[0]["joined"])
        self.assertIsNone(road_steps.pick(results[0], "line", 1000))

    def test_a_steep_street_is_left_alone(self):
        # 31% for a block between two level crossings, as San Francisco has them.
        positions, heights = profile((100, 0), (120, 0.31), (100, 0))
        _, results = judged(positions, heights)
        self.assertEqual(len(results), 1)
        self.assertGreater(results[0]["own"]["lineGrade"], 0.3)
        self.assertIsNone(road_steps.pick(results[0], "line", 1000))

    def test_a_hill_is_not_joined_across_its_top(self):
        # Up a 31% block and down another: the road lies over the line between the hill's feet, so it is no dip.
        positions, heights = profile((100, 0), (120, 0.31), (60, 0), (120, -0.31), (100, 0))
        _, results = judged(positions, heights)
        self.assertEqual(len(results), 2)
        for result in results:
            self.assertIsNone(result["joined"])
            self.assertIsNone(road_steps.pick(result, "line", 1000))

    def test_a_stretch_ends_on_ground_a_road_can_have(self):
        # 25% either side of a wall: the ends move out to where the next 30 m read 20% or less.
        positions, heights = profile((100, 0), (60, -0.25), (30, -0.6), (60, -0.25), (100, 0))
        cores, results = judged(positions, heights)
        own = results[0]["own"]
        self.assertGreater(own["length"], positions[cores[0][1]] - positions[cores[0][0]])
        self.assertFalse(own["open"])
        self.assertGreater(own["lineGrade"], 0.2)

    def test_a_stretch_that_reaches_the_profiles_end_is_open_and_never_taken(self):
        positions, heights = profile((20, 0), (40, -1.0), (200, 0), (40, 1.0), (10, 0))
        _, results = judged(positions, heights)
        self.assertTrue(any((result["joined"] or result["own"])["open"] for result in results))
        for result in results:
            measured = result["joined"] or result["own"]
            if measured["open"]:
                self.assertFalse(road_steps.passes(measured, "line", 1000))

    def test_the_opened_reference_takes_a_step_and_says_what_it_hides(self):
        import numpy as np

        positions, heights = profile((200, 0), (40, 0.5), (200, 0))
        opened = np.interp(positions, [0, positions[-1]], [100, 120])
        _, results = judged(positions, heights, opened)
        own = results[0]["own"]
        self.assertLessEqual(own["openedGrade"], 0.06)
        self.assertEqual(road_steps.pick(results[0], "opened", 300), "own")
        self.assertIsNone(road_steps.pick(results[0], "line", 300))
        self.assertIsNone(road_steps.pick(results[0], "both", 300))
        # 20 m over the stretch, of which Valhalla's 3% keeps a little.
        self.assertGreater(own["hiddenRise"], 15)

    def test_a_line_cap_leaves_a_stretch_that_climbs(self):
        positions, heights = profile((200, 0.12), (20, -1.0), (20, 0.12), (20, 1.24), (200, 0.12))
        _, results = judged(positions, heights)
        own = results[0]["own"]
        self.assertTrue(0.1 < own["lineGrade"] <= 0.2, own)
        self.assertEqual(road_steps.pick(results[0], "line", 300), "own")
        self.assertIsNone(road_steps.pick(results[0], "line", 300, line_cap=0.06))

    def test_windows_wholly_on_a_bridge_are_not_steep(self):
        import numpy as np

        _, heights = profile((100, 0), (60, 0.5), (100, 0))
        marked = np.zeros(len(heights), dtype=bool)
        marked[18:36] = True
        self.assertTrue(road_steps.steep_windows(heights, np.zeros(len(heights), dtype=bool)).any())
        self.assertFalse(road_steps.steep_windows(heights, marked)[20:28].any())

    def test_rules_are_parsed_and_refused(self):
        self.assertEqual(road_steps.parse_rule("line:600"), {"mode": "line", "cap": 600.0, "lineCap": None})
        self.assertEqual(road_steps.parse_rule("both:300:0.06"), {"mode": "both", "cap": 300.0, "lineCap": 0.06})
        for text in ("line", "hull:300", "line:5000", "line:300:0.5", "line:0"):
            with self.assertRaises(ValueError, msg=text):
                road_steps.parse_rule(text)

    def test_public_paved_roads_only(self):
        road = {"group": "minor", "surface": "paved", "bridge": False, "tunnel": False, "ford": False}
        self.assertTrue(road_steps.eligible(road))
        for change in ({"group": "track"}, {"group": "service"}, {"surface": "unpaved"}, {"bridge": True},
                       {"tunnel": True}, {"ford": True}):
            self.assertFalse(road_steps.eligible({**road, **change}), change)

    def test_it_keeps_to_python_3_10(self):
        # The crossings stage runs it in the map-platform image, which has Python 3.10.
        text = Path(road_steps.__file__).read_text()
        self.assertFalse("hashlib.file_digest" in text)
        __import__("ast").parse(text, "road_steps.py", feature_version=(3, 10))


if __name__ == "__main__":
    unittest.main()
