"""Validate all controller reports from tests/network.sh --managed."""

import json
from collections import Counter
from itertools import combinations, permutations
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def validate(nodes, rounds, split):
    pairs = list(combinations("abc", 2))
    require(0 < split < len(rounds), "missing recovery or post-recovery rounds")
    delivery = Counter()
    direct_rounds = 0
    resumed = False
    for number, reports in enumerate(rounds, 1):
        partial = len(reports) == 1
        if partial:
            require(not resumed and number < split, "late or repeated outage")
            direct_rounds += 1
        elif direct_rounds:
            resumed = True
        actual = [(r["left"], r["right"]) for r in reports]
        expected = [("@" + x, "@" + y) for x, y in pairs]
        require(actual == (expected[:1] if partial else expected), f"wrong pairs in round {number}")
        sent = 0
        for (x, y), report in zip(pairs, reports):
            require(report["state"] == "ok" and report["result"]["ok"], f"failed pair in round {number}")
            links = report["result"]["links"]
            require(len(links) == 2, "missing direction")
            for (src, dst), link in zip(((x, y), (y, x)), links):
                require((link["source"], link["target"]) == (nodes[src], nodes[dst]), "identity changed")
                count = link["transactions"]
                require(count >= 0 and link.get("archived", 0) == count, "incomplete archive")
                if not count:
                    continue
                route = "direct" if partial else "pgactive"
                require(link["path"] == route, f"unexpected route in round {number}")
                phase = "post" if number > split else route
                delivery[phase, src + dst] += count
                sent += count
        if number in (1, split, len(rounds)):
            require(sent == 0 and not partial, f"missing idle round {number}")

    expected = Counter({("direct", "ab"): 11, ("direct", "ba"): 10,
                        ("pgactive", "ac"): 11, ("pgactive", "bc"): 10,
                        ("pgactive", "ca"): 12, ("pgactive", "cb"): 12})
    expected.update({("post", x + y): 1 for x, y in permutations("abc", 2)})
    require(delivery == expected, "unexpected per-direction transaction counts")
    return direct_rounds


if __name__ == "__main__":
    identities = [line.split("|")[1] for line in Path("before").read_text().splitlines()]
    require(len(identities) == len(set(identities)) == 3, "invalid original identities")
    rounds = [json.loads(line) for line in Path("rounds.jsonl").read_text().splitlines()]
    partial = validate(dict(zip("abc", identities)), rounds, int(Path("caught-up").read_text()))
    print(f"PASS: {len(rounds)} rounds, {partial} isolated rounds, 21 direct deliveries, "
          "45 via pgactive during recovery and six more afterwards")
