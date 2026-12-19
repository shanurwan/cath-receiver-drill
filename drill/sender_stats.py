#!/usr/bin/env python3
"""Summarises a sender results file: how many requests succeeded, how many the sender gave up on, and timings."""
import json
import re
import statistics
import sys
from datetime import datetime


def t(s):
    s = s.replace("Z", "")
    m = re.match(r"(.*\.\d{1,6})\d*$", s)
    return datetime.fromisoformat(m.group(1) if m else s)


rows = [l.split() for l in open(sys.argv[1]) if l.strip()]
out = {"requests": len(rows)}
for label, want in (("sent", "SENT"), ("gave_up", "GAVE_UP")):
    d = sorted((t(r[4]) - t(r[3])).total_seconds() for r in rows if r[5] == want)
    out[label] = len(d)
    if len(d) >= 2:
        q = statistics.quantiles(d, n=20)
        out[label + "_seconds"] = {"median": round(statistics.median(d), 3), "p95": round(q[18], 3), "max": round(max(d), 3)}
out["other"] = sum(1 for r in rows if r[5] not in ("SENT", "GAVE_UP"))
print(json.dumps(out))
