import unittest

from tools.verify_bench import summarize, successes


class Benchmark(unittest.TestCase):
    def test_wall_percentiles_and_slowest_check(self):
        samples = [{"seconds": seconds, "items": {"spec": seconds - 1, "unit": 1}}
                   for seconds in (5, 3, 4, 2, 9)]
        self.assertEqual(summarize(samples), {"n": 5, "p50": 4, "p95": 9, "slowest": "spec", "max": 8})

    def test_reject_empty_incomplete_and_pending(self):
        for text in ("", "0 successes / 0 failures / 0 errors / 0 pending",
                     "2 successes / 0 failures / 0 errors / 1 pending"):
            with self.assertRaises(ValueError):
                successes(text)
