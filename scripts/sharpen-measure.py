"""B020. Compare full-resolution exports and canvas frames from sharpen-regression.swift."""
from pathlib import Path
import runpy
import sys

import numpy as np


# Keep the subjects, colour weights and noise statistic identical to the B019 measurements.
b019 = runpy.run_path(str(Path(__file__).with_name("noise-iso-measure.py")))
PATCHES, read, patch, channels, noise, contrast = (
    b019[key] for key in ("PATCHES", "read", "patch", "channels", "noise", "contrast")
)
LABELS = ("off", "default", "detail", "masked", "balanced", "strong", "strong-balanced")


def overshoot(base, edited):
    """Excess beyond a strong transition's unsharpened five-pixel range, in either direction."""
    def excess(a, b):
        start = np.abs(a[:, 4:] - a[:, :-4]) > 50
        before = np.lib.stride_tricks.sliding_window_view(a, 5, axis=1)[start]
        after = np.lib.stride_tricks.sliding_window_view(b, 5, axis=1)[start]
        high = after.max(axis=1) - before.max(axis=1)
        low = before.min(axis=1) - after.min(axis=1)
        return np.maximum(0, np.maximum(high, low))

    edges = np.concatenate([excess(base, edited), excess(base.T, edited.T)])
    return np.percentile(edges, 99)


def parity(frame, exported):
    pixels = np.fromfile(frame, dtype="<f2").reshape(800, 1280, 4)
    if not np.isfinite(pixels).all():
        raise ValueError(f"Invalid frame: {frame.name}")
    linear = np.clip(pixels[:, :, :3].astype(np.float32), 0, 1)
    p3 = np.where(linear <= 0.0031308, 12.92 * linear, 1.055 * linear**(1 / 2.4) - 0.055)
    delta = np.abs(p3 * 255 - exported)
    return delta.mean(), np.percentile(delta, 99.9), delta.max()


def measure(folder):
    print("ISO setting Ynoise overshoot99 number% texture% diffMean diff99.9 diffMax")
    for iso, (flat, _, number, texture) in PATCHES.items():
        base = read(folder / f"{iso}-off.rgba16")
        luma = channels(base)[:, :, 0]
        results = {}
        for label in LABELS:
            path = folder / f"{iso}-{label}.rgba16"
            current = read(path)
            grain = noise(channels(patch(current, flat)))[0]
            halo = overshoot(luma, channels(current)[:, :, 0])
            edges = [contrast(patch(base, box), patch(current, box)) for box in (number, texture)]
            diff = parity(path.with_suffix(".f16"), current)
            results[label] = (grain, halo, *edges)
            print(iso, label, *(f"{v:.4f}" for v in (grain, halo, *edges, *diff)))
            if not (diff[0] < 0.05 and diff[1] < 0.3 and diff[2] < 2):
                raise ValueError(f"{path.name}: preview and export disagree")

        # Local regression bounds for these four fixed crops only.
        for original, balanced in (("default", "balanced"), ("strong", "strong-balanced")):
            grain, halo, subject, pattern = results[balanced]
            if not (grain <= results["off"][0] * 1.005 and halo < results[original][1]
                    and min(subject, pattern) > 100):
                raise ValueError(f"{iso}-{balanced}: check grain, overshoot and texture")


def measure_edges(folder):
    """B106. Two A7CR 1:1 crops with fixed framing and noise settings."""
    for iso, box in [(1250, (763, 204, 460, 385)), (12800, (920, 300, 352, 490))]:
        base = read(folder / f"{iso}-off.rgba16")
        reference = patch(base, box)
        y0 = channels(reference)[:, :, 0]
        print("ISO strength overshoot99 edge% diffMean diff99.9 diffMax")
        previous = 0
        for label in ("off", "20", "40", "80", "150", "reset"):
            path = folder / f"{iso}-{label}.rgba16"
            current = read(path)
            area = patch(current, box)
            halo = overshoot(y0, channels(area)[:, :, 0])
            detail = contrast(reference, area)
            diff = parity(path.with_suffix(".f16"), current)
            print(iso, label, *(f"{v:.4f}" for v in (halo, detail, *diff)))
            # Local limits for these two crops. The +2 EV night crop already peaks at 2.91 with sharpening off.
            if not (diff[0] < 0.05 and diff[1] < 0.3 and diff[2] < (3 if iso == 12800 else 2)):
                raise ValueError(f"{path.name}: preview and export disagree")
            if label.isnumeric() and not (detail > previous and halo < 0.04 * int(label)):
                raise ValueError(f"{path.name}: check contrast and overshoot")
            previous = detail
            if label == "reset":
                for suffix in ("rgba16", "f16"):
                    if (folder / f"{iso}-off.{suffix}").read_bytes() != (folder / f"{iso}-reset.{suffix}").read_bytes():
                        raise ValueError(f"{iso}: disabling sharpening failed to restore {suffix}")


def timings(log):
    samples = {}
    for line in log.read_text().splitlines():
        fields = line.split()
        if len(fields) == 4 and fields[-1] == "seconds":
            name, stage, duration, _ = fields
            samples.setdefault((name, stage), []).append(float(duration) * 1000)
    print("ISO default/ balanced median ms (preview, export)")
    for iso in PATCHES:
        values = []
        for stage in ("preview", "export"):
            for setting in ("default", "balanced"):
                runs = samples[f"{iso}-{setting}", stage][1:]
                if len(runs) != 6:
                    raise ValueError(f"{iso}: missing timings")
                values.append(np.median(runs))
        print(iso, *(f"{v:.3f}" for v in values))


if __name__ == "__main__":
    if sys.argv[2:] == ["--edges"]:
        measure_edges(Path(sys.argv[1]))
        sys.exit(0)
    measure(Path(sys.argv[1]))
    if len(sys.argv) > 2:
        timings(Path(sys.argv[2]))
