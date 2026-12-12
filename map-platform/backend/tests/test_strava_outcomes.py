import json
import unittest
from pathlib import Path

from map_platform.strava_outcomes import (
    KNOWN_FILE_PROBLEMS,
    MAXIMUM_ANSWER_BYTES,
    OUTCOMES,
    classify,
)

FIXTURE = (
    Path(__file__).resolve().parents[3]
    / "protocol" / "fixtures" / "strava-upload-outcomes-v1.json"
)


class StravaUploadOutcomeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))

    def test_every_shared_answer_means_the_same_on_the_server(self):
        self.assertEqual(self.fixture["schema"], 1)
        for case in self.fixture["cases"]:
            for place in ("post", "status"):
                with self.subTest(case=case["name"], place=place):
                    result = classify(place, case["httpStatus"], case["body"].encode("utf-8"))
                    self.assertEqual(
                        (result.outcome, result.activity_id, result.upload_id),
                        (
                            case[place]["outcome"], case[place]["activityId"],
                            case[place]["uploadId"],
                        ),
                    )

    def test_the_shared_answers_name_the_server_outcomes_and_file_problems(self):
        self.assertEqual(tuple(self.fixture["outcomes"]), OUTCOMES)
        self.assertEqual(tuple(self.fixture["knownFileProblems"]), KNOWN_FILE_PROBLEMS)
        used = {
            case[place]["outcome"]
            for case in self.fixture["cases"] for place in ("post", "status")
        }
        # fileUnreadable needs a known wording, and none is known yet.
        self.assertEqual(used, set(OUTCOMES) - {"fileUnreadable"})
        names = [case["name"] for case in self.fixture["cases"]]
        self.assertEqual(len(names), len(set(names)))

    def test_an_answer_carries_its_upload_id_as_text(self):
        result = classify(
            "post", 201,
            b'{"id": 9007199254740995, "error": null, "status": "Your activity is still being processed."}',
        )
        self.assertEqual((result.outcome, result.upload_id), ("beingConfirmed", "9007199254740995"))
        ready = classify(
            "status", 200,
            b'{"id": 5, "id_str": "5", "error": null, "activity_id": 9007199254740993}',
        )
        self.assertEqual(
            (ready.outcome, ready.activity_id, ready.upload_id),
            ("onStrava", "9007199254740993", "5"),
        )

    def test_an_oversized_or_strange_answer_is_unclear(self):
        oversized = b'{"activity_id": 5, "pad": "' + b"x" * MAXIMUM_ANSWER_BYTES + b'"}'
        self.assertEqual(classify("post", 200, oversized).outcome, "unclear")
        self.assertEqual(classify("status", 200, oversized).outcome, "readAgain")
        self.assertEqual(classify("post", 200, b"[1, 2]").outcome, "unclear")
        self.assertEqual(classify("post", 200, b"\xff\xfe").outcome, "unclear")
        with self.assertRaises(ValueError):
            classify("activity", 200, b"{}")


if __name__ == "__main__":
    unittest.main()
