"""B025. Compare native-resolution Release crops with the frozen B019 regions and operators."""

import importlib.util
from pathlib import Path
import re
from statistics import median
import sys

import numpy as np

spec = importlib.util.spec_from_file_location("b019", Path(__file__).with_name("noise-iso-measure.py"))
b019 = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b019)


# ISO 6400 is a night regression scene. Wall, deep shadow, left window and wiring.
PATCHES = {8000: b019.PATCHES[8000], 5000: b019.PATCHES[5000],
           6400: ((940, 212, 112, 128), (246, 674, 100, 58), (350, 335, 190, 255), (760, 441, 86, 102))}


def profile(path, inference=False):
    log = path.read_text()
    peak = int(re.search(r"(\d+) +peak memory footprint", log)[1]) / 2**20
    if inference:
        ms = [float(re.search(key + r" ([\d.]+)", log)[1]) for key in ("load_ms", "first_ms", "median_ms")]
    else:
        frames = [float(v) for v in re.findall(r"^render \d+ ([\d.]+)", log, re.M)]
        if len(frames) != 6:
            raise ValueError(f"Incomplete render timing in {path}")
        ms = [frames[0], median(frames[1:])]
    return [*ms, peak]


def read(path):
    if path.stat().st_size != 1280 * 800 * 8:
        raise ValueError(f"Wrong image size in {path}")
    return b019.read(path)


def measure(root):
    print("iso mode Ynoise Cnoise Cblocks C99 shadowRG shadowBG number% texture%")
    for iso in PATCHES:
        folder = root / str(iso)
        flat, shadow, number, texture = PATCHES[iso]
        if (folder / "off.rgba16").read_bytes() != (folder / "source.rgba16").read_bytes():
            raise ValueError("Sensor round trip changed pixels")
        reference = read(folder / "off.rgba16")
        results = {}
        for name in ("off", "iso", "pmrid", "pmrid16", "autoshade", "nofield", "guided"):
            current = read(folder / (name + ".rgba16"))
            delta = b019.channels(b019.patch(current, shadow) - b019.patch(reference, shadow)).mean(axis=(0, 1))
            edges = [b019.contrast(b019.patch(reference, box), b019.patch(current, box)) for box in (number, texture)]
            values = [*b019.noise(b019.channels(b019.patch(current, flat))), *delta[1:], *edges]
            if not np.isfinite(values).all():
                raise ValueError(f"Invalid metrics for {iso} {name}")
            print(iso, name, *(f"{value:.3f}" for value in values))
            results[name] = np.array(values)
        # Regression limits for these three scenes only. Never use them to tune a new scene.
        chosen, baseline = results["guided"], results["iso"]
        if not np.all(chosen[:4] < baseline[:4]):
            raise ValueError(f"ISO {iso}: noise or coarse chroma regression")
        if np.max(abs(chosen[4:6])) > 1 or np.min(chosen[6:] - baseline[6:]) < -1:
            raise ValueError(f"ISO {iso}: shadow cast or edge loss")

    print("iso mode render_first_ms median_ms MiB [model_load_ms first_ms median_ms MiB]")
    for iso in PATCHES:
        for name in ("iso", "pmrid", "pmrid16", "autoshade", "nofield", "guided"):
            values = profile(root / f"{iso}-{name}.log")
            if name != "iso":
                values += profile(root / f"{iso}-{name}-ai.log", inference=True)
            print(iso, name, *(f"{value:.1f}" for value in values))


if __name__ == "__main__":
    measure(Path(sys.argv[1]))
