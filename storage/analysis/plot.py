#!/usr/bin/env python3
"""Charts for the storage drills, from each run's raw files.

  python3 storage/analysis/plot.py            # needs matplotlib

Reads results/<run>/ackcheck/<run>.events.jsonl (every write the drill writer attempted),
fault.txt (the node's own record of the fault), shard-timeline.txt (the Shard's phase every
~10 s) and timeline.txt. Writes results/charts/*.png and results/charts/numbers.csv.
"""
import csv
import datetime as dt
import json
import math
import os
import re
from collections import defaultdict

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
from matplotlib.patches import Patch  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
RESULTS = os.path.join(HERE, "..", "results")
CHARTS = os.path.join(RESULTS, "charts")
DAY = "2026-11-30"

BLUE, CRITICAL, AMBER, GREEN = "#257de0", "#dc3c3d", "#e8a33d", "#2f9e5a"
INK, INK2, GRID, SHADE = "#191919", "#666666", "#e6e6e6", "#ececec"
plt.rcParams.update({
    "font.family": "DejaVu Sans", "font.size": 9.5, "axes.edgecolor": INK2,
    "axes.labelcolor": INK2, "xtick.color": INK2, "ytick.color": INK2,
    "axes.spines.top": False, "axes.spines.right": False, "axes.titlesize": 10.5,
    "axes.titlecolor": INK, "axes.titleweight": "bold", "figure.dpi": 150,
})

RUNS = [
    ("storm-disk-stall-c500-2", "Disk stall: primary's filesystem frozen 120 s", ("frozen", "thawed")),
    ("storm-disk-slow-c500-1", "Slow disk: primary's volume at 50 IOPS, 1 MiB/s for 180 s", ("limited", "restored")),
    ("storm-node-isolate-c500-1", "Primary's node cut off from the network for 12 min", ("rules_in", "restored")),
    ("storm-node-isolate-c500-opnode-2", "Operator's node cut off for 12 min; a standby deleted 60 s in", ("rules_in", "restored")),
]
EXTRA = ["storm-disk-stall-c500-1"]
SHORT = {t: s for (_, t, _), s in zip(RUNS, ["Disk stall", "Slow disk", "Primary's node cut off", "Operator's node cut off"])}


def ts(hms):
    return dt.datetime.fromisoformat(f"{DAY}T{hms[:15]}+00:00").timestamp()


def iso(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def fault_window(run, keys):
    start = end = None
    for line in open(os.path.join(RESULTS, run, "fault.txt"), encoding="utf-8"):
        w = line.split()
        if len(w) >= 2 and w[0] == keys[0] and start is None:
            start = ts(w[1])
        if len(w) >= 2 and w[0] == keys[1]:
            end = ts(w[1])
    return start, end


def events(run):
    out = []
    with open(os.path.join(RESULTS, run, "ackcheck", f"{run}.events.jsonl")) as f:
        for line in f:
            e = json.loads(line)
            out.append((e["t"] / 1e6, e["r"], e.get("lat", 0) / 1e3))
    return out


def shard_phases(run):
    pts = []
    for line in open(os.path.join(RESULTS, run, "shard-timeline.txt"), encoding="utf-8"):
        m = re.match(r"(\S+Z) shard=(\S+)", line)
        if m:
            pts.append((iso(m.group(1)), m.group(2)))
    return pts


def not_healthy_spans(pts):
    spans, start = [], None
    for t, ph in pts:
        if ph != "Healthy" and start is None:
            start = t
        if ph == "Healthy" and start is not None:
            spans.append((start, t)); start = None
    if start is not None:
        spans.append((start, pts[-1][0]))
    return spans


def outage_spans(ev, gap=2.0):
    """Spans with no acknowledged write for more than `gap` seconds."""
    oks = sorted(t for t, r, _ in ev if r == "ok")
    return [(a, b) for a, b in zip(oks, oks[1:]) if b - a > gap]


def per_second(ev, t0):
    ok, bad, lat = defaultdict(int), defaultdict(int), defaultdict(list)
    for t, r, l in ev:
        s = math.floor(t - t0)
        if r == "ok":
            ok[s] += 1; lat[s].append(l)
        else:
            bad[s] += 1
    return ok, bad, lat


def pct(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, int(p * len(v)))] if v else None


def timelines(data):
    fig, axes = plt.subplots(len(RUNS), 1, figsize=(11, 2.55 * len(RUNS)), constrained_layout=True)
    for ax, (run, title, _) in zip(axes, RUNS):
        d = data[run]
        t0 = d["fault"][0]
        last = max(t for t, _, _ in d["ev"])
        lo, hi = -60, int(min(d["fault"][1] + 150, last - 2) - t0)
        ok, bad, _ = per_second(d["ev"], t0)
        xs = list(range(lo, hi))
        ax.axvspan(0, d["fault"][1] - t0, color=SHADE, zorder=0)
        for a, b in d["not_healthy"]:
            ax.axvspan(a - t0, b - t0, ymin=0.93, ymax=1.0, color=AMBER, zorder=1)
        ax.plot(xs, [ok.get(x, 0) for x in xs], color=BLUE, lw=1.1, zorder=3)
        ax.bar(xs, [bad.get(x, 0) for x in xs], color=CRITICAL, width=1.0, zorder=4)
        for a, b in d["outages"]:
            ax.annotate(f"no writes {b - a:.1f} s", xy=((a + b) / 2 - t0, 5), xytext=(0, 24),
                        textcoords="offset points", ha="center", fontsize=8.5, color=CRITICAL,
                        arrowprops=dict(arrowstyle="-", color=CRITICAL, lw=0.8))
        for label, t in d.get("marks", []):
            ax.axvline(t - t0, color=INK2, lw=0.8, ls=":")
            ax.text(t - t0, ax.get_ylim()[1] * 0.98 if ax.get_ylim()[1] else 1, f" {label}", fontsize=7.5,
                    color=INK2, va="top", rotation=90)
        ax.set_xlim(lo, hi)
        ax.set_ylim(0, max(ok.values()) * 1.25)
        ax.set_title(title, loc="left")
        ax.set_ylabel("writes / s")
        ax.grid(axis="y", color=GRID, lw=0.6)
    axes[-1].set_xlabel("seconds from the fault")
    fig.legend(handles=[
        Patch(color=BLUE, label="acknowledged writes per second"),
        Patch(color=CRITICAL, label="failed or ambiguous writes per second"),
        Patch(color=SHADE, label="fault applied (from the node's own log)"),
        Patch(color=AMBER, label="Shard phase not Healthy"),
    ], loc="lower center", ncol=4, frameon=False, bbox_to_anchor=(0.5, -0.025), fontsize=8.5)
    fig.savefig(os.path.join(CHARTS, "timelines.png"), bbox_inches="tight")
    plt.close(fig)


def status_vs_reality(data):
    """For each run: when the fault held, when writes stopped, and when status admitted it."""
    rows = []
    for run, title, _ in RUNS:
        d = data[run]
        t0 = d["fault"][0]
        rows.append((title, t0, d))
    fig, ax = plt.subplots(figsize=(11, 3.6), constrained_layout=True)
    y = 0
    labels = []
    for title, t0, d in reversed(rows):
        f0, f1 = 0, d["fault"][1] - t0
        ax.broken_barh([(f0, f1)], (y + 0.62, 0.26), color=SHADE, edgecolor=INK2, lw=0.5)
        ax.broken_barh([(a - t0, b - a) for a, b in d["outages"]], (y + 0.34, 0.26), color=CRITICAL)
        ax.broken_barh([(a - t0, b - a) for a, b in d["not_healthy"]], (y + 0.06, 0.26), color=AMBER)
        for a, b in d.get("degraded", []):
            ax.broken_barh([(a - t0, b - a)], (y + 0.34, 0.26), facecolor="none", edgecolor=CRITICAL, hatch="////", lw=0.6)
        labels.append((y + 0.5, title))
        y += 1
    ax.set_yticks([p for p, _ in labels])
    ax.set_yticklabels([SHORT[t] for _, t in labels])
    ax.set_xlabel("seconds from the fault")
    ax.set_xlim(-30, 1150)
    ax.grid(axis="x", color=GRID, lw=0.6)
    ax.set_title("What happened versus what the Shard's status said", loc="left")
    ax.legend(handles=[
        Patch(facecolor=SHADE, edgecolor=INK2, label="fault applied"),
        Patch(color=CRITICAL, label="no acknowledged writes"),
        Patch(facecolor="none", edgecolor=CRITICAL, hatch="////", label="shard short of a pooler"),
        Patch(color=AMBER, label="status not Healthy"),
    ], loc="upper right", frameon=False, fontsize=8.5)
    fig.savefig(os.path.join(CHARTS, "status-vs-reality.png"), bbox_inches="tight")
    plt.close(fig)


def slow_disk_latency(data):
    d = data["storm-disk-slow-c500-1"]
    t0 = d["fault"][0]
    _, _, lat = per_second(d["ev"], t0)
    xs, p50, p99 = [], [], []
    last = max(t for t, _, _ in d["ev"])
    for s in range(-60, int(min(d["fault"][1] + 90, last - 5) - t0), 5):
        v = [x for k in range(s, s + 5) for x in lat.get(k, [])]
        if v:
            xs.append(s); p50.append(pct(v, 0.5)); p99.append(pct(v, 0.99))
    fig, ax = plt.subplots(figsize=(11, 3.2), constrained_layout=True)
    ax.axvspan(0, d["fault"][1] - t0, color=SHADE, zorder=0)
    ax.plot(xs, p50, color=BLUE, lw=1.3, label="p50")
    ax.plot(xs, p99, color=CRITICAL, lw=1.3, label="p99")
    for a, b in d["outages"]:
        ax.axvspan(a - t0, b - t0, color=CRITICAL, alpha=0.12)
        ax.text((a + b) / 2 - t0, max(p99) * 0.92, f"writes stopped\n{b - a:.1f} s", ha="center", fontsize=8, color=CRITICAL)
    ax.text(5, max(p99) * 0.92, "Shard status: Healthy the whole time", fontsize=8.5, color=INK2)
    ax.set_yscale("log")
    ax.set_ylabel("acknowledged write latency, ms (5 s windows)")
    ax.set_xlabel("seconds from the limit")
    ax.set_title("Slow disk: p50 write latency 6 ms to 95 ms for 2.5 minutes before anything reacted", loc="left")
    ax.grid(axis="y", color=GRID, lw=0.6)
    ax.legend(frameon=False, loc="upper left")
    fig.savefig(os.path.join(CHARTS, "slow-disk-latency.png"), bbox_inches="tight")
    plt.close(fig)


def main():
    os.makedirs(CHARTS, exist_ok=True)
    data = {}
    for run, _, keys in RUNS + [(r, "", ("frozen", "thawed")) for r in EXTRA]:
        ev = events(run)
        f0, f1 = fault_window(run, keys)
        ph = shard_phases(run)
        data[run] = {"ev": ev, "fault": (f0, f1), "not_healthy": not_healthy_spans(ph),
                     "outages": [o for o in outage_spans(ev) if f0 - 5 <= o[0] <= f1 + 60]}
    # Known extra spans, from the run's own logs (see the README for each source).
    data["storm-node-isolate-c500-opnode-2"]["degraded"] = [(iso("2026-11-30T17:26:06.966Z"), iso("2026-11-30T17:31:02.256Z"))]
    data["storm-node-isolate-c500-1"]["degraded"] = [(data["storm-node-isolate-c500-1"]["fault"][0], iso("2026-11-30T17:08:24Z"))]
    timelines(data)
    status_vs_reality(data)
    slow_disk_latency(data)
    with open(os.path.join(CHARTS, "numbers.csv"), "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["run", "fault_s", "acked", "failed", "ambiguous", "longest_no_write_s", "status_not_healthy_s", "p50_ms", "p99_ms"])
        for run in [r for r, _, _ in RUNS] + EXTRA:
            d = data[run]
            ok = [l for _, r, l in d["ev"] if r == "ok"]
            w.writerow([run, round(d["fault"][1] - d["fault"][0], 1), len(ok),
                        sum(1 for _, r, _ in d["ev"] if r == "failed"), sum(1 for _, r, _ in d["ev"] if r == "ambiguous"),
                        round(max((b - a for a, b in d["outages"]), default=0), 1),
                        round(sum(b - a for a, b in d["not_healthy"]), 0), round(pct(ok, 0.5), 1), round(pct(ok, 0.99), 1)])
    print("wrote", CHARTS)


if __name__ == "__main__":
    main()
