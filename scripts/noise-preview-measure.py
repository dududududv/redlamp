"""B027: judge the displayed area against the same crop from a fully denoised mosaic."""

from pathlib import Path
import sys

import numpy as np


def read(folder, mode):
    return np.fromfile(folder / f"{mode}.rgba16", dtype="<u2").reshape(800, 1280, 4)[:, :, :3].astype(float) / 257


def compare(folder, label, a, b):
    diff = np.abs(a - b)
    rms = np.sqrt((diff ** 2).mean())
    p999 = np.percentile(diff, 99.9)
    print(folder.name, label, "RMS / p99.9 / max", np.round([rms, p999, diff.max()], 5))
    # Display code values on the B025 0..255 scale. Compare all channels, including outliers.
    if not (rms < 0.05 and p999 < 0.5 and diff.max() < 4):
        raise ValueError(f"{folder.name} {label} mismatch")


if __name__ == "__main__":
    for name in ("ILCE-7M5-8000", "ILCE-7CR-5000", "ILCE-6700-6400"):
        folder = Path(sys.argv[1]) / name
        first = read(folder, "preview")
        compare(folder, "center", first, read(folder, "full"))
        compare(folder, "bottom right", read(folder, "corner"), read(folder, "cornerFull"))
        compare(folder, "drag overlap", first[:-64, 96:], read(folder, "pan")[64:, :-96])
