"""Build the local comparison from B096 metrics and local previews."""
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
viewer = root / "viewer"
data = {key: json.loads((root / (key + ".json")).read_text()) for key in ("quality", "timings")}
expected = {(i, engine) for i in range(5) for engine in ("apple", "redlamp", "lr")}
assert len(data["quality"]) == 15
assert {(row["i"], row["engine"]) for row in data["quality"]} == expected
for i, engine in expected:
    for suffix in (".jpg", "-0.png", "-1.png"):
        assert (viewer / "images" / f"{i}-{engine}{suffix}").stat().st_size > 0
template = Path(__file__).with_suffix(".html").read_text()
payload = json.dumps(data, allow_nan=False).replace("<", r"\u003c")
(viewer / "index.html").write_text(template.replace("__BENCHMARK__", payload))
# Measurements only. The viewer and source photos stay in the local build directory.
(root / "results.json").write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")
