# -*- coding: utf-8 -*-
"""全量 group 干跑：切块/去重/页数，不写 PNG。

给分卷加载与全量烘焙提供**真实**数字（紧裁 + 去重后），不是 bbox 上界。
输出 `<角色>/atlas/group_blocks.json`。

用法：
  python plugins/tessera/tools/atlas_group_stats.py --char namikaze_minato --workers 6
  python plugins/tessera/tools/atlas_group_stats.py --char namikaze_minato --groups 1800,1870
"""
import argparse
import hashlib
import json
import os
import sys
import time
from multiprocessing import Pool

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import atlas_pack as ap
import atlas_palette as alp

PAGE_CANDS = (256, 512, 1024, 2048)


def texels(bw, bpp):
    return bw // 2 if bpp == 4 else bw


def work(task):
    g, rels, fmt, base, ov_page = task
    t0 = time.time()
    paths = [os.path.join(base, r) for r in rels]
    bpp = 4 if fmt == "palette4" else 8
    lut = None
    if fmt in ("palette8", "palette4"):
        cnt, _ = alp.collect_colors(paths, limit=(257 if fmt == "palette8" else 17))
        if len(cnt) > (255 if fmt == "palette8" else 15):
            return dict(group=g, error="colors %d 超出 %s" % (len(cnt), fmt))
        lut, _pal = alp.build_lut(alp.palette_order(cnt, "packed"))

    unique, ubuf, frames = {}, [], []
    for p in paths:
        if fmt in ("palette8", "palette4"):
            with Image.open(p) as im:
                arr = np.asarray(im.convert("RGBA"))
            idx = alp.to_index(arr, lut)
            rec = alp.plan_frame_idx(idx, 64, True, bpp)
        else:
            with Image.open(p) as im:
                rec = ap.plan_frame(im, 64, True, False)
        ids = []
        for _dx, _dy, bw, bh, data in rec["cells"]:
            hkey = hashlib.sha1(b"%d,%d|" % (bw, bh) + data).hexdigest()
            bid = unique.get(hkey)
            if bid is None:
                bid = len(ubuf)
                unique[hkey] = bid
                ubuf.append((bw, bh, data))
            ids.append(bid)
        frames.append(dict(cw=rec["cw"], ch=rec["ch"], ids=ids))

    sizes = [(texels(b[0], bpp), b[1]) for b in ubuf]
    content_bytes = sum(s[0] * s[1] for s in sizes)
    trials = []
    cands = [int(ov_page)] if ov_page else list(PAGE_CANDS)
    for cs in cands:
        try:
            coords, n_pages, _ps, _used = ap.pack_variable(
                sizes, [cs], 1, order="frame", window=512)
        except ValueError:
            continue
        touch = sum(len({coords[b][0] for b in fr["ids"]}) for fr in frames) / max(1, len(frames))
        trials.append(dict(page=cs, pages=n_pages, area=n_pages * cs * cs, touch=round(touch, 2)))
    if not trials and ov_page:
        # override 页边装不下（有块比页还大），退回自动候选
        for cs in PAGE_CANDS:
            try:
                coords, n_pages, _ps, _used = ap.pack_variable(
                    sizes, [cs], 1, order="frame", window=512)
            except ValueError:
                continue
            touch = sum(len({coords[b][0] for b in fr["ids"]}) for fr in frames) / max(1, len(frames))
            trials.append(dict(page=cs, pages=n_pages, area=n_pages * cs * cs, touch=round(touch, 2)))
    ok = [t for t in trials if t["touch"] <= 2.0] or trials
    best = min(t["area"] for t in ok)
    pick = max((t for t in ok if t["area"] <= best * 1.05), key=lambda t: t["page"])
    return dict(group=g, format=fmt, bpp=bpp, frames=len(frames), blocks=len(ubuf),
                content_bytes=content_bytes, content_px=content_bytes * (2 if bpp == 4 else 1),
                trials=trials, page=pick["page"], pages=pick["pages"],
                vram_bytes=pick["area"], touch=pick["touch"],
                seconds=round(time.time() - t0, 1))


def main():
    apd = argparse.ArgumentParser()
    apd.add_argument("--char", required=True)
    apd.add_argument("--groups", default="")
    apd.add_argument("--workers", type=int, default=6)
    apd.add_argument("--out", default="")
    args = apd.parse_args()
    proj = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    root = os.path.join(proj, ap.ENTITY_ROOT_REL, args.char)
    by = ap.load_sprite_groups(root)
    prof = {r["group"]: r for r in json.load(
        open(os.path.join(root, ap.ATLAS_DIR, ap.PROFILE_NAME), encoding="utf-8"))["rows"]}
    ov = ap.load_group_override(root)
    groups = [int(s) for s in args.groups.split(",") if s.strip()] if args.groups else sorted(by)
    tasks = []
    for g in groups:
        ovg = ov.get(str(g)) or {}
        fmt = ovg.get("format") or prof[g]["rec"]
        tasks.append((g, [v["path"] for v in by[g]], fmt, root, ovg.get("page")))
    t0 = time.time()
    with Pool(args.workers) as pool:
        rows = pool.map(work, tasks, chunksize=1)
    rows.sort(key=lambda r: -r.get("vram_bytes", 0))
    out = args.out or os.path.join(root, ap.ATLAS_DIR, "group_blocks.json")
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(dict(char=args.char, rows=rows), f, ensure_ascii=False, indent=1)
    total_vram = sum(r.get("vram_bytes", 0) for r in rows)
    total_content = sum(r.get("content_bytes", 0) for r in rows)
    print("%d 组，内容 %.1f MB，页底 %.1f MB，最大单组 %.2f MB，%.1fs -> %s" % (
        len(rows), total_content / 1e6, total_vram / 1e6,
        max((r.get("vram_bytes", 0) for r in rows), default=0) / 1e6,
        time.time() - t0, out))
    print("%-7s %6s %5s %6s %6s %6s %4s %5s" % ("组", "MB", "块", "页", "页边", "触页", "帧", "格式"))
    for r in rows[:20]:
        if r.get("error"):
            print("g%-6d ERROR %s" % (r["group"], r["error"]))
            continue
        print("g%-6d %6.2f %5d %6d %6d %6.2f %4d %5s" % (
            r["group"], r["content_bytes"] / 1e6, r["blocks"], r["pages"], r["page"],
            r["touch"], r["frames"], r["format"]))


if __name__ == "__main__":
    main()
