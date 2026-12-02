"""Which alerts fired during a drill, and how long after the fault.

    python alerts/scripts/alerts.py --fault 2026-12-01T09:12:28Z --from -300 --to 1800 > alerts.txt

Reads Prometheus' own ALERTS series (one sample per rule evaluation) through a port-forward to
the operator's Prometheus (svc/prometheus-operated). For every alert seen between fault+from and fault+to it
prints when it was first pending and first firing, in seconds relative to the fault, and when it
stopped firing. Watchdog is ignored.
"""
import argparse
import datetime as dt
import json
import subprocess
import sys
import time
import urllib.parse
import urllib.request

ap = argparse.ArgumentParser()
ap.add_argument("--fault", required=True, help="fault time, UTC, e.g. 2026-12-01T09:12:28Z")
ap.add_argument("--from", dest="frm", type=int, default=-300, help="seconds before the fault to look from")
ap.add_argument("--to", type=int, default=1800, help="seconds after the fault to look to")
ap.add_argument("--port", type=int, default=19090)
a = ap.parse_args()

fault = dt.datetime.strptime(a.fault, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()
pf = subprocess.Popen(["kubectl", "-n", "multigres-operator", "port-forward", "svc/prometheus-operated",
                       f"{a.port}:9090"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(30):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{a.port}/-/ready", timeout=2)
            break
        except Exception:
            time.sleep(1)
    q = urllib.parse.urlencode({"query": 'ALERTS{alertname!="Watchdog"}', "start": fault + a.frm,
                                "end": min(fault + a.to, time.time()), "step": "30"})
    data = json.load(urllib.request.urlopen(f"http://127.0.0.1:{a.port}/api/v1/query_range?{q}", timeout=30))
finally:
    pf.terminate()

rows = {}
for s in data["data"]["result"]:
    m = s["metric"]
    key = (m["alertname"], m.get("namespace", ""), m.get("pod", m.get("persistentvolumeclaim", m.get("cluster", ""))), m.get("severity", ""))
    r = rows.setdefault(key, {})
    ts = [float(v[0]) for v in s["values"]]
    st = m["alertstate"]
    r[st + "_first"] = min(ts + [r.get(st + "_first", float("inf"))])
    r[st + "_last"] = max(ts + [r.get(st + "_last", float("-inf"))])

def rel(t):
    return f"{t - fault:+.0f}" if t not in (float("inf"), float("-inf"), None) else "-"

print(f"# fault {a.fault}; window {a.frm:+d} s to {a.to:+d} s; seconds relative to the fault")
print("# alert | namespace | object | severity | pending from | firing from | firing until | pending until")
for (name, ns, obj, sev), r in sorted(rows.items(), key=lambda kv: kv[1].get("firing_first", kv[1].get("pending_first", 0))):
    print(f"{name} | {ns} | {obj} | {sev} | {rel(r.get('pending_first'))} | {rel(r.get('firing_first'))} | {rel(r.get('firing_last'))} | {rel(r.get('pending_last'))}")
if not rows:
    print("(no alert other than Watchdog was pending or firing)")
