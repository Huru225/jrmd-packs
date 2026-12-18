# -*- coding: utf-8 -*-
"""构建期原型 B：单通道强度 + 色带 / RGB 半分辨率 + Alpha 全分辨率 /
RGB 半分辨率 + Alpha 半分辨率（L8 无损）。

不改运行时，只产出页、manifest、ramp、preview、report：
  python plugins/tessera/tools/atlas_fx_channels.py --char namikaze_minato --group 15059 --mode intensity
  python plugins/tessera/tools/atlas_fx_channels.py --char namikaze_minato --group 44 --mode halfcolor
  python plugins/tessera/tools/atlas_fx_channels.py --char namikaze_minato --group 44 --mode halfboth
"""
import argparse
import hashlib
import json
import os
import sys
import time

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import atlas_pack as ap
import atlas_palette as alp


def mb(n):
    return round(n / 1e6, 3)


def frame_key(g, i, v):
    num = v.get("number", i)
    return "g%d/%04d" % (g, int(num))


def checker_bg(shape):
    return alp.checker((shape[1], shape[0]))


def comp_on(src, bg):
    a = src[:, :, 3:4].astype(np.float32) / 255.0
    out = np.zeros_like(src)
    out[:, :, :3] = (src[:, :, :3].astype(np.float32) * a + bg * (1 - a)).clip(0, 255)
    out[:, :, 3] = 255
    return out


def comp_on_black(src):
    out = np.zeros_like(src)
    a = src[:, :, 3:4].astype(np.float32) / 255.0
    out[:, :, :3] = (src[:, :, :3].astype(np.float32) * a).clip(0, 255)
    out[:, :, 3] = 255
    return out


def pack_one(sizes, page):
    return ap.pack_variable(sizes, [page], 4, order="frame", window=512)


def choose_one(sizes, base_pages, cands=(512, 1024, 2048)):
    trials = []
    for pg in cands:
        try:
            coords, n, _ps, _used = pack_one(sizes, pg)
        except ValueError:
            continue
        trials.append(dict(page=pg, coords=coords, pages=n,
                           vram=n * pg * pg * 0.5))
    if not trials:
        raise ValueError("没有可用页边")
    cap = max(8, base_pages + 2)
    capped = [t for t in trials if t["pages"] <= cap] or trials
    best = min(t["vram"] for t in capped)
    near = [t for t in capped if t["vram"] <= best * 1.05]
    return min(near, key=lambda t: (t["pages"], t["vram"]))


def choose_two(sizes_a, sizes_b, base_pages, cands=(512, 1024, 2048)):
    trials = []
    for pg in cands:
        try:
            ca, na, _ps, _u = pack_one(sizes_a, pg)
            cb, nb, _ps, _u = pack_one(sizes_b, pg)
        except ValueError:
            continue
        total = na + nb
        trials.append(dict(page=pg, ca=ca, cb=cb, na=na, nb=nb, total=total,
                           vram=total * pg * pg * 0.5))
    if not trials:
        raise ValueError("没有可用页边")
    cap = max(8, base_pages + 2)
    capped = [t for t in trials if t["total"] <= cap] or trials
    best = min(t["vram"] for t in capped)
    near = [t for t in capped if t["vram"] <= best * 1.05]
    return min(near, key=lambda t: (t["total"], t["vram"]))


# ---------------- 模式 1：强度 + 色带 ----------------------------

def plan_intensity(fs, root, grid):
    uniq, ubuf, frames = {}, [], []
    ramp_sum = np.zeros((256, 3), dtype=np.float64)
    ramp_cnt = np.zeros(256, dtype=np.float64)
    for i, v in enumerate(sorted(fs, key=lambda x: x.get("number", 0))):
        p = os.path.join(root, v["path"])
        with Image.open(p) as im:
            arr = np.asarray(im.convert("RGBA")).astype(np.float32)
        # 全图先累计 ramp：I = 亮度 × alpha（加性特效的实际贡献）
        a = arr[:, :, 3] / 255.0
        lum = (0.299 * arr[:, :, 0] + 0.587 * arr[:, :, 1] + 0.114 * arr[:, :, 2]) * a
        q = np.clip(np.rint(lum), 0, 255).astype(np.uint8)
        vis = arr[:, :, 3] > 0
        for k in np.unique(q[vis]).tolist():
            m = vis & (q == k)
            ramp_sum[k] += (arr[:, :, :3][m] * a[m, None]).sum(axis=0)
            ramp_cnt[k] += int(m.sum())

        rec = ap.plan_frame(Image.fromarray(arr.astype(np.uint8), "RGBA"), grid, True, False)
        ids = []
        for dx, dy, bw, bh, data in rec["cells"]:
            ca = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw, 4).astype(np.float32)
            aa = ca[:, :, 3] / 255.0
            lum2 = (0.299 * ca[:, :, 0] + 0.587 * ca[:, :, 1] + 0.114 * ca[:, :, 2]) * aa
            ib = np.clip(np.rint(lum2), 0, 255).astype(np.uint8)
            h = hashlib.sha1(b"%d,%d|" % (bw, bh) + ib.tobytes()).hexdigest()
            bid = uniq.get(h)
            if bid is None:
                bid = len(ubuf)
                uniq[h] = bid
                ubuf.append((bw, bh, ib.tobytes()))
            ids.append((bid, dx, dy))
        frames.append(dict(key=frame_key(int(v.get("group", 0)), i, v), group=int(v.get("group", 0)),
                           path=p, w=rec["w"], h=rec["h"], ox=rec["ox"], oy=rec["oy"],
                           cw=rec["cw"], ch=rec["ch"], ids=ids))
    ramp = np.zeros((256, 3), dtype=np.uint8)
    for k in range(256):
        if ramp_cnt[k] > 0:
            ramp[k] = np.clip(ramp_sum[k] / ramp_cnt[k], 0, 255).astype(np.uint8)
    # 空 bin 用最近的非空 bin 填；0 强制黑
    last = 0
    for k in range(256):
        if ramp_cnt[k] > 0:
            last = k
        elif last:
            ramp[k] = ramp[last]
    ramp[0] = 0
    return frames, ubuf, ramp


def run_intensity(g, fs, root, out_dir, page_arg):
    frames, ubuf, ramp = plan_intensity(fs, root, 64)
    base = {}
    bp = os.path.join(root, ap.ATLAS_DIR, "group_blocks.json")
    if os.path.isfile(bp):
        for r in json.load(open(bp, encoding="utf-8"))["rows"]:
            if r["group"] == g:
                base = r
    pick = choose_one([(b[0], b[1]) for b in ubuf], int(base.get("pages", 0)),
                      [page_arg] if page_arg else (512, 1024, 2048))
    page, coords, n = pick["page"], pick["coords"], pick["pages"]
    os.makedirs(out_dir, exist_ok=True)
    for old in os.listdir(out_dir):
        if old.endswith((".png", ".json")):
            os.remove(os.path.join(out_dir, old))
    pages = [np.zeros((page, page), dtype=np.uint8) for _ in range(n)]
    for i, (bw, bh, data) in enumerate(ubuf):
        p, x, y = coords[i]
        pages[p][y:y + bh, x:x + bw] = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw)
    names = []
    for pi, arr in enumerate(pages):
        name = "intensity_page_%02d.png" % pi
        Image.fromarray(arr, "L").save(os.path.join(out_dir, name), optimize=True)
        names.append(name)
    Image.fromarray(ramp.reshape(1, 256, 3), "RGB").save(
        os.path.join(out_dir, "ramp.png"), optimize=True)

    def rebuild(fr):
        canvas = np.zeros((fr["ch"], fr["cw"], 3), dtype=np.uint8)
        used = set()
        for bid, dx, dy in fr["ids"]:
            p, x, y = coords[bid]
            bw, bh, data = ubuf[bid]
            ib = pages[p][y:y + bh, x:x + bw]
            canvas[dy - fr["oy"]:dy - fr["oy"] + bh,
                   dx - fr["ox"]:dx - fr["ox"] + bw] = ramp[ib]
            used.add(p)
        return canvas, used

    # 质量：在可见像素上比「源 RGB×alpha」与 ramp[I]
    err = np.zeros(3, dtype=np.float64)
    cnt = 0
    maxd = 0
    touch = []
    for fr in frames:
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA")).astype(np.float32)
        rec, used = rebuild(fr)
        touch.append(len(used))
        a = src[:, :, 3:4] / 255.0
        ref = (src[:, :, :3] * a).clip(0, 255)
        # 画布原点对齐：rec 是 [ch,cw]，源图裁/补
        rr = np.zeros((fr["ch"], fr["cw"], 3), dtype=np.float32)
        sh = min(fr["ch"], src.shape[0] - fr["oy"])
        sw = min(fr["cw"], src.shape[1] - fr["ox"])
        rr[:sh, :sw] = ref[fr["oy"]:fr["oy"] + sh, fr["ox"]:fr["ox"] + sw]
        vis = np.any(rr > 0, axis=2) | (np.any(rec > 0, axis=2))
        if vis.any():
            d = np.abs(rec[vis].astype(np.float32) - rr[vis])
            err += (d ** 2).sum(axis=0)
            cnt += int(vis.sum())
            maxd = max(maxd, int(d.max()))
    rmse = float(np.sqrt(err.sum() / max(1, cnt * 3)))
    psnr = 20 * np.log10(255.0 / max(1e-6, rmse))
    split_vram = n * page * page * 0.5
    base_vram = int(base.get("vram_bytes", 0))
    page_png = sum(os.path.getsize(os.path.join(out_dir, x)) for x in names)
    src_png = sum(os.path.getsize(fr["path"]) for fr in frames)

    # 预览：源（加性黑底）上 / 重建下
    pv = []
    for fi in [0, len(frames) // 2, len(frames) - 1]:
        fr = frames[fi]
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA"))
        rec, _ = rebuild(fr)
        top = comp_on_black(src)
        bot = np.zeros((src.shape[0], src.shape[1], 4), dtype=np.uint8)
        # 画布裁回源图尺寸
        rr = np.zeros((src.shape[0], src.shape[1], 3), dtype=np.uint8)
        ry, rx = -fr["oy"], -fr["ox"]
        y0, x0 = max(0, ry), max(0, rx)
        y1, x1 = min(rec.shape[0], ry + src.shape[0]), min(rec.shape[1], rx + src.shape[1])
        rr[y0 - ry:y1 - ry, x0 - rx:x1 - rx] = rec[y0:y1, x0:x1]
        bot[:, :, :3] = rr
        bot[:, :, 3] = 255
        pv.append(np.concatenate([top, bot], axis=0))
    Image.fromarray(alp.hstack_pad(pv), "RGBA").save(
        os.path.join(out_dir, "preview_g%d.png" % g), optimize=True)

    pages_doc = [{"path": x, "format": "r8", "size": page} for x in names]
    frames_doc = {}
    for fr in frames:
        chunks = []
        for bid, dx, dy in fr["ids"]:
            p, x, y = coords[bid]
            bw, bh, _data = ubuf[bid]
            chunks.append([p, x, y, dx, dy, bw, bh])
        frames_doc[fr["key"]] = {"w": fr["w"], "h": fr["h"], "ox": fr["ox"], "oy": fr["oy"],
                                 "cw": fr["cw"], "ch": fr["ch"], "chunks": chunks}
    json.dump({"version": 1, "char": "namikaze_minato", "group": g, "grid": 64,
               "page": page, "pages": pages_doc, "frames": frames_doc, "ramp": "ramp.png"},
              open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8", newline="\n"),
              ensure_ascii=False, indent=1)
    row = dict(group=g, mode="intensity", page=page, frames=len(frames),
               blocks=len(ubuf), pages=n, baseline_pages=int(base.get("pages", 0)),
               baseline_vram_mb=mb(base_vram), split_vram_mb=mb(split_vram),
               save_mb=mb(base_vram - split_vram),
               psnr_db=round(float(psnr), 2), rmse=round(rmse, 2), max_diff=maxd,
               touch_avg=round(float(np.mean(touch)), 2), touch_max=max(touch),
               page_png_mb=mb(page_png), source_png_mb=mb(src_png))
    json.dump(row, open(os.path.join(out_dir, "report.json"), "w", encoding="utf-8", newline="\n"),
              ensure_ascii=False, indent=1)
    print("g%d intensity：页 %d×%d，VRAM %.2f→%.2fMB（省 %.2f），PSNR %.2fdB，maxdiff %d" % (
        g, n, page, row["baseline_vram_mb"], row["split_vram_mb"], row["save_mb"],
        row["psnr_db"], maxd))
    return row


# ---------------- 模式 2：RGB 半分辨率 + Alpha 全分辨率 ----------------------------

def plan_halfcolor(fs, root, grid):
    c_uniq, c_buf = {}, []
    a_uniq, a_buf = {}, []
    frames = []
    for i, v in enumerate(sorted(fs, key=lambda x: x.get("number", 0))):
        p = os.path.join(root, v["path"])
        with Image.open(p) as im:
            rec = ap.plan_frame(im, grid, True, False)
        ids = []
        for dx, dy, bw, bh, data in rec["cells"]:
            arr = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw, 4)
            cw, ch = max(1, (bw + 1) // 2), max(1, (bh + 1) // 2)
            cimg = Image.fromarray(arr[:, :, :3], "RGB").resize((cw, ch), Image.BILINEAR)
            cb = np.asarray(cimg)
            hc = hashlib.sha1(b"c|%d,%d|" % (cw, ch) + cb.tobytes()).hexdigest()
            cid = c_uniq.get(hc)
            if cid is None:
                cid = len(c_buf)
                c_uniq[hc] = cid
                c_buf.append((cw, ch, cb.tobytes()))
            ab = arr[:, :, 3].tobytes()
            ha = hashlib.sha1(b"a|%d,%d|" % (bw, bh) + ab).hexdigest()
            aid = a_uniq.get(ha)
            if aid is None:
                aid = len(a_buf)
                a_uniq[ha] = aid
                a_buf.append((bw, bh, ab))
            ids.append((cid, aid, dx, dy, bw, bh, cw, ch))
        frames.append(dict(key=frame_key(int(v.get("group", 0)), i, v), group=int(v.get("group", 0)),
                           path=p, w=rec["w"], h=rec["h"], ox=rec["ox"], oy=rec["oy"],
                           cw=rec["cw"], ch=rec["ch"], ids=ids))
    return frames, c_buf, a_buf


def run_halfcolor(g, fs, root, out_dir, page_arg):
    frames, cbuf, abuf = plan_halfcolor(fs, root, 64)
    base = {}
    bp = os.path.join(root, ap.ATLAS_DIR, "group_blocks.json")
    if os.path.isfile(bp):
        for r in json.load(open(bp, encoding="utf-8"))["rows"]:
            if r["group"] == g:
                base = r
    pick = choose_two([(b[0], b[1]) for b in cbuf], [(b[0], b[1]) for b in abuf],
                      int(base.get("pages", 0)), [page_arg] if page_arg else (512, 1024, 2048))
    page, cc, ac, nc, na = pick["page"], pick["ca"], pick["cb"], pick["na"], pick["nb"]
    os.makedirs(out_dir, exist_ok=True)
    for old in os.listdir(out_dir):
        if old.endswith((".png", ".json")):
            os.remove(os.path.join(out_dir, old))
    cpages = [np.zeros((page, page, 3), dtype=np.uint8) for _ in range(nc)]
    apages = [np.zeros((page, page), dtype=np.uint8) for _ in range(na)]
    for i, (cw, ch, data) in enumerate(cbuf):
        p, x, y = cc[i]
        cpages[p][y:y + ch, x:x + cw] = np.frombuffer(data, dtype=np.uint8).reshape(ch, cw, 3)
    for i, (bw, bh, data) in enumerate(abuf):
        p, x, y = ac[i]
        apages[p][y:y + bh, x:x + bw] = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw)
    cn, an = [], []
    for pi, arr in enumerate(cpages):
        name = "color_page_%02d.png" % pi
        Image.fromarray(arr, "RGB").save(os.path.join(out_dir, name), optimize=True)
        cn.append(name)
    for pi, arr in enumerate(apages):
        name = "alpha_page_%02d.png" % pi
        Image.fromarray(arr, "L").save(os.path.join(out_dir, name), optimize=True)
        an.append(name)

    def rebuild(fr):
        canvas = np.zeros((fr["ch"], fr["cw"], 4), dtype=np.uint8)
        used = set()
        for cid, aid, dx, dy, bw, bh, cw, ch in fr["ids"]:
            pc, xc, yc = cc[cid]
            pa, xa, ya = ac[aid]
            col = np.asarray(Image.fromarray(cpages[pc][yc:yc + ch, xc:xc + cw], "RGB").resize(
                (bw, bh), Image.BILINEAR))
            alpha = apages[pa][ya:ya + bh, xa:xa + bw]
            blk = np.dstack([col, alpha])
            canvas[dy - fr["oy"]:dy - fr["oy"] + bh,
                   dx - fr["ox"]:dx - fr["ox"] + bw] = blk
            used.add(pc)
            used.add(nc + pa)
        return canvas, used

    err = np.zeros(3, dtype=np.float64)
    cnt = 0
    maxd = 0
    amax = 0
    aerr = 0.0
    acnt = 0
    touch = []
    for fr in frames:
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA")).astype(np.float32)
        rec, used = rebuild(fr)
        touch.append(len(used))
        rr = np.zeros((fr["ch"], fr["cw"], 4), dtype=np.float32)
        sh = min(fr["ch"], src.shape[0] - fr["oy"])
        sw = min(fr["cw"], src.shape[1] - fr["ox"])
        rr[:sh, :sw] = src[fr["oy"]:fr["oy"] + sh, fr["ox"]:fr["ox"] + sw]
        vis = rr[:, :, 3] > 0
        if vis.any():
            d = np.abs(rec[:, :, :3][vis].astype(np.float32) - rr[:, :, :3][vis])
            err += (d ** 2).sum(axis=0)
            cnt += int(vis.sum())
            maxd = max(maxd, int(d.max()))
        da = np.abs(rec[:, :, 3].astype(np.int16) - rr[:, :, 3].astype(np.int16))
        aerr += float((da.astype(np.float64) ** 2).sum())
        acnt += int(da.size)
        amax = max(amax, int(da.max()))
    rmse = float(np.sqrt(err.sum() / max(1, cnt * 3)))
    psnr = 20 * np.log10(255.0 / max(1e-6, rmse))
    split_vram = (nc + na) * page * page * 0.5
    base_vram = int(base.get("vram_bytes", 0))
    page_png = sum(os.path.getsize(os.path.join(out_dir, x)) for x in cn + an)
    src_png = sum(os.path.getsize(fr["path"]) for fr in frames)

    pv = []
    for fi in [0, len(frames) // 2, len(frames) - 1]:
        fr = frames[fi]
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA"))
        rec, _ = rebuild(fr)
        rr = np.zeros_like(src)
        ry, rx = -fr["oy"], -fr["ox"]
        y0, x0 = max(0, ry), max(0, rx)
        y1, x1 = min(rec.shape[0], ry + src.shape[0]), min(rec.shape[1], rx + src.shape[1])
        rr[y0 - ry:y1 - ry, x0 - rx:x1 - rx] = rec[y0:y1, x0:x1]
        bg = checker_bg(src.shape)
        pv.append(np.concatenate([comp_on(src, bg), comp_on(rr, bg)], axis=0))
    Image.fromarray(alp.hstack_pad(pv), "RGBA").save(
        os.path.join(out_dir, "preview_g%d.png" % g), optimize=True)

    pages_doc = [{"path": x, "format": "bc1", "size": page} for x in cn]
    pages_doc += [{"path": x, "format": "bc4", "size": page} for x in an]
    frames_doc = {}
    for fr in frames:
        rgbc, achunks = [], []
        for cid, aid, dx, dy, bw, bh, cw, ch in fr["ids"]:
            pc, xc, yc = cc[cid]
            pa, xa, ya = ac[aid]
            rgbc.append([pc, xc, yc, dx, dy, bw, bh, cw, ch])
            achunks.append([nc + pa, xa, ya, dx, dy, bw, bh])
        frames_doc[fr["key"]] = {"w": fr["w"], "h": fr["h"], "ox": fr["ox"], "oy": fr["oy"],
                                 "cw": fr["cw"], "ch": fr["ch"],
                                 "rgb_chunks": rgbc, "alpha_chunks": achunks}
    json.dump({"version": 1, "char": "namikaze_minato", "group": g, "grid": 64, "page": page,
               "pages": pages_doc, "frames": frames_doc},
              open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8", newline="\n"),
              ensure_ascii=False, indent=1)
    row = dict(group=g, mode="halfcolor", page=page, frames=len(frames),
               color_pages=nc, alpha_pages=na, total_pages=nc + na,
               baseline_pages=int(base.get("pages", 0)), baseline_vram_mb=mb(base_vram),
               split_vram_mb=mb(split_vram), save_mb=mb(base_vram - split_vram),
               psnr_db=round(float(psnr), 2), rmse=round(rmse, 2), max_diff=maxd,
               alpha_max_diff=amax, touch_avg=round(float(np.mean(touch)), 2),
               touch_max=max(touch), page_png_mb=mb(page_png), source_png_mb=mb(src_png))
    json.dump(row, open(os.path.join(out_dir, "report.json"), "w", encoding="utf-8", newline="\n"),
              ensure_ascii=False, indent=1)
    print("g%d halfcolor：色 %d + alpha %d = %d 页，VRAM %.2f→%.2fMB（省 %.2f），PSNR %.2fdB，alpha maxdiff %d" % (
        g, nc, na, nc + na, row["baseline_vram_mb"], row["split_vram_mb"], row["save_mb"],
        row["psnr_db"], amax))
    return row


def choose_two_mixed(sizes_c, sizes_a, base_pages, page_arg):
    """颜色半分辨率 BC1（0.5B/px）+ Alpha 半分辨率 L8（1B/px）。"""
    cands = [page_arg] if page_arg else (512, 1024, 2048)
    trials = []
    for pg in cands:
        try:
            cc, nc, _ps, _u = pack_one(sizes_c, pg)
            ac, na, _ps, _u = pack_one(sizes_a, pg)
        except ValueError:
            continue
        total = nc + na
        trials.append(dict(page=pg, cc=cc, ac=ac, nc=nc, na=na, total=total,
                           vram=nc * pg * pg * 0.5 + na * pg * pg * 1.0))
    if not trials:
        raise ValueError("没有可用页边")
    cap = max(8, base_pages + 2)
    capped = [t for t in trials if t["total"] <= cap] or trials
    best = min(t["vram"] for t in capped)
    near = [t for t in capped if t["vram"] <= best * 1.05]
    return min(near, key=lambda t: (t["total"], t["vram"]))


# ---------------- 模式 3：RGB 半分辨率 + Alpha 半分辨率（L8 无损） ----------

def plan_halfboth(fs, root, grid):
    c_uniq, c_buf = {}, []
    a_uniq, a_buf = {}, []
    frames = []
    for i, v in enumerate(sorted(fs, key=lambda x: x.get("number", 0))):
        p = os.path.join(root, v["path"])
        with Image.open(p) as im:
            rec = ap.plan_frame(im, grid, True, False)
        ids = []
        for dx, dy, bw, bh, data in rec["cells"]:
            arr = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw, 4)
            cw, ch = max(1, (bw + 1) // 2), max(1, (bh + 1) // 2)
            cimg = Image.fromarray(arr[:, :, :3], "RGB").resize((cw, ch), Image.BILINEAR)
            cb = np.asarray(cimg)
            hc = hashlib.sha1(b"c|%d,%d|" % (cw, ch) + cb.tobytes()).hexdigest()
            cid = c_uniq.get(hc)
            if cid is None:
                cid = len(c_buf)
                c_uniq[hc] = cid
                c_buf.append((cw, ch, cb.tobytes()))
            aw, ah = max(1, (bw + 1) // 2), max(1, (bh + 1) // 2)
            aimg = Image.fromarray(arr[:, :, 3], "L").resize((aw, ah), Image.BILINEAR)
            ab = np.asarray(aimg).tobytes()
            ha = hashlib.sha1(b"ah|%d,%d|" % (aw, ah) + ab).hexdigest()
            aid = a_uniq.get(ha)
            if aid is None:
                aid = len(a_buf)
                a_uniq[ha] = aid
                a_buf.append((aw, ah, ab))
            ids.append((cid, aid, dx, dy, bw, bh, cw, ch, aw, ah))
        frames.append(dict(key=frame_key(int(v.get("group", 0)), i, v), group=int(v.get("group", 0)),
                           path=p, w=rec["w"], h=rec["h"], ox=rec["ox"], oy=rec["oy"],
                           cw=rec["cw"], ch=rec["ch"], ids=ids))
    return frames, c_buf, a_buf


def run_halfboth(g, fs, root, out_dir, page_arg):
    frames, cbuf, abuf = plan_halfboth(fs, root, 64)
    base = {}
    bp = os.path.join(root, ap.ATLAS_DIR, "group_blocks.json")
    if os.path.isfile(bp):
        for r in json.load(open(bp, encoding="utf-8"))["rows"]:
            if r["group"] == g:
                base = r
    pick = choose_two_mixed([(b[0], b[1]) for b in cbuf], [(b[0], b[1]) for b in abuf],
                            int(base.get("pages", 0)), page_arg)
    page, cc, ac, nc, na = pick["page"], pick["cc"], pick["ac"], pick["nc"], pick["na"]
    os.makedirs(out_dir, exist_ok=True)
    for old in os.listdir(out_dir):
        if old.endswith((".png", ".json")):
            os.remove(os.path.join(out_dir, old))
    cpages = [np.zeros((page, page, 3), dtype=np.uint8) for _ in range(nc)]
    apages = [np.zeros((page, page), dtype=np.uint8) for _ in range(na)]
    for i, (cw, ch, data) in enumerate(cbuf):
        p, x, y = cc[i]
        cpages[p][y:y + ch, x:x + cw] = np.frombuffer(data, dtype=np.uint8).reshape(ch, cw, 3)
    for i, (aw, ah, data) in enumerate(abuf):
        p, x, y = ac[i]
        apages[p][y:y + ah, x:x + aw] = np.frombuffer(data, dtype=np.uint8).reshape(ah, aw)
    cn, an = [], []
    for pi, arr in enumerate(cpages):
        name = "color_page_%02d.png" % pi
        Image.fromarray(arr, "RGB").save(os.path.join(out_dir, name), optimize=True)
        cn.append(name)
    for pi, arr in enumerate(apages):
        name = "alpha_half_page_%02d.png" % pi
        Image.fromarray(arr, "L").save(os.path.join(out_dir, name), optimize=True)
        an.append(name)

    def rebuild(fr):
        canvas = np.zeros((fr["ch"], fr["cw"], 4), dtype=np.uint8)
        used = set()
        for cid, aid, dx, dy, bw, bh, cw, ch, aw, ah in fr["ids"]:
            pc, xc, yc = cc[cid]
            pa, xa, ya = ac[aid]
            col = np.asarray(Image.fromarray(cpages[pc][yc:yc + ch, xc:xc + cw], "RGB").resize(
                (bw, bh), Image.BILINEAR))
            alpha = np.asarray(Image.fromarray(apages[pa][ya:ya + ah, xa:xa + aw], "L").resize(
                (bw, bh), Image.BILINEAR))
            blk = np.dstack([col, alpha])
            canvas[dy - fr["oy"]:dy - fr["oy"] + bh,
                   dx - fr["ox"]:dx - fr["ox"] + bw] = blk
            used.add(pc)
            used.add(nc + pa)
        return canvas, used

    err = np.zeros(3, dtype=np.float64)
    cnt = 0
    maxd = 0
    amax = 0
    aerr = 0.0
    acnt = 0
    touch = []
    for fr in frames:
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA")).astype(np.float32)
        rec, used = rebuild(fr)
        touch.append(len(used))
        rr = np.zeros((fr["ch"], fr["cw"], 4), dtype=np.float32)
        sh = min(fr["ch"], src.shape[0] - fr["oy"])
        sw = min(fr["cw"], src.shape[1] - fr["ox"])
        rr[:sh, :sw] = src[fr["oy"]:fr["oy"] + sh, fr["ox"]:fr["ox"] + sw]
        vis = rr[:, :, 3] > 0
        if vis.any():
            d = np.abs(rec[:, :, :3][vis].astype(np.float32) - rr[:, :, :3][vis])
            err += (d ** 2).sum(axis=0)
            cnt += int(vis.sum())
            maxd = max(maxd, int(d.max()))
        da = np.abs(rec[:, :, 3].astype(np.int16) - rr[:, :, 3].astype(np.int16))
        aerr += float((da.astype(np.float64) ** 2).sum())
        acnt += int(da.size)
        amax = max(amax, int(da.max()))
    rmse = float(np.sqrt(err.sum() / max(1, cnt * 3)))
    psnr = 20 * np.log10(255.0 / max(1e-6, rmse))
    split_vram = nc * page * page * 0.5 + na * page * page * 1.0
    base_vram = int(base.get("vram_bytes", 0))
    page_png = sum(os.path.getsize(os.path.join(out_dir, x)) for x in cn + an)
    src_png = sum(os.path.getsize(fr["path"]) for fr in frames)

    pv = []
    for fi in [0, len(frames) // 2, len(frames) - 1]:
        fr = frames[fi]
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA"))
        rec, _ = rebuild(fr)
        rr = np.zeros_like(src)
        ry, rx = -fr["oy"], -fr["ox"]
        y0, x0 = max(0, ry), max(0, rx)
        y1, x1 = min(rec.shape[0], ry + src.shape[0]), min(rec.shape[1], rx + src.shape[1])
        rr[y0 - ry:y1 - ry, x0 - rx:x1 - rx] = rec[y0:y1, x0:x1]
        bg = checker_bg(src.shape)
        pv.append(np.concatenate([comp_on(src, bg), comp_on(rr, bg)], axis=0))
    Image.fromarray(alp.hstack_pad(pv), "RGBA").save(
        os.path.join(out_dir, "preview_g%d.png" % g), optimize=True)

    pages_doc = [{"path": x, "format": "bc1", "size": page} for x in cn]
    pages_doc += [{"path": x, "format": "l8", "size": page} for x in an]
    frames_doc = {}
    for fr in frames:
        rgbc, achunks = [], []
        for cid, aid, dx, dy, bw, bh, cw, ch, aw, ah in fr["ids"]:
            pc, xc, yc = cc[cid]
            pa, xa, ya = ac[aid]
            rgbc.append([pc, xc, yc, dx, dy, bw, bh, cw, ch])
            achunks.append([nc + pa, xa, ya, dx, dy, bw, bh, aw, ah])
        frames_doc[fr["key"]] = {"w": fr["w"], "h": fr["h"], "ox": fr["ox"], "oy": fr["oy"],
                                 "cw": fr["cw"], "ch": fr["ch"],
                                 "rgb_chunks": rgbc, "alpha_chunks": achunks}
    json.dump({"version": 1, "char": "namikaze_minato", "group": g, "grid": 64, "page": page,
               "pages": pages_doc, "frames": frames_doc},
              open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8", newline="\n"),
              ensure_ascii=False, indent=1)
    row = dict(group=g, mode="halfboth", page=page, frames=len(frames),
               color_pages=nc, alpha_pages=na, total_pages=nc + na,
               baseline_pages=int(base.get("pages", 0)), baseline_vram_mb=mb(base_vram),
               split_vram_mb=mb(split_vram), save_mb=mb(base_vram - split_vram),
               psnr_db=round(float(psnr), 2), rmse=round(rmse, 2), max_diff=maxd,
               alpha_max_diff=amax, alpha_rmse=round(float(np.sqrt(aerr / max(1, acnt))), 2),
               touch_avg=round(float(np.mean(touch)), 2),
               touch_max=max(touch), page_png_mb=mb(page_png), source_png_mb=mb(src_png))
    json.dump(row, open(os.path.join(out_dir, "report.json"), "w", encoding="utf-8", newline="\n"),
              ensure_ascii=False, indent=1)
    print("g%d halfboth：色 %d + alpha %d = %d 页，VRAM %.2f→%.2fMB（省 %.2f），PSNR %.2fdB，alpha maxdiff %d" % (
        g, nc, na, nc + na, row["baseline_vram_mb"], row["split_vram_mb"], row["save_mb"],
        row["psnr_db"], amax))
    return row


def main():
    apd = argparse.ArgumentParser()
    apd.add_argument("--char", default="namikaze_minato")
    apd.add_argument("--group", type=int, required=True)
    apd.add_argument("--mode", choices=("intensity", "halfcolor", "halfboth"), required=True)
    apd.add_argument("--page", type=int, default=0)
    apd.add_argument("--out", default="")
    args = apd.parse_args()
    proj = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    root = os.path.join(proj, ap.ENTITY_ROOT_REL, args.char)
    by = ap.load_sprite_groups(root)
    if args.group not in by:
        print("没有组", args.group)
        return 1
    out_base = args.out or os.path.join(proj, "builds", "fx_channels_proto")
    os.makedirs(out_base, exist_ok=True)
    with open(os.path.join(out_base, ".gdignore"), "w", encoding="utf-8") as f:
        f.write("")
    odir = os.path.join(out_base, "g%d_%s" % (args.group, args.mode))
    t0 = time.time()
    if args.mode == "intensity":
        row = run_intensity(args.group,by[args.group], root, odir, args.page)
    elif args.mode == "halfcolor":
        row = run_halfcolor(args.group, by[args.group], root, odir, args.page)
    else:
        row = run_halfboth(args.group, by[args.group], root, odir, args.page)
    print("  %.1fs -> %s" % (time.time() - t0, odir))
    return 0


if __name__ == "__main__":
    sys.exit(main())
