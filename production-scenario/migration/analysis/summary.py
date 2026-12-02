#!/usr/bin/env python3
"""One row per run folder in results/: the cutover, what the application lost on each side,
its longest pause, and what the bystander (an application already on Multigres) saw.

    python3 production-scenario/migration/analysis/summary.py   # writes results/summary.csv, prints markdown
"""
import csv, glob, gzip, json, os, re, sys
from collections import Counter
from datetime import datetime, timezone

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
results = os.path.join(here, "results")


def hms(us):
    return datetime.fromtimestamp(us / 1e6, timezone.utc).strftime("%H:%M:%S.%f")[:-3]


def verify(run, side):
    p = os.path.join(results, run, f"verify-{side}.txt")
    if not os.path.exists(p):
        return None
    t = open(p).read()
    return json.loads(t[t.index("{"):]) if "{" in t else None


def events(run, who):
    out = []
    for p in sorted(glob.glob(os.path.join(results, run, "records", who, "*.jsonl*"))):
        with (gzip.open if p.endswith(".gz") else open)(p, "rt") as f:
            out += [json.loads(l) for l in f if l.strip()]
    return out


def line(run, pat):
    p = os.path.join(results, run, "timeline.txt")
    for l in open(p) if os.path.exists(p) else []:
        if re.search(pat, l):
            return l.strip()
    return ""


rows = []
for d in sorted(os.listdir(results)):
    if not os.path.exists(os.path.join(results, d, "timeline.txt")):
        continue
    first = line(d, r"\brun ")
    variant = (re.search(r"variant (\S+)", first) or re.search(r"(cut over \S+)", first) or [None, "?"])[1]
    exp = line(d, r"PHASE EXPORT: ")
    m = re.search(r"< (ok ALTER MIGRATION \(0 rows, ([\d.]+) s\)|ERROR ([\d.]+) s: (.*))", exp)
    cutover = "not attempted" if not exp else ("ok " + m[2] + " s" if m and m[2] else ("ERROR after " + m[3] + " s" if m else exp[-80:]))
    vs, vt = verify(d, "source"), verify(d, "target")
    miss = lambda v: None if not v else v["orders"]["AckedMissing"] + v["transfers"]["AckedMissing"]
    acked = None if not vs else vs["orders"]["Acked"] + vs["transfers"]["Acked"]
    by = events(d, "bystander")
    ok = sorted(e["t"] for e in by if e["r"] == "ok")
    gap, gap_from = 0, None
    for a, b in zip(ok, ok[1:]):
        if b - a > gap:
            gap, gap_from = b - a, a
    codes = Counter(e.get("c") or e.get("e", "")[:30] for e in by if e["r"] != "ok")
    rows.append({
        "run": d, "variant": variant, "cutover": cutover,
        "app_acked": acked, "missing_on_source": miss(vs), "missing_on_target": miss(vt),
        "app_longest_pause_s": vs and round(vs.get("longest_no_ack_seconds") or 0, 2),
        "bystander_ok": len(ok), "bystander_not_ok": sum(codes.values()),
        "bystander_errors": " ".join(f"{k}x{v}" for k, v in codes.most_common(4)),
        "bystander_longest_gap_s": round(gap / 1e6, 1), "bystander_gap_from": gap_from and hms(gap_from),
    })

with open(os.path.join(results, "summary.csv"), "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0]))
    w.writeheader(); w.writerows(rows)
cols = list(rows[0])
print("| " + " | ".join(cols) + " |\n|" + "---|" * len(cols))
for r in rows:
    print("| " + " | ".join("" if r[c] is None else str(r[c]) for c in cols) + " |")
