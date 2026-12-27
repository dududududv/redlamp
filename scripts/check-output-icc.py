"""Read the five 16-bit RGB patches from ExportICCTests without ImageIO or ColorSync."""
import struct
import sys
import zlib
from pathlib import Path


def tiff(data):
    endian = {b'II': '<', b'MM': '>'}[data[:2]]
    assert struct.unpack_from(endian + 'H', data, 2)[0] == 42
    offset = struct.unpack_from(endian + 'I', data, 4)[0]
    tags = {}
    for i in range(struct.unpack_from(endian + 'H', data, offset)[0]):
        pos = offset + 2 + i * 12
        key, kind, count, value = struct.unpack_from(endian + 'HHII', data, pos)
        if key == 34675:
            tags[key] = data[value:value+count]
        elif kind in (3, 4):
            fmt = 'H' if kind == 3 else 'I'
            start = pos + 8 if count * struct.calcsize(fmt) <= 4 else value
            tags[key] = struct.unpack_from(endian + str(count) + fmt, data, start)
    assert tags[256] == (5,) and tags[257] == (1,) and tags[258][:3] == (16,)*3
    assert tags[259] == (1,) and tags[262] == (2,)
    n = tags[277][0]
    return tags[34675], [struct.unpack_from(endian + 'HHH', data, tags[273][0]+2*n*i) for i in range(5)]


def png(data):
    assert data.startswith(b'\x89PNG\r\n\x1a\n')
    pos, packed = 8, b''
    while pos < len(data):
        length, tag = struct.unpack_from('>I4s', data, pos)
        chunk = data[pos+8:pos+8+length]
        pos += 12 + length
        assert zlib.crc32(tag+chunk) == struct.unpack_from('>I', data, pos-4)[0]
        if tag == b'IHDR':
            width, height, bits, rgb = struct.unpack_from('>IIBB', chunk)
            assert (width, height, bits) == (5, 1, 16)
            stride = {2: 6, 6: 8}[rgb]
        if tag == b'iCCP':
            profile = zlib.decompress(chunk.split(b'\0', 1)[1][1:])
        if tag == b'IDAT':
            packed += chunk
    row = bytearray(zlib.decompress(packed))
    filt = row.pop(0)
    for i in range(stride, len(row)):
        left = row[i-stride]
        row[i] = (row[i]+[0, left, 0, left//2, left][filt]) % 256
    return profile, [struct.unpack_from('>HHH', row, stride*i) for i in range(5)]


def matrix_profile(data):
    assert data[16:20] == b'RGB ' and data[36:40] == b'acsp'
    count = struct.unpack_from('>I', data, 128)[0]
    tags = {tag: data[p:p+n] for tag, p, n in struct.iter_unpack('>4sII', data[132:132+count*12])}
    return [tags[(c+t).encode()] for t in ['XYZ', 'TRC'] for c in 'rgb']


def linear(trc, x):
    if trc.startswith(b'curv'):
        n = struct.unpack_from('>I', trc, 8)[0]
        if n == 1:
            return x**(struct.unpack_from('>H', trc, 12)[0]/256)
        k = x*(n-1)
        i = min(int(k), n-2)
        a, b = struct.unpack_from('>HH', trc, 12+2*i)
        return (a+(b-a)*(k-i))/65535
    assert trc.startswith(b'para')
    code = struct.unpack_from('>H', trc, 8)[0]
    params = [v[0]/65536 for v in struct.iter_unpack('>i', trc[12:])]
    if code == 0:
        return x**params[0]
    assert code == 3
    g, a, b, c, d = params
    return (a*x+b)**g if x >= d else c*x


def xyz(profile, rgb):
    values = [linear(t, x) for t, x in zip(profile[3:], rgb)]
    columns = [struct.unpack_from('>iii', t, 8) for t in profile[:3]]
    return [sum(c[i]*v/65536 for c, v in zip(columns, values)) for i in range(3)]


def check(directory):
    profiles = Path('/System/Library/ColorSync/Profiles')
    source = matrix_profile((profiles/'sRGB Profile.icc').read_bytes())
    patches = [(0.45,)*3, (0.7,0.32,0.44), (0.3,0.65,0.45), (0.2,0.35,0.67), (0.49,0.512,0.498)]
    for name, file in [('adobe','AdobeRGB1998'),('romm','ROMM RGB'),('custom','DCI(P3) RGB')]:
        reference = matrix_profile((profiles/(file+'.icc')).read_bytes())
        for ext, decoder in [('tif',tiff),('png',png)]:
            embedded, samples = decoder((directory/(name+'.'+ext)).read_bytes())
            target = matrix_profile(embedded)
            assert target == reference, 'Wrong ICC matrices or tone curves'
            delta = max(abs(a-b) for patch, sample in zip(patches, samples)
                        for a, b in zip(xyz(source,patch),xyz(target,[v/65535 for v in sample])))
            print(name, ext, 'max D50 XYZ error', round(delta, 6))
            assert delta < 0.004 and any(v % 257 for pixel in samples for v in pixel)


if __name__ == '__main__':
    check(Path(sys.argv[1]))
