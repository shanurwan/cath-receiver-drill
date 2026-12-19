#!/usr/bin/env python3
"""Compares what the source sent with what the receiver holds.

usage: verify.py <schedule> <dump.json> [<sender results>]
The schedule is the truth: the last event for each publication decides whether it should exist and at
which version. Prints one JSON object.
"""
import json
import sys

expected = {}   # id -> seq of the version that should be held, or None if it should be gone
seq = 0
for line in open(sys.argv[1]):
    if not line.strip() or line.startswith("#"):
        continue
    _t, action, pub, *_ = line.split()
    expected[pub] = None if action == "DELETE" else seq
    seq += 1
held = json.load(open(sys.argv[2]))["publications"]
out = {"events": seq, "publications": len(expected),
       "missing": 0,            # should be held, is not: a court list that never arrived
       "stale": 0,              # held, but an older version: an update that never arrived
       "not_deleted": 0,        # should be gone, still held: a deletion that never arrived
       "correct": 0}
for pub, want in expected.items():
    have = held.get(pub, "absent")
    if want is None:
        out["not_deleted" if have != "absent" else "correct"] += 1
    elif have == "absent":
        out["missing"] += 1
    elif have != want:
        out["stale"] += 1
    else:
        out["correct"] += 1
out["unexpected"] = len(set(held) - set(expected))
if len(sys.argv) > 3:
    res = [l.split() for l in open(sys.argv[3]) if l.strip()]
    out["sender_gave_up"] = sum(1 for r in res if r[5] != "SENT")
print(json.dumps(out))
