"""B026. Check native Release output against B025, with unchanged B019 regions."""

from pathlib import Path
import re
import runpy
import sys

import numpy as np


def verify(reference, current):
    bench = runpy.run_path(str(Path(__file__).with_name("noise-bayer-measure.py")))
    b019, read = bench["b019"], bench["read"]
    folders = sorted(current.glob("ILCE-*-*"))
    folders = [folder for folder in folders if folder.is_dir()]
    if len(folders) != 8:
        raise ValueError("Expected the eight B026 samples")
    for folder in folders:
        iso = int(folder.name.split("-")[-1])
        logs = [(current / f"{folder.name}-{mode}.log").read_text() for mode in (1, 0)]
        if not all("PASS" in log for log in logs):
            raise ValueError(f"Incomplete test for {folder.name}")
        peaks = [int(re.search(r"(\d+) +peak memory footprint", log)[1]) / 2**20 for log in logs]
        print(folder.name, logs[0].splitlines()[0], "MiB", *[round(p) for p in peaks])
        native, base = (read(folder / f"{name}.rgba16") for name in ("guided", "iso"))
        if iso not in bench["PATCHES"]:
            continue
        previous = reference / str(iso)
        if not np.array_equal(base, read(previous / "iso.rgba16")):
            raise ValueError(f"Changed rendering or crop for {folder.name}")
        old = read(previous / "guided.rgba16")
        off = read(previous / "off.rgba16")
        error = np.abs(native - old)
        psnr = 20 * np.log10(255 / max(1e-10, np.sqrt(np.mean(error**2))))
        p999 = np.percentile(error, 99.9)
        flat, shadow, *edges = bench["PATCHES"][iso]
        noise, patch, channels = b019.noise, b019.patch, b019.channels
        before, after = [np.array(noise(channels(patch(v, flat)))) for v in (base, native)]
        drift = channels(patch(native, shadow) - patch(off, shadow)).mean(axis=(0, 1))[1:]
        contrast = np.array([[b019.contrast(patch(off, box), patch(v, box)) for box in edges]
                             for v in (base, native)])
        print("  dB, p99.9, chroma reduction %, shadow, edges",
              np.round([psnr, p999, 100 * (1 - after[1] / before[1]), *drift, *contrast[1]], 3))
        if not (psnr >= 60 and p999 <= 2 and np.all(after < before) and
                np.max(abs(drift)) <= 1 and np.min(contrast[1] - contrast[0]) >= -1):
            raise ValueError(f"Native output regression for {folder.name}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), Path(sys.argv[2]))
