"""B029 fixed crops. Run with Pillow and NumPy, passing baseline and candidate directories."""
import argparse
from pathlib import Path

import numpy as np
from PIL import Image, ImageChops

# Each entry gives an inspection crop and one or more opaque control regions.
# True means fully edited. Predicates use only the unedited reference.
CASES = [
    ("wheel", "前轮", 990, 1170, [
        ("轮外路面", True, (1100, 1190, 1240, 1217), None),
        ("轮胎内部", False, (1145, 1246, 1200, 1270), None)]),
    ("fence", "铁丝网", 1800, 1800, [
        ("网面与喇叭", True, (2000, 1850, 2400, 2100), None),
        ("车旁路面", True, (1870, 1875, 1910, 1905), None)]),
    ("rail", "楼顶栅栏", 3210, 0, [
        ("栏杆空隙", True, (3250, 218, 3310, 244), None)]),
    ("rail", "楼面与深蓝天空", 1120, 240, [
        ("深蓝天空", True, (1420, 60, 1900, 640), None),
        ("浅色外墙", False, (30, 110, 560, 810), None)]),
    ("branch", "逆光细枝", 460, 60, [
        ("枝间亮隙", True, (460, 60, 860, 360), lambda a: a.min(2) > 248),
        ("深色枝条", False, (460, 60, 860, 360), lambda a: a.mean(2) < 128)]),
    ("trees", "秋叶", 2140, 730, [
        ("叶间亮隙", True, (2160, 730, 2510, 900), lambda a: a.min(2) > 207),
        ("树冠下部亮隙", True, (2140, 900, 2540, 1030), lambda a: a.min(2) > 207),
        ("暗叶", False, (2140, 730, 2540, 1030), lambda a: a.mean(2) < 120)]),
    ("trees", "林后远山", 3500, 825, [
        ("浅色山坡", False, (3500, 941, 3900, 1010), None)]),
    ("sky", "飞机涂装", 390, 1330, [
        ("机身色带", False, (400, 1425, 710, 1540), None)]),
    ("sky", "机尾标志", 2700, 1020, [
        # Three boxes stay inside the sloping tail. A single bounding
        # rectangle includes real sky at the top left and bottom right.
        ("左侧描边", False, (2816, 1110, 2880, 1180), lambda a: a.min(2) > 90),
        ("中间描边", False, (2860, 1065, 2960, 1288), lambda a: a.min(2) > 90),
        ("右侧描边", False, (2950, 1100, 3012, 1180), lambda a: a.min(2) > 90)]),
    ("sky", "山脊", 850, 2020, [
        ("山体", False, (850, 2020, 1250, 2320), lambda a: a[:, :, 1] < 99),
        ("山上天空", True, (850, 2020, 1250, 2320), lambda a: a[:, :, 1] > 109)]),
]


def load(run, case, baseline):
    frames = {}
    for key in ("base", "mask", "edit", "dark"):
        with Image.open(run / f"{case}-{key}.png") as image:
            frames[key] = image.convert("L" if key == "mask" else "RGB")
    size = frames["base"].size
    if baseline and frames["mask"].size == (32, 32) and not frames["mask"].getbbox():
        frames["mask"] = frames["mask"].resize(size)
    if size[0] != 4096 or size[1] < 2320 or any(frame.size != size for frame in frames.values()):
        raise ValueError(f"{case} missing full-size input in {run}")
    return frames


def measure(frames, box, take, target):
    alpha = np.asarray(frames["mask"].crop(box), dtype=float)[take] / 255
    ref = frames["dark" if target else "base"].crop(box)
    error = (np.asarray(frames["edit"].crop(box), dtype=float) - np.asarray(ref))[take]
    luma = abs(error @ [0.2126, 0.7152, 0.0722])
    return (100 * abs(alpha - target).mean(), luma.mean(), np.ptp(error, axis=1).mean(),
            np.percentile(luma, 95))


def compare(old, new):
    report = new / "compare.html"
    html = ['''<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>B029 蒙版边缘</title>
<style>body{margin:3%;background:#191919;color:#eee;font:15px system-ui}section{margin:2em 0}
div{display:grid;grid-template-columns:repeat(4,1fr);gap:6px}img{width:100%}
p{color:#ccc;font-variant-numeric:tabular-nums}header{position:sticky;top:0;padding:12px 0;background:#191919}</style>
<h1>B029 · 主体与天空边缘</h1><p>局部曝光 −1.5 EV。白色表示调整区域。各区依次列出平均蒙版偏差、亮度偏差、通道残差极差、亮度偏差 P95。</p>
<header><div><b>原图</b><b>修复前</b><b>修复后</b><b>新蒙版</b></div></header>''']
    # Local safety limits for repeats of these captures, not a general
    # ground-truth score for mixed pixels.
    limits = (5, 5, 3, 30)
    failed = []
    current = None
    for n, (case, title, x, y, checks) in enumerate(CASES):
        if case != current:
            before, after = load(old, case, True), load(new, case, False)
            for reference in ("base", "dark"):
                if ImageChops.difference(before[reference], after[reference]).getbbox():
                    raise ValueError(f"{case} {reference} control changed")
            if not ImageChops.difference(after["base"], after["dark"]).getbbox():
                raise ValueError(f"{case} local exposure has no effect")
            current = case
        html.append(f"<section><h2>{title}</h2><div>")
        for col, frame in enumerate([before["base"], before["edit"], after["edit"], after["mask"]]):
            filename = f"crop-{n}-{col}.png"
            frame.crop((x, y, x + 400, y + 300)).save(new / filename)
            html.append(f'<img src="{filename}">')
        html.append("</div>")
        for label, target, box, cut in checks:
            a = np.asarray(before["base"].crop(box))
            take = cut(a) if cut else np.ones(a.shape[:2], bool)
            if not take.any():
                raise ValueError(f"{label} empty control")
            values = [measure(run, box, take, target) for run in (before, after)]
            text = " → ".join("%.1f%% / %.1f / %.1f / %.1f" % row for row in values)
            print(label, take.sum(), text)
            status = "暗化" if target else "保留"
            if any(v > limit for v, limit in zip(values[1], limits)):
                failed.append(label)
                status += " · 超标"
            html.append(f"<p>{label}（{status}，{take.sum()} 像素） {text}</p>")
        html.append("</section>")
    report.write_text("\n".join(html) + "</html>", encoding="utf-8")
    if failed:
        raise SystemExit("超出复测范围 " + "、".join(failed))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    compare(args.baseline, args.candidate)
