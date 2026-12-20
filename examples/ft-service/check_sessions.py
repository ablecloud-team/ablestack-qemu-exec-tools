"""Validate client logs against fault and restoration epoch timestamps."""
import sys
from pathlib import Path

path, start, finish = sys.argv[1:]
rows = [line.split() for line in Path(path).read_text().splitlines()]
if not float(start) < float(finish) or any(len(r) != 6 or r[1] not in "0123" for r in rows):
    raise SystemExit("invalid window or record")
for index, label in enumerate(["HTTP-cookie", "WebSocket", "TCP", "SQLite-over-TCP"]):
    data = [r for r in rows if r[1] == str(index)]
    if not data or not float(data[0][0]) < float(start) < float(finish) < float(data[-1][0]):
        raise SystemExit(f"{label}: incomplete window")
    if len({(r[2], r[3]) for r in data}) != 1 or any(int(r[4]) != n for n, r in enumerate(data)):
        raise SystemExit(f"{label}: connection changed or sequence gap")
    print(label, "samples", len(data), "max_ms", max(float(r[5]) for r in data),
          "max_gap_s", round(max(float(b[0])-float(a[0]) for a, b in zip(data, data[1:])), 3))
