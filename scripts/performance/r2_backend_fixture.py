"""Synthetic offline workloads for R2Backend.swift. Run with TZ=UTC."""
from pathlib import Path
import datetime as dt
import json
import sys

root = Path(sys.argv[1])
root.mkdir()
(root / "report.bin").write_bytes(bytes(range(256)) * (1 << 18))
(root / "manifest.json").write_text(json.dumps(dict(schema=1, sessionID="benchmark",
    turnID="sample", artifacts=[dict(path="report.bin", revision="1")])))
context = b'{"timestamp":"2026-12-19T01:00:00.000Z","type":"turn_context","payload":{"model":"fixture"}}\n'
noise = b'{"type":"response_item","payload":{"text":"' + b'a' * 320 + b'"}}\n'
def event(i):
    return (json.dumps(dict(timestamp="2026-12-19T01:%02d:%02d.000Z" % divmod(i, 60),
        type="event_msg", payload=dict(type="token_count",
            info=dict(total_token_usage=dict(input_tokens=i*100, cached_input_tokens=i*50, output_tokens=i)),
            rate_limits=dict(limit_id="codex",primary=dict(used_percent=i/100, window_minutes=300,
                resets_at=1797681600))))) + "\n").encode()
for n in range(2):
    with (root / f"rollout-2026-12-19-{n}.jsonl").open("xb") as f:
        f.write(context)
        for i in range(1, 1001):
            f.write(noise * 66 + event(i))
for day in range(1, 61):
    folder = root / "sessions" / (dt.date(2026,12,19)-dt.timedelta(days=day)).strftime("%Y/%m/%d")
    folder.mkdir(parents=True)
    for i in range(8):
        (folder / f"rollout-{i}.jsonl").write_bytes(context + (noise * 31 + event(i+1)) * 22)
