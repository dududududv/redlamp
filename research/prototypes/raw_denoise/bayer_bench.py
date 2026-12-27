"""B025. One model and one real sensor crop per process. No network access or photo writes."""

import argparse
import hashlib
import json
from pathlib import Path
from statistics import median
import sys
import time

import numpy as np
import torch

from run_models import PMRID


def check(path, digest):
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError(f"Unexpected model file: {path.name}")


def protect_edges(raw, estimate, tile, a, b):
    """Blend once per Bayer quad. Use both greens to avoid mistaking CFA colour for texture."""
    from scipy.ndimage import gaussian_filter, maximum_filter, uniform_filter
    greens = [estimate[y::2, x::2] for y, x in np.argwhere(tile == 1)]
    green = (greens[0] + greens[1]) * 0.5
    sigma = np.maximum(np.sqrt(np.maximum(green, 0) * np.float32(a[1]) + np.float32(b[1])), 1e-5)
    smooth = gaussian_filter(green, 1)
    gradient = np.hypot(*np.gradient(smooth)) / sigma
    edges = gaussian_filter(np.clip(maximum_filter(gradient, 5) - 0.4, 0, 1), 1.5)
    # From 55% on flats down to 15% near strong edges, followed by 20/25 in Redlamp.
    amount = (0.55 - 0.40 * edges).repeat(2, axis=0).repeat(2, axis=1)
    delta = (estimate - raw) * amount
    # In deep shadow the network can shift the channel means. Keep most of the
    # low-frequency colour of the original, filtering each phase independently.
    dark = np.clip(3 - smooth / sigma, 0, 1)
    preserve = (0.75 * gaussian_filter(dark, 1.5)).repeat(2, axis=0).repeat(2, axis=1)
    h, w = raw.shape
    bias = uniform_filter(delta.reshape(h // 2, 2, w // 2, 2), (17, 1, 17, 1))
    return (raw + delta - bias.reshape(raw.shape) * preserve).astype(np.float32)


def load(name, root, device):
    if name in ("pmrid", "pmrid16", "guided"):
        folder = root / "PMRID"
        check(folder / "models/net_torch.py", "56290ec2bc430c58c16345bcac4ed14381b8f059fc1fe66428438bb0bb328970")
        check(folder / "models/torch_pretrained.ckp", "9361614f3514d27351d81909f2215c0fdc38619c0288d936b7266485ac106c14")
        model = PMRID(device=device, folder=folder)
        if name != "pmrid":
            model.net.half()
        return model
    sys.path.insert(0, str(Path(__file__).parent / "models"))
    import autoshade_raw as auto
    folder = root / "autoshade"
    check(folder / auto.WEIGHTS, auto.WEIGHTS_SHA256)
    net = auto.load_model(folder, device)
    return lambda raw, tile, a, b: auto.denoise(raw, tile, net, device, a, b, field=name == "autoshade")


def run(root, iso, name, device):
    folder = root / str(iso)
    raw = np.fromfile(folder / "source.f32", dtype="<f4").reshape(1024, 1536)
    tile = np.array(json.loads((folder / "pattern.json").read_text())).reshape(2, 2)
    noise = json.loads((folder / "noise.json").read_text())
    a, b = (np.asarray(noise[key], dtype=np.float64) for key in ("a", "b"))
    if not np.array_equal(tile, [[0, 1], [1, 2]]) or a.shape != (3,) or b.shape != (3,):
        raise ValueError("Expected RGGB with RGB noise coefficients")
    if not (np.isfinite(raw).all() and np.isfinite([a, b]).all() and min(a) > 0 and min(b) >= 0):
        raise ValueError("Bad mosaic or noise model")
    if name == "guided":
        import scipy.ndimage  # exclude import time from the first frame
    start = time.perf_counter()
    model = load(name, root, device)
    if device == "mps":
        torch.mps.synchronize()
    print("load_ms", (time.perf_counter() - start) * 1000)
    times = []
    with torch.inference_mode():
        for iteration in range(6):
            start = time.perf_counter()
            out = model(raw, tile, a, b)
            if name == "guided":
                out = protect_edges(raw, out, tile, a, b)
            if device == "mps":
                torch.mps.synchronize()
            times.append(1000 * (time.perf_counter() - start))
            if out.shape != raw.shape or not np.isfinite(out).all():
                raise ValueError("Invalid mosaic")
            if iteration == 0:
                first = out.copy()
            elif not np.allclose(first, out, atol=1e-5, rtol=1e-5):
                raise ValueError("Inconsistent repeat")
    print(iso, name, device, "first_ms", times[0], "median_ms", median(times[1:]), "runs", times[1:])
    print("range", out.min(), out.max())
    suffix = "" if device == "mps" else "-cpu"
    first.astype("<f4").tofile(folder / f"{name}{suffix}.f32")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("iso", type=int, choices=[5000, 6400, 8000])
    parser.add_argument("name", choices=["autoshade", "nofield", "pmrid", "pmrid16", "guided"])
    parser.add_argument("--device", choices=["cpu", "mps"], default="mps")
    args = parser.parse_args()
    run(args.root.resolve(), args.iso, args.name, args.device)
