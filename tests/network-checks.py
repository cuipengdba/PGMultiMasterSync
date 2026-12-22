"""Exercise the report checks without a network or any PostgreSQL services."""

from copy import deepcopy
from io import StringIO
import json
from pathlib import Path
from runpy import run_path
from time import monotonic
import unittest
from unittest.mock import patch


HERE = Path(__file__).parent
validate = run_path(str(HERE / "network-report.py"))["validate"]
read_round = run_path(str(HERE / "managed-soak.py"))["next_round"]
NODES = dict(a="one", b="two", c="three")


def pair(a, b, x=0, y=0, path="pgactive"):
    links = []
    for src, dst, count in ((a, b, x), (b, a, y)):
        link = dict(source=NODES[src], target=NODES[dst], transactions=count)
        if count:
            link.update(path=path, archived=count)
        links.append(link)
    return dict(left="@" + a, right="@" + b, state="ok", result=dict(ok=True, links=links))


class CheckReports(unittest.TestCase):
    def setUp(self):
        self.idle = [pair("a", "b"), pair("a", "c"), pair("b", "c")]
        self.resume = [pair("a", "b"), pair("a", "c", 11, 12), pair("b", "c", 10, 12)]
        self.writes = [pair(a, b, 1, 1) for a, b in ("ab", "ac", "bc")]
        self.rounds = [self.idle, [pair("a", "b", 11, 10, "direct")],
                       self.resume, self.idle, self.writes, self.idle]

    def test_correct_totals(self):
        self.assertEqual(validate(NODES, self.rounds, 4), 1)

    def test_idle_cannot_hide_a_failed_delivery(self):
        for field, value in (("archived", 0), ("transactions", 10), ("path", "direct-lag"),
                             ("source", "other"), ("target", NODES["b"])):
            with self.subTest(field=field), self.assertRaises(SystemExit):
                changed = deepcopy(self.rounds)
                changed[2][1]["result"]["links"][0][field] = value
                validate(NODES, changed, 4)

    def test_missing_or_duplicate_pair(self):
        for change in [self.idle[:2], self.idle[::-1], self.idle + self.idle[:1]]:
            with self.assertRaises(SystemExit):
                validate(NODES, self.rounds + [change], 4)

    def test_timed_phase(self):
        def read(report):
            stream = StringIO(json.dumps(report) + "\n")
            return read_round(stream, 123, monotonic() + 10, NODES)

        with patch.dict(read_round.__globals__, alive=lambda pid: None):
            self.assertEqual(read(self.idle), set())
            self.assertEqual(read(self.writes), {"ab", "ba", "ac", "ca", "bc", "cb"})
            for invalid in [self.resume, self.idle[:1], [pair("a", "b", 1, 1, "direct")] + self.idle[1:]]:
                with self.assertRaises(SystemExit):
                    read(invalid)


if __name__ == "__main__":
    unittest.main()
