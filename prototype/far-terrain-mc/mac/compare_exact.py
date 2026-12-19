"""Compare the native and archived terrain passes on the 26.3 reversed-depth sample grid.

Pass capture prefixes, e.g. /tmp/stock and /tmp/proxy. Each has a .png, -camera.json,
-depth-gl.f32 (bottom-up D32F), and sixteen -sN-depth-gl.f32 captures made with
projection offsets ((N%4+.5)/4-.5, (N//4+.5)/4-.5) in final pixels. The original
reference prefix may be a previously saved native frame without subpixel captures.
"""
import argparse
import json
import math
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont


def file(prefix, suffix):
    return prefix.parent / (prefix.name + suffix)


def depth(prefix, suffix, shape):
    z = np.fromfile(file(prefix, suffix), '<f4').reshape(shape)[::-1]
    if not np.all(np.isfinite(z) & (z >= 0) & (z <= 1)) or not (np.any(z > 0) and np.any(z == 0)):
        raise ValueError(f'Invalid world-pass reversed depth: {prefix}{suffix}')
    return z


def interleave(prefix, suffix, shape):
    grid = np.empty((shape[0] * 4, shape[1] * 4), dtype=np.float32)
    for i in range(16):
        grid[i // 4::4, i % 4::4] = depth(prefix, f'-s{i}{suffix}', shape)
    # Repeated copies of a center capture cannot establish quarter-pixel coverage.
    if len({grid[y::4, x::4].tobytes() for y in range(4) for x in range(4)}) != 16:
        raise ValueError(f'Expected 16 distinct projection samples from {prefix}')
    return grid


def directed_maximum(source, target):
    # For all near-to-far depth cuts, membership in target grows monotonically.
    # A source sample is hardest to match at the cut through its own first hit.
    maximum = 0.0
    height, width = target.shape
    for y, x in zip(*np.nonzero(source > target)):
        threshold = source[y, x]
        radius = 1
        while True:
            x0, x1 = max(0, x-radius), min(width, x+radius+1)
            y0, y1 = max(0, y-radius), min(height, y+radius+1)
            yy, xx = np.nonzero(target[y0:y1, x0:x1] >= threshold)
            if len(xx):
                nearest = math.sqrt(np.min((xx+x0-x)**2 + (yy+y0-y)**2))
                if nearest <= radius or radius >= max(height, width):
                    maximum = max(maximum, nearest)
                    break
            if radius >= max(width, height):
                return math.inf
            radius *= 2
    return maximum


def compare(a, b, scale):
    af, bf = a > 0, b > 0
    skyline_a = np.where(af.any(axis=0), np.argmax(af, axis=0), a.shape[0])
    skyline_b = np.where(bf.any(axis=0), np.argmax(bf, axis=0), b.shape[0])
    maximum = max(directed_maximum(a, b), directed_maximum(b, a)) / scale
    return dict(samples=a.size, changed_first_depth=int(np.count_nonzero(a != b)),
                changed_sky_coverage=int(np.count_nonzero(af != bf)),
                max_column_skyline_px=float(np.max(abs(skyline_a - skyline_b)) / scale),
                max_all_depth_cuts_px=maximum if math.isfinite(maximum) else 'infinite',
                strictly_below_one_pixel=maximum < 1.0)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('original', 'stock', 'proxy', 'out'):
        p.add_argument(name, type=Path)
    args = p.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    cameras = [json.loads(file(k, '-camera.json').read_text()) for k in (args.original, args.stock, args.proxy)]
    for key in ('width', 'height', 'eye', 'yaw', 'pitch', 'verticalFov', 'seed', 'fogEnvironmental', 'fogRenderDistance', 'projectionM22', 'projectionM32'):
        if not all(c[key] == cameras[0][key] for c in cameras):
            raise ValueError(f'Mismatched camera or environment: {key}')
    h, w = cameras[0]['height'], cameras[0]['width']
    shape = (h, w)
    a, s, b = [depth(k, '-depth-gl.f32', shape) for k in (args.original, args.stock, args.proxy)]
    fine_a, fine_b = [interleave(k, '-depth-gl.f32', shape) for k in (args.stock, args.proxy)]
    rgb_a, rgb_b = [np.asarray(Image.open(file(k, '.png')).convert('RGB')) for k in (args.original, args.proxy)]
    delta_rgb = np.max(abs(rgb_a.astype('i2') - rgb_b.astype('i2')), axis=2)
    result = dict(unit='one pixel of the original framebuffer', original_center=compare(a, b, 1),
                  stock_center_changed_from_original=int(np.count_nonzero(a != s)),
                  four_by_four=compare(fine_a, fine_b, 4), rgb_changed_pixels=int(np.count_nonzero(delta_rgb)),
                  max_rgb_channel_difference=int(delta_rgb.max()))
    if file(args.stock, '-s0-opaque.f32').exists():
        op_a, op_b = [interleave(k, '-opaque.f32', shape) for k in (args.stock, args.proxy)]
        result['opaque_and_cutout_four_by_four'] = compare(op_a, op_b, 4)
    err = (fine_a != fine_b).reshape(h, 4, w, 4).any(axis=(1, 3)) | (a != b)
    # The gray reference depth makes the location legible even if the silhouette matches exactly.
    gray = np.zeros((h, w), dtype='u1') + 12
    hit = a > 0
    gray[hit] = np.clip(48 + 32*np.log2(a[hit] / .00015), 24, 120).astype('u1')
    err_image = np.repeat(gray[:, :, None], 3, axis=2)
    err_image[err] = (255, 65, 36)
    im = Image.fromarray(err_image)
    im.save(args.out / 'depth-error.png')
    try:
        font = ImageFont.truetype('/System/Library/Fonts/STHeiti Medium.ttc', 26)
        small = ImageFont.truetype('/System/Library/Fonts/STHeiti Medium.ttc', 19)
        labels = ('原版 Minecraft · 原始参考帧', '远景代理 · 与原版近景共同绘制', '首交深度误差 · 红色为不同样本')
        footer = f"{w} × {h}　｜　原版视距 {cameras[0]['renderDistanceChunks']} 区块　｜　代理客户端视距 {cameras[2]['renderDistanceChunks']} 区块　｜　每像素 4 × 4 个采样位置"
        inset_label = '局部放大 · 每小格为 ¼ 像素'
    except OSError:
        font = ImageFont.load_default(size=25)
        small = ImageFont.load_default(size=18)
        labels = ('Stock Minecraft  |  original frame', 'Exact terrain proxy  |  live + archive', 'First-hit depth error  |  red = different sample')
        footer = f"{w} x {h}   |   stock {cameras[0]['renderDistanceChunks']} chunks   |   proxy client {cameras[2]['renderDistanceChunks']} chunks   |   4 x 4 subpixel samples"
        inset_label = 'Detail  |  1/4 px per cell'
    canvas = Image.new('RGB', (w*3+16, h+86), '#19212b')
    draw = ImageDraw.Draw(canvas)
    for n, (img, title) in enumerate(zip((Image.fromarray(rgb_a), Image.fromarray(rgb_b), im), labels)):
        x = (w+8)*n
        draw.text((x+12, 13), title, font=font, fill='white')
        canvas.paste(img, (x, 54))
    yy, xx = np.nonzero(fine_a != fine_b)
    if len(xx) and xx.max()-xx.min() < 64 and yy.max()-yy.min() < 32:
        x0, x1 = max(0, xx.min()-5), min(w*4, xx.max()+6)
        y0, y1 = max(0, yy.min()-5), min(h*4, yy.max()+6)
        patch = np.where(fine_a[y0:y1, x0:x1] != fine_b[y0:y1, x0:x1], 1, 0)
        zoom = Image.fromarray(np.uint8([[54, 64, 76], [255, 65, 36]])[patch])
        zoom = zoom.resize((zoom.width*6, zoom.height*6), Image.Resampling.NEAREST)
        left = 2*(w+8)
        canvas.paste(zoom, (left+16, 99))
        draw.text((left+16, 69), inset_label, font=small, fill='white')
        draw.rectangle((left+x0//4-1, 54+y0//4-1, left+x1//4+1, 54+y1//4+1), outline='white')
    draw.text((12, h+60), footer, font=small, fill='#c5cdd7')
    canvas.save(args.out / 'comparison.png')
    (args.out / 'measurement.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))
    if result['stock_center_changed_from_original'] or not all(result[k]['strictly_below_one_pixel'] for k in ('original_center', 'four_by_four')):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
