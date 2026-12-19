"""Compare alternating R2 backend runs. Each sample starts a fresh process."""
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys

root = Path(sys.argv[1]).resolve()
os.environ["TZ"] = "UTC"
sides = ("before", "after")
metrics = {}
for name in ("usage", "history", "delivery"):
    results = set()
    metrics[name] = {}
    for i in range(7):
        for side in sides if i % 2 == 0 else reversed(sides):
            run = subprocess.run(
                ["/usr/bin/time", "-l", root / side, root / "data", name, "1"],
                capture_output=True, text=True, check=True,
            )
            workload, elapsed, result = run.stdout.strip().split(" ", 2)
            if workload != name:
                raise ValueError(workload)
            results.add(result)
            peak = int(re.search(r"(\d+)\s+peak memory footprint", run.stderr)[1])
            sample = metrics[name].setdefault(side, dict(ms=[], mib=[], result=result))
            sample["ms"].append(float(elapsed))
            sample["mib"].append(peak / 2**20)
    if len(results) != 1:
        raise ValueError((name, results))
    for side, sample in metrics[name].items():
        print(name, side, statistics.median(sample["ms"]), statistics.median(sample["mib"]))

for row, name in enumerate(("clustered", "scattered", "mixed")):
    metrics[name] = {}
    results = set()
    for side in sides:
        lines = (root / f"index-{side}.txt").read_text().splitlines()[row::3]
        if len(lines) != 7:
            raise ValueError("Incomplete index benchmark")
        times = []
        for line in lines:
            inputs, elapsed, count, checksum = line.split()
            results.add((inputs, count, checksum))
            times.append(float(elapsed))
        metrics[name][side] = dict(ms=times, count=count, checksum=checksum)
        print(name, side, statistics.median(times))
    if len(results) != 1:
        raise ValueError((name, results))
(root / "comparison.json").write_text(json.dumps(metrics, indent=2))
