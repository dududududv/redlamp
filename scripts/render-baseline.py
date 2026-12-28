"""R001. Validate two local runs of three processes each. Needs NumPy and Pillow.

Keep input/output hashes and raw buffers in build/. Optionally check retained
B096 full-size 16-bit sRGB payloads using its local payloads.json.
"""
import argparse
import hashlib
import io
import json
from pathlib import Path
from statistics import median
import sys

import numpy as np
from PIL import Image, ImageCms


def grid(rgb):
    # Equal fractions of each frame: camera margins are not the RAW margins.
    h, w = rgb.shape[:2]
    rows = ((np.arange(640) + .5) * h / 640).astype(int)
    cols = ((np.arange(960) + .5) * w / 960).astype(int)
    sampled = rgb[rows[:, None], cols].astype('f')
    if rgb.dtype == np.float16:
        assert np.isfinite(rgb).all()
    else:
        v = sampled / np.iinfo(rgb.dtype).max
        sampled = np.where(v <= .04045, v / 12.92, ((v + .055) / 1.055) ** 2.4)
    assert sampled.max() - sampled.min() > .01
    return sampled.reshape(64, 10, 96, 10, 3).mean(axis=(1, 3)) * 255


def tiff(path, size):
    with Image.open(path) as image:
        tags = image.tag_v2
        assert image.size == size and tags[258] == (16, 16, 16)
        assert tags[259] == 1 and tags[262] == 2 and tags.get(284, 1) == 1
        assert tags.get(274, 1) == 1
        profile = ImageCms.ImageCmsProfile(io.BytesIO(image.info['icc_profile']))
        assert 'sRGB' in ImageCms.getProfileDescription(profile)
        offsets, sizes = tags[273], tags[279]
        assert all(a + b == c for a, b, c in zip(offsets, sizes, offsets[1:]))
        assert sum(sizes) == size[0] * size[1] * 6
    with path.open('rb') as stream:
        endian = '>u2' if stream.read(2) == b'MM' else '<u2'
    return np.memmap(path, mode='r', offset=offsets[0], dtype=endian, shape=(*size[::-1], 3))


def read_run(folder, model):
    stats, sizes, hashes, grids = {}, {}, {}, {}
    info = None
    for line in folder.with_suffix('.tsv').read_text().splitlines():
        name, *fields = line.split('\t')
        if name == 'info':
            info = fields
            continue
        if name == 'header':
            sizes[name] = tuple(map(int, fields))
            continue
        ms, w, h, current, peak = fields
        sizes[name] = (int(w), int(h))
        stats[name] = (float(ms), int(current)/2**20, int(peak)/2**20)
    assert info == [model, '24', '6'], info
    assert sizes['fit'] == sizes['edited'] == sizes['editedPreview'] == sizes['defaultPreview']
    assert sizes['fit'][0] == sizes['library'][0] == 2048 and sizes['grid'][0] == 384
    assert sizes['open'] == sizes['write'] == sizes['export'] and sizes['detail'] == (1024, 1024)
    for name in ('grid', 'library', 'camera', 'fit', 'detail', 'edited', 'editedPreview', 'defaultPreview',
                 'gridCache', 'libraryCache', 'editedPreviewCache', 'defaultPreviewCache'):
        frame = name in ('fit', 'detail', 'edited')
        dtype, suffix = (np.float16, '.half') if frame else (np.uint8, '.rgba')
        pixels = np.fromfile(folder / (name + suffix), dtype=dtype).reshape(*sizes[name][::-1], 4)
        hashes[name] = hashlib.sha256(pixels).hexdigest()
        grids[name] = grid(pixels[:, :, :3])
    output = tiff(folder / 'result.tif', sizes['export'])
    hashes['export'] = hashlib.sha256(output).hexdigest()
    # D65 linear sRGB to Display P3. Use the same grid in each color space.
    grids['export'] = grid(output) @ np.array([
        [.822462, .177538, 0], [.033194, .966806, 0], [.017083, .072397, .910520]
    ]).T
    assert hashes['fit'] != hashes['edited']
    comparisons = [('library', 'fit'), ('defaultPreview', 'fit'), ('fit', 'export'),
                   ('editedPreview', 'edited'), ('edited', 'fit'), ('libraryCache', 'fit'),
                   ('libraryCache', 'library'), ('defaultPreviewCache', 'fit'), ('editedPreviewCache', 'edited')]
    mae = {f'{a}-{b}': round(float(abs(grids[a] - grids[b]).mean()), 4) for a, b in comparisons}
    return stats, sizes, hashes, mae


def main(root, reference, against):
    private = {}
    for key, model in [('QA00', 'ILCE-7M5'), ('QA02', 'ILCE-7CR')]:
        runs = [read_run(root / f'{key}-{r}', model) for r in (1, 2, 3)]
        stats, sizes, hashes, mae = runs[0]
        for _, dims, digests, _ in runs[1:]:
            assert dims == sizes
            assert digests == hashes, [name for name in hashes if digests[name] != hashes[name]]
        if reference:
            assert hashes['export'] == reference[f'redlamp/1-0/{key}.tif']
        if against is not None:
            assert hashes == against[key], [name for name in hashes if hashes[name] != against[key].get(name)]
        private[key] = hashes
        print(model, 'same camera preview:', hashes['camera'] == hashes['library'], 'linear RGB MAE:', mae)
        print('stage  width×height  times_ms  median_ms  current_MiB  max_peak_MiB')
        print('header', sizes['header'])
        for name in stats:
            times, current, peaks = zip(*(run[0][name] for run in runs))
            print(name, sizes[name], [round(t, 2) for t in times], round(median(times), 2),
                  round(median(current), 1), round(max(peaks), 1))
        for stages in [('open', 'fit'), ('export', 'write')]:
            print('+'.join(stages), round(median(sum(run[0][s][0] for s in stages) for run in runs), 2))
    (root / 'hashes.json').write_text(json.dumps(private, indent=2) + '\n')


if __name__ == '__main__':
    if not __debug__:
        sys.exit('Run without -O so validation is enabled.')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("reference", nargs="?", type=Path, help="B096 payloads.json")
    parser.add_argument("--against", type=Path, help="Compare to an earlier R001 hashes.json")
    args = parser.parse_args()
    main(args.root, json.loads(args.reference.read_text()) if args.reference else None,
         json.loads(args.against.read_text()) if args.against else None)
