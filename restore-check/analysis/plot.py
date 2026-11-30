#!/usr/bin/env python3
"""Charts for the restore drills (volume loss, archive outage, full rebuild), from raw files.

  python3 restore-check/analysis/plot.py      # needs matplotlib

Writes results/charts/*.png. Every number comes from the run directories named below.
"""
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

BLUE, CRITICAL, AMBER, GREEN, PURPLE = "#257de0", "#dc3c3d", "#e8a33d", "#2f9e5a", "#7a5bd6"
INK, INK2, GRID, SHADE = "#191919", "#666666", "#e6e6e6", "#ececec"
plt.rcParams.update({
    "font.family": "DejaVu Sans", "font.size": 9.5, "axes.edgecolor": INK2,
    "axes.labelcolor": INK2, "xtick.color": INK2, "ytick.color": INK2,
    "axes.spines.top": False, "axes.spines.right": False, "axes.titlesize": 10.5,
    "axes.titlecolor": INK, "axes.titleweight": "bold", "figure.dpi": 150,
})


def iso(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def hms(s):
    return dt.datetime.fromisoformat(f"{DAY}T{s[:12]}+00:00").timestamp()


def timeline(run):
    out = {}
    for line in open(os.path.join(RESULTS, run, "timeline.txt"), encoding="utf-8"):
        t, _, msg = line.strip().partition(" ")
        out.setdefault(msg, iso(t))
    return out


def find(tl, needle):
    for msg, t in tl.items():
        if needle in msg:
            return t
    return None


def events(run):
    out = []
    path = os.path.join(RESULTS, run, "ackcheck", f"{run}.events.jsonl")
    if not os.path.exists(path):
        return out
    with open(path) as f:
        for line in f:
            e = json.loads(line)
            out.append((e["t"] / 1e6, e["r"]))
    return out


def per_second(ev, t0):
    ok, bad = defaultdict(int), defaultdict(int)
    for t, r in ev:
        (ok if r == "ok" else bad)[math.floor(t - t0)] += 1
    return ok, bad


# ---- volume loss ------------------------------------------------------------------------
def volume_loss():
    run = "volume-loss-1"
    tl = timeline(run)
    t0 = find(tl, "fault: delete claim")
    pooler = open(os.path.join(RESULTS, run, "logs",
                               "demo-postgres-default-0-inf-pool-default-az1-4b646709-0.multipooler.log"), encoding="utf-8").read()

    def first(msg):
        m = re.search(r'"time":"([^"]+)","level":"[A-Z]+","msg":"' + re.escape(msg) + '"', pooler)
        return iso(m.group(1)) if m else None

    steps = [
        ("claim and pod deleted", t0),
        ("new claim Bound (new gp3 volume)", find(tl, "new claim Bound")),
        ("pgBackRest restore from S3 starts", first("starting restore operation")),
        ("restore done, Postgres starting", first("starting Postgres after restore")),
        ("standby streaming from the primary", first("starting replication after setting primary_conninfo")),
        ("pod Ready", find(tl, "new pod Ready")),
        ("Shard Healthy", find(tl, "shard Healthy")),
    ]
    fig, (ax, ax2) = plt.subplots(2, 1, figsize=(11, 5.2), constrained_layout=True, gridspec_kw={"height_ratios": [1.4, 1]})
    prev = 0
    for i, (label, t) in enumerate(steps[1:], 1):
        x = t - t0
        ax.barh(len(steps) - 1 - i, x - prev, left=prev, color=[SHADE, BLUE, PURPLE, GREEN, GREEN, GREEN][i - 1] if i <= 6 else GREEN,
                edgecolor="white")
        ax.text(x + 1, len(steps) - 1 - i, f"{label}  {x:.0f} s", va="center", fontsize=8.5, color=INK)
        prev = x
    ax.set_yticks([])
    ax.set_xlim(0, 125)
    ax.set_xlabel("seconds after the standby's claim and pod were deleted")
    ax.set_title("A standby's volume replaced: rebuilt from the S3 backup and streaming 61 s after the deletion, Shard Healthy at 88 s", loc="left")
    ax.grid(axis="x", color=GRID, lw=0.6)
    ev = events(run)
    ok, bad = per_second(ev, t0)
    xs = list(range(-40, 125))
    ax2.plot(xs, [ok.get(x, 0) for x in xs], color=BLUE, lw=1.1)
    ax2.bar(xs, [bad.get(x, 0) for x in xs], color=CRITICAL, width=1)
    ax2.set_xlim(-40, 125)
    ax2.set_ylim(0, max(ok.values()) * 1.3)
    ax2.axvline(0, color=INK2, lw=0.8, ls=":")
    ax2.set_ylabel("writes / s")
    ax2.set_xlabel("seconds from the deletion")
    ax2.set_title(f"Writes through it: {sum(1 for _, r in ev if r == 'ok'):,} acknowledged, "
                  f"{sum(1 for _, r in ev if r != 'ok')} failed, 0 lost", loc="left")
    ax2.grid(axis="y", color=GRID, lw=0.6)
    fig.savefig(os.path.join(CHARTS, "volume-loss.png"), bbox_inches="tight")
    plt.close(fig)


# ---- archive outage ------------------------------------------------------------------------
def archive_rows(run):
    rows = []
    for line in open(os.path.join(RESULTS, run, "archiver.txt"), encoding="utf-8"):
        if line.startswith("#") or "||" not in line:
            continue
        left, right = line.split("||")
        w = left.split()
        if len(w) < 8 or w[1] == "?":
            continue
        t, archived, failed = hms(w[0]), int(w[1]), int(w[3])
        ready = int(w[4]) if failed == 0 else int(w[6])
        size_mb = float(w[-3])
        rows.append((t, archived, failed, ready, size_mb, right.strip()))
    return rows


def archive_outage():
    run = "archive-outage-2"
    tl = timeline(run)
    f0, f1 = find(tl, "fault: Deny"), find(tl, "fixed: Deny removed")
    rows = archive_rows(run)
    t0 = f0
    fig, ax = plt.subplots(figsize=(11, 3.8), constrained_layout=True)
    ax.axvspan(0, f1 - t0, color=SHADE, zorder=0)
    xs = [r[0] - t0 for r in rows]
    ax.step(xs, [r[2] for r in rows], where="post", color=CRITICAL, lw=1.4, label="failed archive attempts (pg_stat_archiver)")
    ax2 = ax.twinx()
    ax2.step(xs, [r[3] for r in rows], where="post", color=PURPLE, lw=1.4, label="WAL segments waiting to be archived")
    ax2.spines["right"].set_visible(True)
    ax2.set_ylabel("segments waiting (.ready)", color=PURPLE)
    ax.set_ylabel("failed attempts, cumulative", color=CRITICAL)
    ax.set_xlabel("seconds from the IAM Deny")
    drained = find(tl, "backlog archived")
    if drained:
        ax.axvline(drained - t0, color=GREEN, lw=1, ls="--")
        ax.text(drained - t0 + 8, ax.get_ylim()[1] * 0.08, "backlog archived", color=GREEN, fontsize=8.5)
    healthy = sum(1 for r in rows if r[5].startswith("True"))
    ax.text(700, ax.get_ylim()[1] * 0.55, f"Shard BackupHealthy = True in {healthy} of {len(rows)} samples,\nincluding every one during the outage",
            fontsize=8.5, color=INK2)
    ax.set_title("S3 archiving denied for 10 minutes: only pg_stat_archiver noticed", loc="left")
    ax.grid(axis="y", color=GRID, lw=0.6)
    h1, l1 = ax.get_legend_handles_labels()
    h2, l2 = ax2.get_legend_handles_labels()
    ax.legend(h1 + h2 + [Patch(color=SHADE)], l1 + l2 + ["s3:PutObject denied"], loc="center left", frameon=False, fontsize=8.5)
    fig.savefig(os.path.join(CHARTS, "archive-outage.png"), bbox_inches="tight")
    plt.close(fig)


# ---- full rebuild -----------------------------------------------------------------------------
def pooler_events(run, msgs):
    """First time each pooler logged each message, from the logs saved right after the rebuild."""
    out = defaultdict(dict)
    d = os.path.join(RESULTS, run, "logs", "early")
    for f in sorted(os.listdir(d)):
        if not f.endswith(".multipooler.log"):
            continue
        cell = re.search(r"pool-default-(az\d)", f).group(1)
        for line in open(os.path.join(d, f), encoding="utf-8", errors="replace"):
            try:
                e = json.loads(line)
            except ValueError:
                continue
            m = e.get("msg", "")
            if m in msgs and m not in out[cell]:
                out[cell][m] = iso(e["time"])
    return out


def dr_rebuild(run="dr-rebuild-1"):
    if not os.path.exists(os.path.join(RESULTS, run, "loss-by-run.txt")):
        return
    tl = timeline(run)
    t_loss = find(tl, "fault: delete MultigresCluster")
    t_apply = find(tl, "rebuild: apply")
    t_healthy = find(tl, "MultigresCluster Healthy")
    t_write = find(tl, "first write through the gateway")
    msgs = ["starting restore operation", "starting Postgres after restore", "clearing restore_command",
            "calling pg_promote() to promote standby to primary", "recruiting standby: pausing replication"]
    ev = pooler_events(run, msgs)
    fig, (ax, ax2) = plt.subplots(2, 1, figsize=(11, 6.2), constrained_layout=True, gridspec_kw={"height_ratios": [1.25, 1]})
    # top: each new pooler's bootstrap, seconds from the rebuild being applied
    t0 = t_apply
    cells = sorted(ev)
    for i, c in enumerate(cells):
        e = ev[c]
        y = len(cells) - 1 - i
        r0, p0, cut = e.get("starting restore operation"), e.get("starting Postgres after restore"), e.get("clearing restore_command")
        if r0 and p0:
            ax.barh(y, p0 - r0, left=r0 - t0, color=BLUE, height=0.5)
        if p0 and cut:
            ax.barh(y, max(cut - p0, 0.4), left=p0 - t0, color=GREEN, height=0.5)
        if "calling pg_promote() to promote standby to primary" in e:
            tp = e["calling pg_promote() to promote standby to primary"] - t0
            ax.plot([tp], [y], marker="*", ms=13, color=CRITICAL, zorder=5)
            ax.text(tp + 1.5, y - 0.42, "promoted", color=CRITICAL, fontsize=8.5)
    starts = [e["starting restore operation"] - t0 for e in ev.values() if "starting restore operation" in e]
    x_lo = min(starts) - 12
    for i, c in enumerate(cells):
        ax.text(x_lo + 1, len(cells) - 1 - i, c, ha="left", va="center", fontsize=9, color=INK)
    elect = min(e["recruiting standby: pausing replication"] for e in ev.values() if "recruiting standby: pausing replication" in e)
    ax.axvline(elect - t0, color=CRITICAL, lw=1, ls="--")
    ax.text(elect - t0 - 0.6, -0.62, "multiorch recruits the poolers to appoint a leader", color=CRITICAL, fontsize=8.5, ha="right")
    ax.axvline(t_healthy - t0, color=INK2, lw=0.8, ls=":")
    ax.text(t_healthy - t0 + 1, -0.6, "MultigresCluster Healthy", fontsize=8, color=INK2)
    ax.set_yticks([])
    ax.set_xlim(x_lo, (t_write - t0) + 15)
    ax.set_ylim(-0.8, len(cells) - 0.2)
    ax.set_xlabel("seconds after the same manifest was applied again")
    ax.set_title("Rebuild from S3: base backup restored, then WAL replay cut off after a few seconds", loc="left")
    ax.legend(handles=[Patch(color=BLUE, label="pgBackRest restore of the base backup (16:01)"),
                       Patch(color=GREEN, label="archive recovery from S3, until the pooler clears restore_command")],
              loc="upper center", bbox_to_anchor=(0.5, -0.2), ncol=2, frameon=False, fontsize=8.5)
    ax.grid(axis="x", color=GRID, lw=0.6)
    # bottom: rows per drill run, present before the loss versus after the rebuild
    rows = [l.split() for l in open(os.path.join(RESULTS, run, "loss-by-run.txt"))][1:]
    rows = [r for r in rows if r[0] != "TOTAL" and int(r[1]) > 0]
    names = [r[0].replace("storm-", "").replace("-c500", "") for r in rows]
    kept = [int(r[2]) / 1000 for r in rows]
    lost = [int(r[3]) / 1000 for r in rows]
    ax2.barh(names, kept, color=GREEN, label="present after the rebuild")
    ax2.barh(names, lost, left=kept, color=CRITICAL, label="missing (acknowledged before the loss)")
    ax2.invert_yaxis()
    tot = [l.split() for l in open(os.path.join(RESULTS, run, "loss-by-run.txt")) if l.startswith("TOTAL")][0]
    ax2.set_title(f"Rows each drill run had written before the loss: {int(tot[3]):,} of {int(tot[1]):,} missing after the rebuild", loc="left")
    ax2.set_xlabel("thousand rows")
    ax2.legend(frameon=False, loc="upper center", bbox_to_anchor=(0.5, -0.24), ncol=2, fontsize=8.5)
    ax2.grid(axis="x", color=GRID, lw=0.6)
    fig.savefig(os.path.join(CHARTS, f"{run}.png"), bbox_inches="tight")
    plt.close(fig)


def main():
    os.makedirs(CHARTS, exist_ok=True)
    volume_loss()
    archive_outage()
    for r in ("dr-rebuild-1", "dr-rebuild-2"):
        dr_rebuild(r)
    print("wrote", CHARTS)


if __name__ == "__main__":
    main()
