"""Render the measured silhouettes and export the M3's 100,000-block sample as PLY."""
import argparse
import json
from pathlib import Path
import struct
import tempfile

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from measure import compare, load_mask, ORIGINS


COLORS = np.array([(237, 242, 245), (0, 127, 182), (239, 123, 35), (68, 86, 97)], np.uint8)
INK = "#223746"
MUTED = "#4c6372"


def label(draw, xy, text, size, fill=INK):
    font = ImageFont.truetype("/System/Library/Fonts/Hiragino Sans GB.ttc", size)
    draw.text(xy, text, font=font, fill=fill, anchor="lt")


def viewport(data, sub, x0, y_top, scale, size):
    # Sample the actual subpixel masks. Supersample the page illustration as well.
    (left, bottom), _, _, a, b = data
    w, h = size
    xx = np.floor((x0 + (np.arange(w*3)+.5)/(3*scale) - left)*sub).astype(int)
    yy = np.floor((y_top - (np.arange(h*3)+.5)/(3*scale) - bottom)*sub).astype(int)
    ix = np.ix_(xx.clip(0, a.shape[0]-1), yy.clip(0, a.shape[1]-1))
    code = a[ix].astype(np.uint8) + 2*b[ix]
    code[(xx < 0) | (xx >= a.shape[0]), :] = 0
    code[:, (yy < 0) | (yy >= a.shape[1])] = 0
    return Image.fromarray(COLORS[code.T]).resize(size, Image.Resampling.BOX)


def render_case(image, draw, y, row, exe, masks, temp):
    region, depth, yaw = (row[k] for k in ("region", "depth", "yaw"))
    sub = 128
    _, data = compare(exe, masks, region, depth, yaw, sub, temp)
    (left, bottom), _, _, ref, proxy = data
    fine = row["fine_skyline"]
    x, yr, yp = fine["central80_worst_sky_xy_px"]
    delta = abs(yr - yp)
    label(draw, (42, y), f"{depth:,} 格    /    步长 {row['pitch']} 格", 25)
    label(draw, (653, y+4), f"中央轮廓最大纵差  {delta:.2f} px", 19)
    label(draw, (42, y+38), f"地形 {region.upper()} · 方位 {yaw}°", 15, MUTED)
    label(draw, (653, y+38), "局部放大 · 每个网格为一个原始屏幕像素", 15, MUTED)
    px, py, w, h = 42, y+65, 565, 160
    cols = np.flatnonzero(ref.any(axis=1) | proxy.any(axis=1))
    rows = np.flatnonzero(ref.any(axis=0) | proxy.any(axis=0))
    xc = left + (cols[0]+cols[-1]+1)/(2*sub)
    yc = bottom + (rows[0]+rows[-1]+1)/(2*sub)
    scale = min((w-22)*sub/(np.ptp(cols)+1), (h-26)*sub/(np.ptp(rows)+1))
    x0, yt = xc-w/(2*scale), yc+h/(2*scale)
    image.paste(viewport(data, sub, x0, yt, scale, (w,h)), (px,py))
    qx, qy, qw, qh, zoom = 653, py, 400, 160, 40
    midx, midy = round(x), round((yr+yp)/2)
    x1, y1 = midx-qw/(2*zoom), midy+qh/(2*zoom)
    image.paste(viewport(data, sub, x1, y1, zoom, (qw,qh)), (qx,qy))
    # The left panel outlines exactly the same viewport as the grid on the right.
    box = [max(px,px+(x1-x0)*scale), max(py,py+(yt-y1)*scale),
           min(px+w,px+(x1+qw/zoom-x0)*scale), min(py+h,py+(yt-y1+qh/zoom)*scale)]
    draw.rectangle(box, outline="#ac3958", width=2)
    grid = Image.new("RGBA", image.size)
    overlay = ImageDraw.Draw(grid)
    for xx in range(qx,qx+qw+1,zoom):
        overlay.line((xx,qy,xx,qy+qh), fill=(53,75,85,79))
    for yy in range(qy,qy+qh+1,zoom):
        overlay.line((qx,yy,qx+qw,yy), fill=(53,75,85,79))
    image.paste(grid, mask=grid.getchannel("A"))
    marker_x = qx + (x-x1)*zoom
    marker_y = [qy + (y1-v)*zoom for v in (yr,yp)]
    bracket_x = marker_x - 14
    draw.line((bracket_x,marker_y[0],bracket_x,marker_y[1]), fill="#ac3958", width=2)
    for v in marker_y:
        draw.line((bracket_x,v,marker_x,v), fill="#ac3958", width=2)
    label(draw, (42, py+h+10), f"地形在 4K 画面中占宽 {(np.ptp(cols)+1)/sub:.1f} px", 15, MUTED)


def write_mesh(path, mask, pitch, origin):
    # The masks already contain all caves and overhangs. Merge vertically adjacent
    # exposed side bits, preserving the cut walls of the isolated projection.
    solid = np.unpackbits(mask, axis=2, bitorder="little").view(bool)
    cells = solid.shape[0]
    corners = ((0,4,6,2), (5,1,3,7), (1,0,2,3), (4,5,7,6), (0,1,5,4), (0,4,5,1))
    quads = []
    def face(x,z,side,low,high):
        quads.append([(x*pitch + (pitch if c&1 else 0), (high if c&2 else low)-64,
                       z*pitch + (pitch if c&4 else 0)) for c in corners[side]])
    empty = np.zeros(solid.shape[2], bool)
    for z in range(cells):
        for x in range(cells):
            col = solid[z,x]
            transitions = np.flatnonzero(np.diff(col, prepend=False, append=False))
            for lo, hi in transitions.reshape(-1,2):
                face(x,z,4,lo,lo)
                face(x,z,5,hi,hi)
            for side,(nx,nz) in enumerate(((x-1,z),(x+1,z),(x,z-1),(x,z+1))):
                neighbor = solid[nz,nx] if 0 <= nx < cells and 0 <= nz < cells else empty
                edges = np.flatnonzero(np.diff(col & ~neighbor, prepend=False, append=False))
                for lo,hi in edges.reshape(-1,2):
                    face(x,z,side,lo,hi)
    with path.open("wb") as stream:
        header = (f"ply\nformat binary_little_endian 1.0\ncomment world_origin {origin[0]} 0 {origin[1]}\n"
                  f"comment pitch_blocks {pitch}\nelement vertex {4*len(quads)}\n"
                  f"property float x\nproperty float y\nproperty float z\nelement face {len(quads)}\n"
                  "property list uchar uint vertex_indices\nend_header\n")
        stream.write(header.encode("ascii"))
        np.asarray(quads, "<f4").tofile(stream)
        for i in range(0,4*len(quads),4):
            stream.write(struct.pack("<B4I",4,i,i+1,i+2,i+3))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    parser.add_argument("masks", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    results = json.loads((args.output/"measurements.json").read_text())
    image = Image.new("RGB", (1100, 744), "#ffffff")
    draw = ImageDraw.Draw(image)
    label(draw, (42, 28), "远景地形代理的屏幕误差", 34)
    label(draw, (42, 82), f"Minecraft 26.3    /    {results['device']}    /    3840 × 2160    /    垂直视角 70°", 17, MUTED)
    for x,code,text in ((42,3,"共同占据"), (227,1,"仅原版占据"), (442,2,"仅代理占据")):
        draw.rectangle((x,126,x+17,143), fill=tuple(COLORS[code]))
        label(draw, (x+26,125), text, 17)
    with tempfile.TemporaryDirectory() as scratch:
        for y,depth in [(177,8000),(458,100000)]:
            row = max((r for r in results["views"] if r["depth"]==depth),
                      key=lambda r: r["fine_skyline"]["central80_sky_max_px"])
            render_case(image, draw, y, row, args.project.resolve(), args.masks, Path(scratch))
    image.save(args.output/"projection.png")
    write_mesh(args.output/"mountain-100000.ply", load_mask(args.masks/"b-16.mask",16), 16, ORIGINS["b"])


if __name__ == "__main__":
    main()
