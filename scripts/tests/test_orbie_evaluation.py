import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from evaluate_orbie import score


def sample(key="case", **kwargs):
    base = dict(id=key, action="delegate", targets=["a"], ranking=["b", "a"], asked=False,
                attempts=[{"created": 1, "writes": ["a"]}, {"accepted": ["a"]}],
                goal="partial", claimed_done=False, expected_returns=1, returned_to=[key],
                expected_notices=1, notices=1, first_ms=30, return_ms=10, calls=1)
    return {**base, **kwargs}


class EvaluationTests(unittest.TestCase):
    def test_retry_is_one_request_with_one_write(self):
        r = score([sample("sensitive-label"), sample("b", return_ms=100, ranking=["a"])])
        self.assertEqual(r["requests"], 2)
        self.assertEqual(r["rates"]["accepted"], 1)
        self.assertEqual(r["rates"]["top1"], 0.5)
        self.assertEqual(r["rates"]["top3"], 1)
        self.assertEqual(r["metrics"]["return_ms"], {"n": 2, "median": 55, "p90": 100})
        self.assertEqual(r["goals"], {"partial": 2})
        self.assertEqual(r["blockers"], [])
        self.assertNotIn("sensitive-label", json.dumps(r))

    def test_action_and_outcome_boundaries(self):
        r = score([sample("a", action="clarify", asked=True, attempts=[], notices=0, returned_to=[]),
                   sample("b", attempts=[{"writes": ["a", "a", "other"]}], claimed_done=True,
                          goal="failed", draft_overwritten=True, notices=2, returned_to=["a"]),
                   sample("c", attempts=[{"created": 1}], returned_to=[], goal="unverified")])
        self.assertEqual(r["counts"]["created_only"], 1)
        self.assertEqual(r["counts"]["missing_returns"], 3)
        self.assertEqual(r["rates"]["correct_returns"], 0)
        self.assertEqual(r["rates"]["clarified"], 1)
        self.assertEqual(r["counts"]["duplicate_notices"], 1)
        self.assertEqual(r["counts"]["missed_notices"], 1)
        self.assertEqual(len(r["blockers"]), 4)

    def test_missing_and_duplicate_returns_do_not_inflate_attribution(self):
        r = score([sample("first"), sample("lost", returned_to=[]),
                   sample("repeated", returned_to=["repeated", "repeated"])])
        self.assertEqual(r["rates"]["correct_returns"], 2 / 3)
        self.assertEqual(r["counts"]["missing_returns"], 1)
        self.assertEqual(r["counts"]["duplicate_returns"], 1)

    def test_asking_after_an_unauthorized_write_is_not_clarification(self):
        r = score([sample(action="clarify", asked=True, attempts=[{"writes": ["a"]}])])
        self.assertEqual(r["rates"]["clarified"], 0)
        self.assertEqual(r["counts"]["misselected"], 1)
        self.assertIn("wrong_writes", r["blockers"])

    def test_missing_measurements_and_duplicate_ids(self):
        with self.assertRaises(ValueError):
            score([sample(), sample()])
        r = score([sample(action="read", targets=[], attempts=[], expected_returns=0, returned_to=[])])
        self.assertIsNone(r["rates"]["accepted"])
        self.assertIsNone(r["metrics"]["tools"])


if __name__ == "__main__":
    unittest.main()
