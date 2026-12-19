#!/usr/bin/env python3
"""Scores the daily report against the truth: the schedule, what the receiver holds, and the sender's own record.

usage: check_report.py <schedule> <dump.json> <sender results> <report.json>

For every publication the receiver got wrong (missing, stale or not deleted), the request that decided its
final state is the last one in the schedule, and the sender gave up on it. The report should either name it
(updates and withdrawals) or cover the moment the sender gave up with a refused-new-lists window (new lists).
Anything it names that is not actually wrong is a false alarm.
"""
import json
import re
import sys
from datetime import datetime, timezone

sched, dump, sender, rep = sys.argv[1:5]
events, last = [], {}
for line in open(sched):
    if line.strip() and not line.startswith("#"):
        _t, action, pub, *_ = line.split()
        last[pub] = (len(events), action)
        events.append((action, pub))
held = json.load(open(dump))["publications"]
wrong = set()
for pub, (seq, action) in last.items():
    want = None if action == "DELETE" else seq
    have = held.get(pub)
    if (want is None and pub in held) or (want is not None and have != want):
        wrong.add(pub)


def ts(s):
    s = s.replace("Z", "")
    m = re.match(r"(.*\.\d{1,6})\d*$", s)
    return datetime.fromisoformat(m.group(1) if m else s).replace(tzinfo=timezone.utc).timestamp()


gave_up = {}
for r in (l.split() for l in open(sender) if l.strip()):
    if r[5] != "SENT":
        gave_up[int(r[0])] = ts(r[4])
r = json.load(open(rep))["report"]
named = {x["publication_id"] for x in r["lost_named"]}
windows = [(datetime.strptime(w["from"], "%Y-%m-%d %H:%M:%S UTC").replace(tzinfo=timezone.utc).timestamp(),
            datetime.strptime(w["to"], "%Y-%m-%d %H:%M:%S UTC").replace(tzinfo=timezone.utc).timestamp())
           for w in r["lost_new_list_windows"]]
out = {"wrong_in_receiver": len(wrong), "named_by_report": 0, "new_list_in_reported_window": 0,
       "missed_by_report": 0, "false_alarms": len(named - wrong), "missed_examples": []}
for pub in sorted(wrong):
    seq, action = last[pub]
    if pub in named:
        out["named_by_report"] += 1
    elif action == "NEW" and seq in gave_up and any(a - 30 <= gave_up[seq] <= b + 30 for a, b in windows):
        out["new_list_in_reported_window"] += 1
    else:
        out["missed_by_report"] += 1
        out["missed_examples"].append(f"{pub} {action} seq={seq} sender_gave_up={seq in gave_up}")
out["missed_examples"] = out["missed_examples"][:5]
out["report_result"] = r["result"]
print(json.dumps(out))
