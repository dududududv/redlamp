"""B018. Run with NumPy on the folder written by lens-optics-regression.swift.

The search strips are specific to these three shots, at a 2400 px long edge.
Measure each edge independently before and after the warp, without shading gain.
"""

from pathlib import Path
import sys

import numpy as np


# Approximate endpoints (x0, y0, x1, y1). Screen, trackside sign, barrier.
STRIPS = [
    ((370, 101, 832, 127), (370, 78, 832, 114)),
    ((1300, 367, 2330, 296), (1300, 361, 2330, 293)),
    ((65, 1188, 2310, 1263), (65, 1194, 2310, 1268)),
]


def load(folder, index, setting):
    path = folder / f"{index}-{setting}.rgba16"
    pixels = np.memmap(path, dtype="<u2", mode="r").reshape(-1, 2400, 4)
    if len(pixels) != (1599, 1601, 1601)[index]:
        raise ValueError(f"Unexpected frame size for {path}")
    return pixels[:, :, :3].astype(np.float32) / 65535


def edge_rms(image, index, corrected):
    x0, y0, x1, y1 = STRIPS[index][corrected]
    # Keep the whole uncorrected curve within the search band.
    half = 18 if index == 2 else 6
    points = []
    for x in range(x0, x1, 4):
        mid = round(y0 + (x - x0) * (y1 - y0) / (x1 - x0))
        rows = image[mid - half:mid + half + 1, x - 1:x + 2].mean(axis=1)
        # The yellow sign is best distinguished from concrete by its colour.
        v = rows[:, 0] - rows[:, 2] if index == 1 else rows[:, 1]
        grad = v[2:] - v[:-2]
        peak = grad.argmax()
        if grad[peak] < 0.07 or not 0 < peak < len(grad) - 1:
            continue
        weights = grad[peak - 1:peak + 2].clip(min=0)
        y = mid - half + 1 + peak + (weights[2] - weights[0]) / weights.sum()
        points.append((x, y))

    # Reject occlusions against a curved fit, then measure against a straight line.
    x, y = np.array(points).T
    for threshold in (2, 1, 0.75):
        fit = np.polyfit(x, y, 2)
        keep = abs(y - np.polyval(fit, x)) < threshold
        x, y = x[keep], y[keep]
    if len(x) < (x1 - x0) / 8 or np.ptp(x) < 0.9 * (x1 - x0):
        raise ValueError("Not enough of the reference edge was found")
    residual = y - np.polyval(np.polyfit(x, y, 1), x)
    return len(x), np.sqrt(np.mean(residual ** 2))


def fringes(image):
    # RGB edge displacement is a proxy. Compare distributions, not individual
    # edges: the warp changes the sampling grid and the visible field of view.
    values = []
    for view in (image, image.transpose(1, 0, 2)):
        h, w = view.shape[:2]
        y, x = np.where(abs(view[:, 2:, 1] - view[:, :-2, 1]) > 0.18)
        x += 1
        outer = (x - w / 2) ** 2 + (y - h / 2) ** 2 > 800 ** 2
        keep = outer & (x > 5) & (x < w - 6) & (y > 5) & (y < h - 6)
        strip = view[y[keep, None], x[keep, None] + np.arange(-5, 6)]
        delta = np.diff(strip, axis=1)
        step = strip[:, -1] - strip[:, 0]
        # One strong, nearly monotonic transition with near-neutral endpoints.
        good = (
            (abs(step).min(axis=1) > 0.21)
            & (abs(step).max(axis=1) < 0.84)
            & (np.ptp(strip[:, [0, -1]], axis=2).max(axis=1) < 0.15)
            & ((abs(delta).sum(axis=1) / (abs(step) + 1e-7)).max(axis=1) < 1.35)
            & (abs(delta[:, :, 1]).argmax(axis=1) == 5)
        )
        centroid = (delta[good] * np.arange(10)[None, :, None]).sum(axis=1) / step[good]
        values.append(abs(centroid[:, [0, 2]] - centroid[:, 1, None]))
    offsets = np.concatenate(values)
    if len(offsets) < 100:
        raise ValueError("Too few usable edges")
    return len(offsets), np.median(offsets, axis=0)


def corners(image):
    # Display P3 relative luminance. Same geometry for both sides of the comparison.
    h, w = (round(n * 0.05) for n in image.shape[:2])
    patches = [image[:h, :w], image[:h, -w:], image[-h:, :w], image[-h:, -w:]]
    v = np.array(patches, dtype=float)
    linear = np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)
    return 100 * (linear @ [0.228975, 0.691739, 0.079286]).mean(axis=(1, 2))


def main(folder):
    for i in range(len(STRIPS)):
        for corrected, key in enumerate(("off", "geometry")):
            image = load(folder, i, key)
            count, rms = edge_rms(image, i, corrected)
            edges, ca = fringes(image)
            print(i, key, f"line {count} RMS {rms:.3f} px, edges {edges} RG/BG {ca.round(3)} px")
        print(i, "corners %", corners(image).round(3), "->", corners(load(folder, i, "on")).round(3))


if __name__ == "__main__":
    main(Path(sys.argv[1]))
