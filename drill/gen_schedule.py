#!/usr/bin/env python3
"""Writes a schedule for the sender harness: "<offset_s> <NEW|UPDATE|DELETE> <uuid> <payload_bytes>".

Deterministic for a given seed. Updates and deletions always refer to a publication created at least
`gap` seconds earlier, so the expected end state does not depend on two in-flight requests racing.
"""
import argparse
import random
import uuid

ap = argparse.ArgumentParser()
ap.add_argument("--seconds", type=int, default=600)
ap.add_argument("--rate", type=float, default=2.0, help="events per second")
ap.add_argument("--update", type=float, default=0.25)
ap.add_argument("--delete", type=float, default=0.05)
ap.add_argument("--gap", type=float, default=45.0)
ap.add_argument("--seed", type=int, default=1)
a = ap.parse_args()
rnd = random.Random(a.seed)
live = []       # (created_at, id, last_touched)
t = 0.0
while t < a.seconds:
    r = rnd.random()
    old = [x for x in live if t - x[2] >= a.gap]
    if r < a.delete and old:
        x = rnd.choice(old); live.remove(x)
        print(f"{t:.3f} DELETE {x[1]} 0")
    elif r < a.delete + a.update and old:
        x = rnd.choice(old); live.remove(x); live.append((x[0], x[1], t))
        print(f"{t:.3f} UPDATE {x[1]} {rnd.choice([2000, 8000, 40000])}")
    else:
        i = str(uuid.UUID(int=rnd.getrandbits(128), version=4))
        live.append((t, i, t))
        print(f"{t:.3f} NEW {i} {rnd.choice([2000, 8000, 40000])}")
    t += rnd.expovariate(a.rate)
