#!/usr/bin/env python3
"""One line per drill from a monthly run directory: acked, lost, longest write gap, isolated side.

  summary.py <run dir> <build>
"""
import json
import os
import sys


def verify(path):
    try:
        return json.load(open(path))
    except (OSError, ValueError):
        return None


d, build = sys.argv[1], sys.argv[2]
print(f"operator build {build}")
for name in sorted(os.listdir(d)):
    v = verify(os.path.join(d, name, "verify.json"))
    if v is None:
        continue
    gap = max((o.get("seconds", 0) for o in v.get("outages") or []), default=0)
    line = f"{name}: acked {v.get('acked')}, lost {v.get('lost_acked')}, ambiguous {v.get('ambiguous')}, longest write gap {gap:.1f} s"
    iso = verify(os.path.join(d, name, "verify-iso.json"))
    if iso is not None:
        line += f"; isolated side acked {iso.get('acked')}, lost {iso.get('lost_acked')}"
    print(line)
