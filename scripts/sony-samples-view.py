#!/usr/bin/env python3
"""Write a private comparison viewer. Optionally supply a previous run of the same RAWs."""
import base64
import csv
import json
from pathlib import Path
import sys


def collect(root, baseline=None):
    captures = json.loads((root / "captures.json").read_text())["captures"]
    if baseline is not None:
        previous = json.loads((baseline / "captures.json").read_text())["captures"]
        def sources(items):
            return [(c["digest"], c.get("pairedDigest")) for c in items]

        if sources(captures) != sources(previous):
            raise ValueError("Baseline RAWs, paired JPEGs or order differ")
        before = collect(baseline)
    with (root / "metrics.tsv").open() as stream:
        measurements = list(csv.DictReader(stream, delimiter="\t"))
    records = []
    for i, capture in enumerate(captures, 1):
        key = capture["key"]
        prefix = "C" if capture.get("pairedDigest") else "S"
        if key != f"{prefix}{i:02d}":
            raise ValueError("Unexpected sample sequence")
        camera = capture["camera"]
        variants = {}
        for row in measurements:
            if row["sample"] != key:
                continue
            name = row["profile"]
            if name not in ("camera", "default", "Camera ST", "Camera Standard", "autoWB"):
                raise ValueError("Unexpected profile")
            file = root / (key + "-" + name.replace(" ", "-") + ".jpg")
            variants[name] = dict(
                src="data:image/jpeg;base64," + base64.b64encode(file.read_bytes()).decode(),
                ev=row["medianEV"], tiles=int(row["midTiles"]),
                white=row.get("white255pct"),
                rgb=[round(float(row[c + "254pct"]), 3) for c in "RGB"],
            )
        if not {"default", "camera"}.issubset(variants):
            raise ValueError("Incomplete comparison")
        records.append(dict(key=key, variants=variants, model=camera["model"], paired=prefix == "C",
                            shot=capture.get("asShot"), auto=capture.get("automatic"),
                            lens=camera.get("lens") or capture.get("pairedLens") or "—", iso=camera.get("iso", "—"),
                            f=camera.get("aperture", 0), mm=camera.get("focalLength", 0),
                            seconds=camera.get("exposureTime", 0)))
        if baseline is not None:
            old = before[i - 1]["variants"]
            # Earlier B009 runs did not count all-white pixels.
            same_reference = all(old["camera"][k] == variants["camera"][k] for k in ("src", "ev", "tiles", "rgb"))
            if old.keys() != variants.keys() or not same_reference:
                raise ValueError(f"Baseline profiles or camera JPEG differ for {key}")
            records[-1]["before"] = {k: v for k, v in old.items() if k != "camera"}
    if not records:
        raise ValueError("No samples")
    return records


PAGE = """<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Redlamp · 实拍对照</title>
<style>
*{box-sizing:border-box}body{margin:auto;max-width:1450px;padding:22px 3%;background:#161617;color:#fafafa;
font:14px -apple-system,BlinkMacSystemFont,sans-serif;font-variant-numeric:tabular-nums}
header,nav,footer{display:flex;align-items:center;gap:12px;flex-wrap:wrap}
h1{font-size:18px;font-weight:590;margin:0 auto 0 0}button{border:0;color:#ddd;background:#303033;
font:inherit;cursor:pointer;padding:8px 14px;border-radius:20px}button:hover{background:#434347}
button[aria-pressed=true]{background:#f0f0f1;color:#151515}button:disabled{opacity:.4;cursor:default}
#caption,p{color:#aaa;font-size:13px;line-height:1.65}main{margin:auto;position:relative;max-width:min(100%,102vh);
border-radius:10px;overflow:hidden}main img{display:block;width:100%;aspect-ratio:1.5}
#right{position:absolute;inset:0;clip-path:inset(0 0 0 var(--p,50%))}
main:after{content:'';position:absolute;left:var(--p,50%);top:0;bottom:0;width:2px;background:#fff9;pointer-events:none}
main input{position:absolute;inset:0;cursor:ew-resize;opacity:0;width:100%;height:100%;margin:0}
main:focus-within{outline:2px solid #76abf9}main span{position:absolute;bottom:12px;left:12px;
background:#121214bf;padding:7px 12px;border-radius:20px;font-size:12px;pointer-events:none}
#profile{left:auto;right:12px}nav{justify-content:center;margin:18px 0;gap:8px}
nav button{padding:3px;border-radius:8px;position:relative}nav img{width:clamp(55px,12vw,110px);
display:block;border-radius:6px}nav small{position:absolute;left:5px;bottom:5px;background:#0009;border-radius:5px;
padding:1px 4px;color:white}footer{justify-content:center;color:#bbb;gap:22px}strong{color:white;font-weight:540}
footer~p{text-align:center;font-size:12px}#white:empty{display:none}#ev.high{color:#ffbf78}
</style>
<header><h1>Redlamp　/　实拍对照</h1><button id="baseline" hidden>修复前后</button><button id="normal">默认外观</button>
<button id="st">Camera ST</button><button id="wb" hidden>自动白平衡</button></header><p id="caption"></p>
<main><img id="left" alt="相机内嵌 JPEG"><img id="right" alt="Redlamp 输出">
<span id="reference">相机内嵌 JPEG</span><span id="profile"></span>
<input type="range" min="0" max="100" value="50" aria-label="拖动比较左右两侧照片"></main>
<nav aria-label="选择样片"></nav>
<footer><div>中间调差异　<strong id="ev"></strong></div>
<div><span id="source">相机</span> R / G / B　<strong id="ref"></strong></div><div>Redlamp R / G / B　<strong id="out"></strong></div></footer>
<p id="white"></p><p>拖动分界线比较同一张照片。中间调差异以机内 JPEG 为基准，橙色表示超过 0.3 EV。<br>
RGB 表示各通道达到 254 或 255 的像素占比。相机 JPEG 的裁边、镜头修正和曲线可能不同。</p>
<script>
const rows=DATA_HERE, $=s=>document.querySelector(s), menu=$('nav')
let index=0, compareEdits=!!rows[0].before, preferred=compareEdits&&!rows[0].paired?'matching':'default'
$('#baseline').hidden=!compareEdits
$('#baseline').onclick=()=>{compareEdits=!compareEdits;show(index)}
rows.forEach(({key,variants},i)=>{
  const button=document.createElement('button'), image=new Image(), label=document.createElement('small')
  label.textContent=key; image.src=variants.camera.src;image.alt=''
  button.append(image,label);button.onclick=()=>show(i);menu.append(button)
})
function show(i){
  index=i
  const r=rows[i], variants=r.variants, profile=variants['Camera Standard']?'Camera Standard':'Camera ST'
  const wanted=preferred==='matching'?profile:preferred
  const name=variants[wanted]?wanted:'default', current=variants[name]
  const wb=name==='autoWB'?r.auto:r.shot
  $('#caption').textContent=[r.key,r.model,r.lens,Math.round(r.mm)+' mm','ƒ/'+Number(r.f.toFixed(1)),
    r.seconds>=0.5?Number(r.seconds.toFixed(3))+' s':r.seconds>0?'1/'+Math.round(1/r.seconds)+' s':'—','ISO '+r.iso,
    wb?Math.round(wb.temperature)+' K · 色调 '+wb.tint.toFixed(1):null,current.tiles+' 个中间调样区'].filter(Boolean).join('　·　')
  const ref=compareEdits?r.before[name]:variants.camera
  $('#baseline').setAttribute('aria-pressed',compareEdits)
  $('#source').textContent=compareEdits?'修复前':'相机'
  $('#reference').textContent=$('#left').alt=compareEdits?'修复前':r.paired?'同拍 JPG':'相机内嵌 JPEG'
  $('#left').src=ref.src;$('#right').src=current.src
  $('#profile').textContent=(compareEdits?'修复后 · ':'')+(name==='default'?'Redlamp 默认':name==='autoWB'?'默认 · 自动白平衡':name)
  $('#st').textContent=profile
  $('#st').disabled=!variants[profile]
  $('#wb').hidden=!variants.autoWB
  $('#wb').setAttribute('aria-pressed',name==='autoWB')
  $('#normal').setAttribute('aria-pressed',name==='default');$('#st').setAttribute('aria-pressed',name===profile)
  const value=Number(current.ev)
  const ev=v=>Number.isFinite(v)?(v>0?'+':'')+v.toFixed(3)+' EV':'样区不足'
  $('#ev').textContent=(compareEdits?ev(Number(ref.ev))+' → ':'')+ev(value)
  $('#white').textContent=current.white&&ref.white?
    '三通道均为 255 的像素占比　'+ref.white+' %　→　'+current.white+' %':''
  $('#ev').classList.toggle('high',Math.abs(value)>0.3)
  $('#ref').textContent=ref.rgb.join(' / ')+' %';$('#out').textContent=current.rgb.join(' / ')+' %'
  Array.from(menu.children).forEach((b,n)=>b.setAttribute('aria-pressed',i===n))
}
$('#wb').onclick=()=>{preferred='autoWB';show(index)}
$('#normal').onclick=()=>{preferred='default';show(index)}
$('#st').onclick=()=>{preferred='matching';show(index)}
$('input').oninput=e=>$('main').style.setProperty('--p',e.target.value+'%')
show(0)
</script></html>"""


if __name__ == "__main__":
    directory = Path(sys.argv[1])
    baseline = Path(sys.argv[2]) if len(sys.argv) > 2 else None
    data = json.dumps(collect(directory, baseline), allow_nan=False).replace("<", r"\u003c")
    (directory / "compare.html").write_text(PAGE.replace("DATA_HERE", data))
