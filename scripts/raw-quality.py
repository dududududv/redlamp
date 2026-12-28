"""B096, offline. Measure the uncompressed 16-bit exports, never rewrite images.
Usage: python3 scripts/raw-quality.py build/b096 (NumPy, SciPy, Pillow).
"""
from pathlib import Path
import hashlib
import io
import json
import sys

import numpy as np
from PIL import Image, ImageCms
from scipy import signal, ndimage

root = Path(sys.argv[1])
names = ['lr','apple','redlamp']
models = ['ILCE-7M5','ILCE-7M5','ILCE-7CR','ILCE-7CR','ILCE-6700']
# Subject and alternate detail as fractions of the Lightroom frame.
targets = [
    ((.560,.553),(.483,.410)), ((.492,.531),(.412,.499)),
    ((.596,.424),(.532,.367)), ((.327,.38),(.566,.702)),
    ((.177,.541),(.498,.343)),
]
weights = np.array([.2126, .7152, .0722],dtype=np.float32)

def pixels(path, i, e, name):
    with Image.open(path) as im:
        t = im.tag_v2
        w,h = im.size
        c = t[277]
        assert c in (3,4) and t[258] == (16,)*c and t[259]==1 and t[262]==2
        assert t.get(284,1)==1 and t.get(274,1)==1
        if name=='lr':
            assert t[272]==models[i] and 'Lightroom Classic' in t[305]
        assert (e==2048 and w==2048) or (e==0 and w>6100)
        assert abs(w/h - 1.5)<.015
        icc = ImageCms.ImageCmsProfile(io.BytesIO(im.info["icc_profile"]))
        assert 'sRGB' in ImageCms.getProfileDescription(icc)
        offsets, sizes = t[273], t[279]
        assert sum(sizes)==w*h*c*2 and offsets[-1]+sizes[-1]<=path.stat().st_size
        assert all(a+b==n for a,b,n in zip(offsets,sizes,offsets[1:]))
    with path.open('rb') as f:
        endian = '>u2' if f.read(2)==b'MM' else '<u2'
    return np.memmap(path, mode='r', dtype=endian, offset=offsets[0], shape=(h,w,c))

def grid(x, step=10):
    h,w = x.shape[:2]
    def index(n,bins):
        return ((np.arange(step*bins)+.5)*n/(bins*step)).astype(int)
    values=x[index(h,64)[:,None],index(w,96)].astype('f') / 257
    return values.reshape(64,step,96,step,3).mean(axis=(1,3))

def y(x):
    return (x.astype('f')/257)@weights

def patch(x, center, r):
    a,b=center
    return y(x[b-r:b+r,a-r:a+r])

def align(x, frame, pos):
    # Native-pixel translation only. Account for active-area margins and small lens shifts.
    px,py=pos
    def point(a):return (int(px*a.shape[1]),int(py*a.shape[0]))
    center=point(x)
    if x is frame:return [*center,1.]
    def band(a):
        return ndimage.gaussian_filter(a,1)-ndimage.gaussian_filter(a,6)
    ref=band(patch(frame,point(frame),160))[12:-12,12:-12]
    ref-=ref.mean()
    area=band(patch(x,center,320))
    num=signal.correlate(area,ref,mode='valid',method='fft')
    energy=signal.correlate(area*area,np.ones_like(ref),mode='valid',method='fft')
    corr=num/np.sqrt(np.maximum(energy,1)*np.sum(ref*ref))
    j,k=np.unravel_index(corr.argmax(),corr.shape)
    return [int(center[0]+k-corr.shape[1]//2),int(center[1]+j-corr.shape[0]//2),round(float(corr[j,k]),3)]

results=[]
payloads={}
for i in range(5):
    sources={n:pixels(root/n/'1-0'/f'QA0{i}.tif',i,0,n)[:,:,:3] for n in names}
    ref=grid(sources['lr'])
    for n,x in sources.items():
        h,w=x.shape[:2]
        g=grid(x)
        per_channel=0
        white=0
        black=0
        for start in range(0,h,128):
            rgb=x[start:start+128]
            hi=rgb==65535
            per_channel+=np.count_nonzero(hi.any(axis=2))
            white+=np.count_nonzero(hi.all(axis=2))
            black+=np.count_nonzero((rgb==0).all(axis=2))
        roi=[align(x,sources['lr'],p) for p in targets[i]]
        # Robust detail residuals in asphalt, red backdrop and night sky, respectively.
        noise = chroma = None
        flat = {0: (.428, .502), 2: (.8, .18), 4: (.13, .18)}
        if i in flat:
            u, v = flat[i]
            a, b = int(u*w), int(v*h)
            block = x[b-120:b+120, a-120:a+120].astype("f") / 257
            def residual(channel):
                high = channel - ndimage.gaussian_filter(channel, 6)
                return float(np.median(abs(high - np.median(high)))) * 1.4826
            noise = round(residual(block @ weights), 3)
            chroma = round(sum(residual(block[:,:,c]-block[:,:,1]) for c in (0,2)) / 2, 3)
        def percent(a):return round(float(100*a/(w*h)),3)
        def mean(a):return round(float(a.mean()),2)
        stats=dict(i=i,engine=n,w=w,h=h,mean=mean(g@weights),mae=mean(abs(g-ref)),bias=mean((g-ref)@weights),
                   clip=percent(per_channel),white=percent(white),black=percent(black),roi=roi,noise=noise,chroma=chroma)
        # Hash contiguous uncompressed pixels only. Export metadata may vary by time.
        for edge in (0, 2048):
            base = None
            for directory in (root, root / "batch"):
                for r in (1, 2, 3):
                    path = directory / n / f"{r}-{edge}" / f"QA0{i}.tif"
                    img = pixels(path, i, edge, n)
                    digest = hashlib.sha256(img).hexdigest()
                    payloads[str(path.relative_to(root))] = digest
                    if base is None:
                        base = (img.shape, digest)
                        sample = img[::31,::31,:3].astype("f")
                        assert sample.max() - sample.min() > 3000
                    assert base == (img.shape, digest), path
        stats["identicalPayloadsPerSize"] = 6
        print(stats,flush=True)
        results.append(stats)
(root/'quality.json').write_text(json.dumps(results,indent=2))
(root / "payloads.json").write_text(json.dumps(payloads, indent=2))
