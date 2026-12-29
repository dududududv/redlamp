"""B019: measure fixed 1:1 crops exported by noise-iso-regression.swift (NumPy only)."""
from pathlib import Path
import sys

import numpy as np


# Road, shadow, number and lettering/pattern. Rectangles are x, y, width, height.
PATCHES = {
    100: ((160, 640, 384, 128), (704, 464, 64, 32), (131, 291, 74, 77), (282, 277, 176, 77)),
    800: ((160, 704, 384, 80), (450, 302, 54, 32), (585, 425, 98, 87), (370, 370, 170, 160)),
    5000: ((16, 16, 176, 160), (820, 413, 68, 40), (980, 420, 170, 108), (351, 40, 190, 200)),
    8000: ((128, 96, 384, 128), (1120, 381, 80, 28), (680, 526, 71, 93), (696, 596, 168, 70)),
}


SUGGESTED = {100: (0, 25), 800: (30, 35), 5000: (34, 43), 8000: (35, 45)}


def read(path):
    data = np.memmap(path, mode="r", dtype="<u2", shape=(800, 1280, 4))
    return data[:, :, :3].astype(np.float32) / 257


def patch(image, area):
    x, y, w, h = area
    return image[y:y+h, x:x+w]


def channels(rgb):
    r, g, b = rgb.transpose(2, 0, 1)
    return np.stack([0.228975*r + 0.691739*g + 0.079286*b, r-g, b-g], axis=2)


def blocks(image, side):
    h, w = image.shape[:2]
    return image.reshape(h//side, side, w//side, side, -1).mean(axis=(1, 3))


def noise(road):
    cells = blocks(road, 8)
    residual = road - cells.repeat(8, axis=0).repeat(8, axis=1)
    fine = np.sqrt(np.mean(residual**2, axis=(0, 1)))
    # Local chroma differences between neighbouring cells catch coarser mottling.
    coarse = np.concatenate([np.diff(cells[:, :, 1:], axis=axis).reshape(-1, 2) for axis in (0, 1)])
    chroma = cells[:, :, 1:]
    distance = np.linalg.norm(chroma - np.median(chroma, axis=(0, 1)), axis=2)
    return fine[0], np.linalg.norm(fine[1:]), np.sqrt(np.mean((coarse**2).sum(axis=1))), np.percentile(distance, 99)


def contrast(base, current):
    # Select strong transitions only once, on the unfiltered reference.
    def differences(image):
        y = channels(image)[:, :, 0]
        return np.concatenate([(y[4:] - y[:-4]).ravel(), (y[:, 4:] - y[:, :-4]).ravel()])
    before, after = differences(base), differences(current)
    strong = np.abs(before) > 50
    if strong.sum() < 100:
        raise ValueError("Insufficient number or pattern edges")
    return 100 * (after[strong] * np.sign(before[strong])).sum() / np.abs(before[strong]).sum()


def measure(folder):
    print("iso luma color Ynoise Cnoise Cblocks C99 shadowRG shadowBG number% texture%")
    for iso, (flat, shadow, number, texture) in PATCHES.items():
        base = read(folder / f"{iso}-0-0.rgba16")
        results = {}
        paths = folder.glob(f"{iso}-*.rgba16")
        for path in sorted(paths, key=lambda p: list(map(int, p.stem.split("-")))):
            current = read(path)
            delta = channels(patch(current, shadow) - patch(base, shadow)).mean(axis=(0, 1))
            edges = [contrast(patch(base, box), patch(current, box)) for box in (number, texture)]
            values = [*noise(channels(patch(current, flat))), *delta[1:], *edges]
            results[tuple(map(int, path.stem.split("-")[1:]))] = np.array(values)
            print(*path.stem.split("-"), *(f"{value:.3f}" for value in values))

        # Regression limits for these exact crops, not universal image quality thresholds.
        off, default, selected = results[0, 0], results[0, 25], results[SUGGESTED[iso]]
        if not np.all(np.isfinite(selected)) or not np.all(selected[:4] < off[:4]):
            raise ValueError(f"ISO {iso}: check flat-field noise and chroma patches")
        if iso > 100 and not np.all(selected[:4] < default[:4]):
            raise ValueError(f"ISO {iso}: did not improve upon the default")
        if np.max(abs(selected[4:6])) > 1 or np.min(selected[6:] / default[6:]) < 0.90:
            raise ValueError(f"ISO {iso}: check shadow colour and texture")


def quality(folder):
    """B105. Compare full-precision P3 crops from the --quality run."""
    areas = {iso: (flat, number, texture) for iso, (flat, _, number, texture) in PATCHES.items()}
    areas[12800] = (32, 24, 320, 128), (551, 321, 189, 168), (305, 370, 210, 181)
    print("iso process Ynoise Cnoise edge% texture%")
    for iso in (100, 8000, 12800, 5000):
        flat, number, texture = areas[iso]

        def load(process, strength):
            path = folder / f"{iso}-{process}-{strength}.rgba16"
            if path.stat().st_size != 800 * 1280 * 8:
                raise ValueError(f"Invalid size: {path}")
            return read(path)

        off = load(28, 0)
        if not np.array_equal(off, load(29, 0)):
            raise ValueError(f"ISO {iso}: disabled denoising changed")
        before, after = load(28, 25), load(29, 25)
        if iso == 100 and not np.array_equal(before, after):
            raise ValueError("Low-ISO control changed")
        scores = []
        for version, current in ((28, before), (29, after)):
            rgb = patch(current, flat)
            y, x = np.indices(rgb.shape[:2])
            plane = np.stack((x.ravel(), y.ravel(), np.ones(x.size)), axis=1)
            values = channels(rgb).reshape(-1, 3)
            residual = values - plane @ np.linalg.lstsq(plane, values, rcond=None)[0]
            sd = residual.std(axis=0)
            edges = [contrast(patch(off, box), patch(current, box)) for box in (number, texture)]
            score = np.array([sd[0], np.linalg.norm(sd[1:]), *edges])
            print(iso, version, *(f"{v:.3f}" for v in score))
            scores.append(score)
        ratio = scores[1] / scores[0]
        if not np.all(np.isfinite(ratio)) or max(ratio[:2]) > 1.05 or min(ratio[2:]) < 0.95:
            raise ValueError(f"ISO {iso}: noise or edges regressed")
        if iso in (8000, 12800) and ratio[1] > 0.95 and min(ratio[2:]) < 1.05:
            raise ValueError(f"ISO {iso}: no 5% improvement")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--quality":
        quality(Path(sys.argv[2]))
    else:
        measure(Path(sys.argv[1]))
