"""B096. Validate event pairs and sample coverage. Times in ms, footprints in MiB."""
import json
import statistics
import sys
from pathlib import Path

root = Path(sys.argv[1])
report = {}
for mode in ("single", "batch"):
    report[mode] = {}
    for name in ("apple", "redlamp", "lr"):
        d = (root if mode == "single" else root / "batch") / name
        events = (d / "events.tsv").read_text().splitlines()
        if name == "lr":
            # Reject catalog-specific defaults that would silently change the benchmark.
            settings = [line.split("\t")[2:] for line in events if "\tSETTINGS\t" in line]
            assert settings == [
                [str(i), "Adobe Standard", "Adobe Color", "As Shot", *(["0"] * 6), "40", "0", "25", "15.4"]
                for i in range(5)
            ], settings
        points, stamps, timings = {}, {}, []
        for row in events:
            t, tag, *fields = row.split("\t")
            if tag in {"START", "END", "RENDER"}:
                key = tuple(map(int, fields))
                assert tag not in points.setdefault(key, {})
                points[key][tag] = float(t)
            if tag in {"IDLE", "DRAIN", "DONE"}:
                stamps[tag] = float(t)
        batch_session = name == "lr" and mode == "batch"
        assert "DONE" in stamps
        assert set(points) == {(r, e, i) for r in (1, 2, 3) for e in (2048, 0)
                              for i in range(1 if batch_session else 5)}
        source = root / "lr" if name == "lr" else d
        samples = [(float(t), int(f) / 2**20) for t, _, f in
                   map(str.split, (source / "memory.tsv").read_text().splitlines())
                   if stamps["IDLE"] <= float(t) <= stamps["DONE"] and int(f) > 0]
        gap = max(b[0] - a[0] for a, b in zip(samples, samples[1:]))
        assert samples[0][0] < stamps["IDLE"] + 0.25
        assert samples[-1][0] > stamps["DONE"] - 0.25 and gap < 0.25
        def memory(a, b):
            return [f for t, f in samples if a <= t <= b]
        start = min(p["START"] for p in points.values())
        idle = statistics.median(memory(start - 2, start))
        peak = max(memory(start, stamps["DRAIN"]))
        after = statistics.median(memory(stamps["DONE"] - 1, stamps["DONE"]))
        for (r, e, i), p in points.items():
            end = p["END"]
            assert end > p["START"]
            for idx in range(5) if batch_session else [i]:
                path = d / f"{r}-{e}" / f"QA0{idx}.tif"
                assert path.stat().st_size > 10**7
                write = path.stat().st_mtime - 978307200
                assert p["START"] - 0.1 < write < end + 0.1, (path, p, write)
            if mode == "batch":
                if i != 0:
                    continue
                end = points[r, e, 0 if batch_session else 4]["END"]
            row = dict(r=r, edge=e, i=i, ms=round(1000*(end-p["START"]), 1),
                       peak=round(max(memory(p["START"], end)), 1))
            if mode == "single":
                row["write_ms"] = round(1000*(write-p["START"]), 1)
                if "RENDER" in p:
                    row["render_ms"] = round(1000*(p["RENDER"]-p["START"]), 1)
            timings.append(row)
        result = dict(idle=round(idle,1), peak=round(peak,1), delta=round(peak-idle,1),
                      after=round(after,1), maxGapMs=round(1000*gap,1), rows=timings)
        report[mode][name] = result
        print(mode, name, list(result.values())[:-1])
        for e in (2048, 0):
            print(e, [[statistics.median(x[key] for x in timings if x['edge']==e and x['i']==i)
                      for key in ('ms','peak')] for i in range(1 if mode=='batch' else 5)])
(root / "timings.json").write_text(json.dumps(report, indent=2))
