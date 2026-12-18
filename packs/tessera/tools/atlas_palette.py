# -*- coding: utf-8 -*-
"""构建期 palette8 / palette4 分组图集原型（不改运行时）。

产物（每组一个目录）：
  atlas_page_N.png   8bpp 索引页（L8，索引 0 = 透明）
  palette.png        256×1 RGBA 调色板（索引 0 = 透明）
  manifest.json      每帧的块矩形 + 页号（运行时按块查）
  preview_gN.png     原图 vs 解码图（棋盘底）对照
  report.json        体积 / 页数 / 校验 / 与 BC3 基线对比

判型来自 `plugins/tessera/tools/atlas_pack.py --group-profile` 的 group_profile.json；
override.json 里写死的组优先。索引页用 align=1（R8 没有 4×4 压缩块约束），
所以同样内容通常比 BC3 的 align=4 装得更紧。

用法：
  python plugins/tessera/tools/atlas_palette.py --char namikaze_minato --groups 1800,1870
  python plugins/tessera/tools/atlas_palette.py --char namikaze_minato --groups 1800 --format bc3
"""
import argparse
import collections
import hashlib
import json
import os
import sys
import time

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import atlas_pack as ap


def pack_rgba(arr):
    return ((arr[:, :, 0].astype(np.uint32) << 24) |
            (arr[:, :, 1].astype(np.uint32) << 16) |
            (arr[:, :, 2].astype(np.uint32) << 8) |
            arr[:, :, 3].astype(np.uint32))


def unpack_rgba(u):
    return ((u >> 24) & 255, (u >> 16) & 255, (u >> 8) & 255, u & 255)


def collect_colors(paths, limit=None):
    """返回 (颜色 Counter, 总可见像素)。颜色键是 RGBA 打包 uint32，不含透明。"""
    cnt = collections.Counter()
    vis_px = 0
    for p in paths:
        with Image.open(p) as im:
            arr = np.asarray(im.convert("RGBA"))
        vis = arr[:, :, 3] > 0
        if not vis.any():
            continue
        vis_px += int(vis.sum())
        u, c = np.unique(pack_rgba(arr)[vis], return_counts=True)
        cnt.update({int(k): int(v) for k, v in zip(u.tolist(), c.tolist())})
        if limit and len(cnt) > limit:
            return cnt, vis_px
    return cnt, vis_px


def palette_order(cnt, mode):
    """调色板条目排序（不含索引 0）。索引值相邻 → PNG 行滤波残差更小。"""
    keys = list(cnt.keys())
    if mode == "freq":
        return sorted(keys, key=lambda k: (-cnt[k], k))
    rgb = {k: ((k >> 24) & 255, (k >> 16) & 255, (k >> 8) & 255) for k in keys}
    if mode == "luma":
        return sorted(keys, key=lambda k: (0.299 * rgb[k][0] + 0.587 * rgb[k][1] + 0.114 * rgb[k][2], k))
    return sorted(keys)


def build_lut(order):
    lut = {0: 0}                       # 透明固定索引 0
    pal = [(0, 0, 0, 0)]
    for i, u in enumerate(order, 1):
        lut[u] = i
        pal.append(unpack_rgba(u))
    return lut, pal


def to_index(arr, lut):
    """RGBA -> uint8 索引；alpha=0 一律 0（源图透明处的 RGB 垃圾值不参与）。"""
    packed = pack_rgba(arr)
    packed[arr[:, :, 3] == 0] = 0
    uniq, inv = np.unique(packed, return_inverse=True)
    idxs = np.fromiter((lut[int(u)] for u in uniq.tolist()), dtype=np.uint8, count=len(uniq))
    return idxs[inv].reshape(packed.shape)


def _tight_box_idx(blk):
    ys = np.nonzero(blk.any(axis=1))[0]
    xs = np.nonzero(blk.any(axis=0))[0]
    if ys.size == 0:
        return None
    return int(xs[0]), int(ys[0]), int(xs[-1] - xs[0] + 1), int(ys[-1] - ys[0] + 1)


def pack_nibbles(blk):
    """uint8 索引块 -> 4bpp 字节（低半字节 = 偶数像素，高半字节 = 奇数像素）。"""
    return (blk[:, 0::2] | (blk[:, 1::2] << 4)).tobytes()


def unpack_nibbles(arr, w):
    """4bpp 字节阵列 (h, w/2) -> 像素索引 (h, w)。"""
    out = np.zeros((arr.shape[0], w), dtype=np.uint8)
    out[:, 0::2] = arr & 15
    out[:, 1::2] = arr >> 4
    return out


def plan_frame_idx(idx, grid, crop_tight=True, bpp=8):
    """uint8 索引帧 -> 块计划；`bpp=4` 时块宽补到偶数并压成半字节。

    返回的 `cells` 里宽高一律按**像素**记（4bpp 的块宽是补齐后的偶数宽），
    `data` 是索引字节（4bpp 时是每字节两像素）。写页/装箱时按 `bpp` 换算 texel 宽。
    """
    h, w = int(idx.shape[0]), int(idx.shape[1])
    ys, xs = np.nonzero(idx)
    if ys.size == 0:
        return dict(w=w, h=h, ox=0, oy=0, cw=0, ch=0, cells=[], dropped=0, total=0)
    x0, x1 = int(xs.min()), int(xs.max()) + 1
    y0, y1 = int(ys.min()), int(ys.max()) + 1
    ox, oy = (x0 // grid) * grid, (y0 // grid) * grid
    ex, ey = ((x1 + grid - 1) // grid) * grid, ((y1 + grid - 1) // grid) * grid
    cw, chh = ex - ox, ey - oy
    cells, dropped, total = [], 0, 0
    for dy in range(oy, ey, grid):
        for dx in range(ox, ex, grid):
            total += 1
            blk = np.zeros((grid, grid), dtype=np.uint8)
            ix0, iy0 = max(dx, 0), max(dy, 0)
            ix1, iy1 = min(dx + grid, w), min(dy + grid, h)
            if ix1 > ix0 and iy1 > iy0:
                blk[iy0 - dy:iy1 - dy, ix0 - dx:ix1 - dx] = idx[iy0:iy1, ix0:ix1]
            if not blk.any():
                dropped += 1
                continue
            if crop_tight:
                tx, ty, tw, th = _tight_box_idx(blk)
                sub = np.ascontiguousarray(blk[ty:ty + th, tx:tx + tw])
                if bpp == 4:
                    pw = tw + (tw & 1)
                    if pw != tw:
                        sub = np.concatenate([sub, np.zeros((th, 1), np.uint8)], axis=1)
                    cells.append((dx + tx, dy + ty, pw, th, pack_nibbles(sub)))
                else:
                    cells.append((dx + tx, dy + ty, tw, th, sub.tobytes()))
            else:
                cells.append((dx, dy, grid, grid,
                              pack_nibbles(blk) if bpp == 4 else np.ascontiguousarray(blk).tobytes()))
    return dict(w=w, h=h, ox=ox, oy=oy, cw=cw, ch=chh, cells=cells,
                dropped=dropped, total=total)


def checker(size, cell=8):
    h, w = size[1], size[0]
    yy, xx = np.mgrid[0:h, 0:w]
    m = ((yy // cell + xx // cell) & 1).astype(np.uint8)
    return np.where(m[:, :, None] == 1, 200, 150).astype(np.uint8)


def decode_preview(idx, pal, bg):
    rgba = np.zeros((idx.shape[0], idx.shape[1], 4), dtype=np.uint8)
    pal_arr = np.asarray(pal, dtype=np.uint8)
    src = pal_arr[idx]
    a = src[:, :, 3:4].astype(np.float32) / 255.0
    rgb = src[:, :, :3].astype(np.float32) * a + bg.astype(np.float32) * (1.0 - a)
    rgba[:, :, :3] = rgb.clip(0, 255).astype(np.uint8)
    rgba[:, :, 3] = 255
    return rgba


def hstack_pad(imgs, fill=30):
    """不同尺寸的预览帧横向拼：按最大高补齐，避免 g1870 两种帧尺寸拼不上。"""
    h = max(i.shape[0] for i in imgs)
    w = sum(i.shape[1] for i in imgs)
    out = np.full((h, w, 4), fill, dtype=np.uint8)
    out[:, :, 3] = 255
    x = 0
    for i in imgs:
        out[:i.shape[0], x:x + i.shape[1]] = i
        x += i.shape[1]
    return out


def main():
    apd = argparse.ArgumentParser()
    apd.add_argument("--char", required=True)
    apd.add_argument("--groups", required=True)
    apd.add_argument("--grid", type=int, default=64)
    apd.add_argument("--page", type=int, default=2048)
    apd.add_argument("--format", default="auto",
                     choices=("auto", "palette4", "palette8", "bc3"))
    apd.add_argument("--palette-order", default="packed", choices=("freq", "luma", "packed"))
    apd.add_argument("--out", default="")
    apd.add_argument("--preview-frames", type=int, default=4)
    args = apd.parse_args()

    proj = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    root = os.path.join(proj, ap.ENTITY_ROOT_REL, args.char)
    by = ap.load_sprite_groups(root)
    if not by:
        print("没有 sprite_index.json:", root)
        return 1
    prof_path = os.path.join(root, ap.ATLAS_DIR, ap.PROFILE_NAME)
    prof = {}
    if os.path.isfile(prof_path):
        with open(prof_path, encoding="utf-8") as f:
            for r in json.load(f)["rows"]:
                prof[r["group"]] = r
    ov = ap.load_group_override(root)
    out_base = args.out or os.path.join(proj, "builds", "palette_proto")

    report = []
    for g in [int(s) for s in args.groups.split(",") if s.strip()]:
        t0 = time.time()
        fs = by[g]
        paths = [os.path.join(root, v["path"]) for v in fs]
        want = args.format
        if want == "auto":
            want = (ov.get(str(g)) or {}).get("format") or (prof.get(g) or {}).get("rec", "bc3")
        print("\n== g%d  %d 帧  目标 %s ==" % (g, len(fs), want), flush=True)
        if want == "bc3":
            print("  BC3：跳过（现有 bake_group 已是 BC3 口径）")
            continue

        cnt, vis_px = collect_colors(paths, limit=300 if want == "palette8" else 20)
        ncol = len(cnt)
        print("  唯一 RGBA %d / 可见 %.1fM px" % (ncol, vis_px / 1e6), flush=True)
        max_col = 255 if want == "palette8" else 15
        if ncol > max_col:
            print("  超出 %s 上限（%d > %d），跳过；请用 override 判 bc3" % (want, ncol, max_col))
            continue
        bpp = 4 if want == "palette4" else 8
        order = palette_order(cnt, args.palette_order)
        lut, pal = build_lut(order)
        print("  调色板 %d 条（含透明），排序 %s，%dbpp" % (len(pal), args.palette_order, bpp), flush=True)

        unique, ubuf, frames = {}, [], []
        for p in paths:
            with Image.open(p) as im:
                arr = np.asarray(im.convert("RGBA"))
            idx = to_index(arr, lut)
            rec = plan_frame_idx(idx, args.grid, True, bpp)
            ids = []
            for dx, dy, bw, bh, data in rec["cells"]:
                hkey = hashlib.sha1(b"%d,%d|" % (bw, bh) + data).hexdigest()
                bid = unique.get(hkey)
                if bid is None:
                    bid = len(ubuf)
                    unique[hkey] = bid
                    ubuf.append((bw, bh, data))
                ids.append((bid, dx, dy))
            frames.append(dict(w=rec["w"], h=rec["h"], ox=rec["ox"], oy=rec["oy"],
                               cw=rec["cw"], ch=rec["ch"], ids=ids))

        def texels(bw):
            return bw // 2 if bpp == 4 else bw

        sizes = [(texels(b[0]), b[1]) for b in ubuf]
        ov_page = (ov.get(str(g)) or {}).get("page")
        if ov_page:
            # override 里钉死的页边：常驻组（角色本体）用 1 页换 1.0 触页，避免碎片
            cand = [int(ov_page)]
        else:
            cand = sorted({s for s in (256, 512, 1024, 2048) if s <= args.page})
        trials = []
        for cs in cand:
            try:
                c_i, n_i, _ps, _used = ap.pack_variable(
                    sizes, [cs], 1, order="frame", window=512)
            except ValueError:
                continue                      # 有块比这页还大，跳过该页边
            t_i = sum(len({c_i[b][0] for b, _dx, _dy in fr["ids"]}) for fr in frames) / max(1, len(frames))
            trials.append(dict(page=cs, pages=n_i, area=n_i * cs * cs, touch=t_i, coords=c_i))
        print("  页候选: " + " | ".join(
            "%d:%d页/%.1f触/%.1fM" % (t["page"], t["pages"], t["touch"], t["area"] / 1e6)
            for t in trials), flush=True)
        # 先保证每帧触页 ≤2（纹理切换/合批），再在这批里选最省页面积；
        # 5% 面积以内偏好更大的页 —— 页数少 = 帧内块更集中。
        ok = [t for t in trials if t["touch"] <= 2.0] or trials
        best_area = min(t["area"] for t in ok)
        pick_t = max((t for t in ok if t["area"] <= best_area * 1.05), key=lambda t: t["page"])
        coords, n_pages, page_size = pick_t["coords"], pick_t["pages"], pick_t["page"]
        pages = [np.zeros((page_size, page_size), dtype=np.uint8) for _ in range(n_pages)]
        for i, (bw, bh, data) in enumerate(ubuf):
            p, x, y = coords[i]
            pages[p][y:y + bh, x:x + texels(bw)] = np.frombuffer(data, dtype=np.uint8).reshape(
                bh, texels(bw))

        odir = os.path.join(out_base, "g%d_%s" % (g, want))
        os.makedirs(odir, exist_ok=True)
        for old in os.listdir(odir):
            if old.endswith((".png", ".json")):
                os.remove(os.path.join(odir, old))
        page_bytes = 0
        page_names = []
        for pi, arr in enumerate(pages):
            name = "atlas_page_%d.png" % pi
            Image.fromarray(arr, "L").save(os.path.join(odir, name), optimize=True)
            page_bytes += os.path.getsize(os.path.join(odir, name))
            page_names.append(name)
        pal_img = np.zeros((1, 256, 4), dtype=np.uint8)
        pal_img[0, :len(pal)] = np.asarray(pal, dtype=np.uint8)
        Image.fromarray(pal_img, "RGBA").save(os.path.join(odir, "palette.png"), optimize=True)
        pal_bytes = os.path.getsize(os.path.join(odir, "palette.png"))

        # 回拼校验：索引逐像素相等 + 调色板解码后可见 RGB 相等
        mismatch = 0
        for fi, p in enumerate(paths):
            with Image.open(p) as im:
                arr = np.asarray(im.convert("RGBA"))
            idx_src = to_index(arr, lut)
            fr = frames[fi]
            canvas = np.zeros((fr["ch"], fr["cw"]), dtype=np.uint8)
            for bid, dx, dy in fr["ids"]:
                pno, x, y = coords[bid]
                bw, bh, data = ubuf[bid]
                if bpp == 4:
                    px = unpack_nibbles(pages[pno][y:y + bh, x:x + bw // 2], bw)
                else:
                    px = pages[pno][y:y + bh, x:x + bw]
                canvas[dy - fr["oy"]:dy - fr["oy"] + bh,
                       dx - fr["ox"]:dx - fr["ox"] + bw] = px
            # 规划画布按网格外扩，可能超出原图右/下边界：参考图也补零到同尺寸再比
            ref = np.zeros((fr["ch"], fr["cw"]), dtype=np.uint8)
            sh = min(fr["ch"], idx_src.shape[0] - fr["oy"])
            sw = min(fr["cw"], idx_src.shape[1] - fr["ox"])
            ref[:sh, :sw] = idx_src[fr["oy"]:fr["oy"] + sh, fr["ox"]:fr["ox"] + sw]
            if not np.array_equal(canvas, ref):
                mismatch += 1

        # 预览：原图 / 解码 并排
        pick = [int(i * (len(paths) - 1) / max(1, args.preview_frames - 1))
                for i in range(min(args.preview_frames, len(paths)))]
        pv = []
        for fi in pick:
            with Image.open(paths[fi]) as im:
                arr = np.asarray(im.convert("RGBA"))
            idx_src = to_index(arr, lut)
            bg = checker((arr.shape[1], arr.shape[0]))
            top = np.zeros_like(arr)
            a = arr[:, :, 3:4].astype(np.float32) / 255.0
            top[:, :, :3] = (arr[:, :, :3].astype(np.float32) * a + bg * (1 - a)).clip(0, 255)
            top[:, :, 3] = 255
            bottom = decode_preview(idx_src, pal, bg)
            pv.append(np.concatenate([top, bottom], axis=0))
        if pv:
            Image.fromarray(hstack_pad(pv), "RGBA").save(
                os.path.join(odir, "preview_g%d.png" % g), optimize=True)

        manifest = dict(version=1, char=args.char, group=g, format=want, bpp=bpp,
                        grid=args.grid, page=page_size, palette_order=args.palette_order,
                        palette=pal, pages=page_names,
                        frames={"%d_%d" % (v["group"], v["number"]): {
                            "w": fr["w"], "h": fr["h"], "ox": fr["ox"], "oy": fr["oy"],
                            "cw": fr["cw"], "ch": fr["ch"],
                            "chunks": [[coords[b][0], coords[b][1], coords[b][2], dx, dy,
                                        ubuf[b][0], ubuf[b][1]] for b, dx, dy in fr["ids"]]}
                            for v, fr in zip(fs, frames)})
        with open(os.path.join(odir, "manifest.json"), "w", encoding="utf-8", newline="\n") as f:
            json.dump(manifest, f, ensure_ascii=False, separators=(",", ":"))

        content_px = sum(b[0] * b[1] for b in ubuf)
        content_bytes = sum(texels(b[0]) * b[1] for b in ubuf)
        vram_px = n_pages * page_size * page_size
        src_bytes = sum(os.path.getsize(p) for p in paths)
        touch = sum(len({coords[b][0] for b, _dx, _dy in fr["ids"]}) for fr in frames)
        rep = dict(group=g, format=want, bpp=bpp, frames=len(fs), colors=ncol, blocks=len(ubuf),
                   palette=len(pal), palette_order=args.palette_order, pages=n_pages,
                   page=page_size,
                   content_px=content_px, content_bytes=content_bytes, vram_px=vram_px,
                   page_bytes=page_bytes, palette_bytes=pal_bytes, src_bytes=src_bytes,
                   touch_per_frame=round(touch / len(frames), 2),
                   mismatch=mismatch, seconds=round(time.time() - t0, 1))
        report.append(rep)
        with open(os.path.join(odir, "report.json"), "w", encoding="utf-8", newline="\n") as f:
            json.dump(rep, f, ensure_ascii=False, indent=1)
        print("  -> %s" % odir)
        print("  块 %d / 页 %d×%d² / 内容 %.1fM px (%dB) / 页底 %.1fM texel / 索引PNG %.2f MB / 调色板 %.1f KB" % (
            len(ubuf), n_pages, page_size, content_px / 1e6, content_bytes,
            vram_px / 1e6, page_bytes / 1e6, pal_bytes / 1e3))
        print("  显存 %.2f MB (%s) ｜ 每帧触页 %.2f ｜ 校验 %d 帧差异 %d ｜ %.1fs" % (
            vram_px / 1048576, "0.5 B/px" if bpp == 4 else "1 B/px",
            touch / len(frames), len(frames), mismatch, time.time() - t0))

    if report:
        out = os.path.join(out_base, "report_%s.json" % args.char)
        os.makedirs(out_base, exist_ok=True)
        with open(out, "w", encoding="utf-8", newline="\n") as f:
            json.dump(report, f, ensure_ascii=False, indent=1)
        print("\n汇总 -> %s" % out)
    return 0 if all(r["mismatch"] == 0 for r in report) else 2


if __name__ == "__main__":
    sys.exit(main())
