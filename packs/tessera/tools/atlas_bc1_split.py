# -*- coding: utf-8 -*-
"""构建期原型：把「全不透明块」拆到 BC1 页，带 alpha 的块留 BC3 页。

不改运行时；只产出页、manifest、预览和报告，用来验证：
  - 逐帧从页 PNG 回拼与源帧逐像素 0 差异；
  - 分页后总页数 / 页底是否真的下降；
  - 一帧触页数是否仍在 8 页采样器以内。

用法：
  python plugins/tessera/tools/atlas_bc1_split.py --char namikaze_minato --groups 4,1870,44,15153
  python plugins/tessera/tools/atlas_bc1_split.py --char namikaze_minato --groups 4 --page 2048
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


def canon_rgba(arr):
    """校验口径：alpha=0 处的 RGB 是源图垃圾值，归零后再比（与 atlas_pack 同口径）。"""
    out = arr.copy()
    out[arr[:, :, 3] == 0, :3] = 0
    return out


def frame_key(g, i, v):
    num = v.get("number")
    if num is None:
        num = i
    return "g%d/%04d" % (g, int(num))


def plan_group(fs, grid, root):
    """返回 frames, sets；每个 cell 归入 0=全不透明 / 1=带 alpha。"""
    ubs = [[], []]                    # [(w,h,rgba bytes)]
    uniq = [{}, {}]
    frames = []
    for i, v in enumerate(sorted(fs, key=lambda x: x.get("number", 0))):
        p = os.path.join(root, v["path"])
        with Image.open(p) as im:
            rec = ap.plan_frame(im, grid, True, False)
        ids = []
        for dx, dy, bw, bh, data in rec["cells"]:
            arr = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw, 4)
            opaque = bool(np.all(arr[:, :, 3] == 255))
            si = 0 if opaque else 1
            if opaque:
                key = hashlib.sha1(b"bc1|%d,%d|" % (bw, bh) + arr[:, :, :3].tobytes()).hexdigest()
            else:
                key = hashlib.sha1(b"bc3|%d,%d|" % (bw, bh) + data).hexdigest()
            bid = uniq[si].get(key)
            if bid is None:
                bid = len(ubs[si])
                uniq[si][key] = bid
                ubs[si].append((bw, bh, data))
            ids.append((si, bid, dx, dy))
        frames.append(dict(
            key=frame_key(int(v.get("group", 0)), i, v),
            group=int(v.get("group", 0)), path=p,
            w=rec["w"], h=rec["h"], ox=rec["ox"], oy=rec["oy"],
            cw=rec["cw"], ch=rec["ch"], ids=ids,
        ))
    return frames, ubs


def pack_set(ubuf, page):
    if not ubuf:
        return [], 0
    sizes = [(b[0], b[1]) for b in ubuf]
    coords, n, psize, used = ap.pack_variable(
        sizes, [page], 4, order="frame", window=512)
    return coords, n


def write_pages(ubuf, coords, n, page, kind, out_dir):
    names = []
    if kind == "bc1":
        pages = [np.zeros((page, page, 3), dtype=np.uint8) for _ in range(n)]
    else:
        pages = [np.zeros((page, page, 4), dtype=np.uint8) for _ in range(n)]
    for i, (bw, bh, data) in enumerate(ubuf):
        p, x, y = coords[i]
        arr = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw, 4)
        pages[p][y:y + bh, x:x + bw] = arr[:, :, :3] if kind == "bc1" else arr
    for pi, arr in enumerate(pages):
        name = "%s_page_%02d.png" % (kind, pi)
        Image.fromarray(arr, "RGB" if kind == "bc1" else "RGBA").save(
            os.path.join(out_dir, name), optimize=True)
        names.append(name)
    return pages, names


def reconstruct(fr, ubs, coords, opages, apages, n_op, page):
    canvas = np.zeros((fr["ch"], fr["cw"], 4), dtype=np.uint8)
    used_pages = set()
    for si, bid, dx, dy in fr["ids"]:
        p, x, y = coords[si][bid]
        bw, bh, _data = ubs[si][bid]
        if si == 0:
            blk = np.zeros((bh, bw, 4), dtype=np.uint8)
            blk[:, :, :3] = opages[p][y:y + bh, x:x + bw]
            blk[:, :, 3] = 255
            used_pages.add(p)
        else:
            blk = apages[p][y:y + bh, x:x + bw]
            used_pages.add(n_op + p)
        canvas[dy - fr["oy"]:dy - fr["oy"] + bh,
               dx - fr["ox"]:dx - fr["ox"] + bw] = blk
    return canvas, used_pages


def canvas_to_source(rec, fr, src):
    """把画布（原点 ox,oy）裁/补成源图尺寸，便于并排预览。"""
    out = np.zeros_like(src)
    ry, rx = -fr["oy"], -fr["ox"]
    y0, x0 = max(0, ry), max(0, rx)
    y1, x1 = min(rec.shape[0], ry + src.shape[0]), min(rec.shape[1], rx + src.shape[1])
    if y1 > y0 and x1 > x0:
        out[y0 - ry:y1 - ry, x0 - rx:x1 - rx] = rec[y0:y1, x0:x1]
    return out


def preview_pair(src, rec, checker):
    top = np.zeros_like(src)
    a = src[:, :, 3:4].astype(np.float32) / 255.0
    top[:, :, :3] = (src[:, :, :3].astype(np.float32) * a + checker * (1 - a)).clip(0, 255)
    top[:, :, 3] = 255
    bottom = np.zeros_like(rec)
    a = rec[:, :, 3:4].astype(np.float32) / 255.0
    bottom[:, :, :3] = (rec[:, :, :3].astype(np.float32) * a + checker * (1 - a)).clip(0, 255)
    bottom[:, :, 3] = 255
    return np.concatenate([top, bottom], axis=0)


def main():
    apd = argparse.ArgumentParser()
    apd.add_argument("--char", default="namikaze_minato")
    apd.add_argument("--groups", required=True)
    apd.add_argument("--grid", type=int, default=64)
    apd.add_argument("--page", type=int, default=0,
                     help="页边；0 = 自动在 512/1024/2048 里选 VRAM 最小、5%% 内偏好少页")
    apd.add_argument("--out", default="")
    apd.add_argument("--preview-frames", type=int, default=3)
    args = apd.parse_args()

    proj = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    root = os.path.join(proj, ap.ENTITY_ROOT_REL, args.char)
    by = ap.load_sprite_groups(root)
    if not by:
        print("没有 sprite_index.json:", root)
        return 1
    blocks = {}
    bp = os.path.join(root, ap.ATLAS_DIR, "group_blocks.json")
    if os.path.isfile(bp):
        with open(bp, encoding="utf-8") as f:
            for r in json.load(f)["rows"]:
                blocks[r["group"]] = r
    out_base = args.out or os.path.join(proj, "builds", "fx_bc1_proto")
    os.makedirs(out_base, exist_ok=True)
    # 原型目录不让 Godot 导入，避免编辑器扫到一堆测试页
    with open(os.path.join(out_base, ".gdignore"), "w", encoding="utf-8") as f:
        f.write("")

    report = []
    forced_page = args.page
    for g in [int(s) for s in args.groups.split(",") if s.strip()]:
        if g not in by:
            print("没有组 g%d，跳过" % g)
            continue
        t0 = time.time()
        fs = by[g]
        print("\n== g%d %d 帧 ==" % (g, len(fs)), flush=True)
        frames, ubs = plan_group(fs, args.grid, root)
        n_op = len(ubs[0])
        n_al = len(ubs[1])
        op_area = sum(b[0] * b[1] for b in ubs[0])
        al_area = sum(b[0] * b[1] for b in ubs[1])
        print("  不透明块 %d / %.2fMB；带 alpha 块 %d / %.2fMB" % (
            n_op, mb(op_area), n_al, mb(al_area)), flush=True)
        base = blocks.get(g) or {}
        base_pages = int(base.get("pages", 0))

        # 页边不强制时，自动试 512/1024/2048；同一个 group 的两套页必须同页边
        # （运行时只有 page_size 一个 uniform）。
        page_cands = [forced_page] if forced_page else [512, 1024, 2048]
        trials = []
        for pg in page_cands:
            try:
                c_op, p_op = pack_set(ubs[0], pg)
                c_al, p_al = pack_set(ubs[1], pg)
            except ValueError as e:
                print("  候选 %4d：跳过（%s）" % (pg, e), flush=True)
                continue
            total = p_op + p_al
            vram = p_op * pg * pg * 0.5 + p_al * pg * pg
            trials.append(dict(page=pg, c_op=c_op, c_al=c_al, p_op=p_op,
                               p_al=p_al, total=total, vram=vram))
            print("  候选 %4d：BC1 %d + BC3 %d = %d 页 / %.2fMB" % (
                pg, p_op, p_al, total, mb(vram)), flush=True)
        if not trials:
            print("  没有可用页边，跳过 g%d" % g)
            continue
        # 先找 VRAM 最省；5% 以内偏好页数更少的（少页 = 切页/采样器压力小）。
        # 超过 8 页只影响 mesh 模式；chunk 模式（Sprite2D 逐块）页数不限。
        # 页数上限：至少 8 页，且不比基线多 2 页；装不下再退回全候选。
        page_cap = max(8, base_pages + 2)
        capped = [t for t in trials if t["total"] <= page_cap] or trials
        best_vram = min(t["vram"] for t in capped)
        near = [t for t in capped if t["vram"] <= best_vram * 1.05]
        pick = min(near, key=lambda t: (t["total"], t["vram"]))
        page = pick["page"]
        c_op, p_op = pick["c_op"], pick["p_op"]
        c_al, p_al = pick["c_al"], pick["p_al"]
        print("  选页边 %d（总页 %d，VRAM %.2fMB）" % (
            page, pick["total"], mb(pick["vram"])), flush=True)

        odir = os.path.join(out_base, "g%d" % g)
        os.makedirs(odir, exist_ok=True)
        for old in os.listdir(odir):
            if old.endswith((".png", ".json")):
                os.remove(os.path.join(odir, old))

        opages, opnames = write_pages(ubs[0], c_op, p_op, page, "bc1", odir)
        apages, apnames = write_pages(ubs[1], c_al, p_al, page, "bc3", odir)

        # 逐帧回拼：页 PNG 是源像素的无损复制，必须与源帧逐像素相等
        mismatch = 0
        checked = 0
        touch = []
        for fi, fr in enumerate(frames):
            with Image.open(fr["path"]) as im:
                src = np.asarray(im.convert("RGBA"))
            rec, used = reconstruct(fr, ubs, (c_op, c_al), opages, apages, p_op, page)
            ref = np.zeros((fr["ch"], fr["cw"], 4), dtype=np.uint8)
            sh = min(fr["ch"], src.shape[0] - fr["oy"])
            sw = min(fr["cw"], src.shape[1] - fr["ox"])
            ref[:sh, :sw] = src[fr["oy"]:fr["oy"] + sh, fr["ox"]:fr["ox"] + sw]
            checked += 1
            if not np.array_equal(canon_rgba(rec), canon_rgba(ref)):
                mismatch += 1
                if mismatch <= 3:
                    print("  差异帧 %s" % fr["key"])
            touch.append(len(used))

        base_vram = int(base.get("vram_bytes", 0))
        split_vram = p_op * page * page * 0.5 + p_al * page * page * 1.0
        png_bytes = sum(os.path.getsize(os.path.join(odir, n)) for n in opnames + apnames)
        src_bytes = sum(os.path.getsize(fr["path"]) for fr in frames)

        # 预览：奇数帧抽样，原图上 / 回拼下
        pick = [int(i * (len(frames) - 1) / max(1, args.preview_frames - 1))
                for i in range(min(args.preview_frames, len(frames)))]
        pvs = []
        for fi in pick:
            fr = frames[fi]
            with Image.open(fr["path"]) as im:
                src = np.asarray(im.convert("RGBA"))
            rec, _ = reconstruct(fr, ubs, (c_op, c_al), opages, apages, p_op, page)
            rec_view = canvas_to_source(rec, fr, src)
            pvs.append(preview_pair(src, rec_view, alp.checker((src.shape[1], src.shape[0]))))
        if pvs:
            Image.fromarray(alp.hstack_pad(pvs), "RGBA").save(
                os.path.join(odir, "preview_g%d.png" % g), optimize=True)

        pages_doc = []
        for n in opnames:
            pages_doc.append({"path": n, "format": "bc1", "size": page})
        for n in apnames:
            pages_doc.append({"path": n, "format": "bc3", "size": page})
        frames_doc = {}
        for fr in frames:
            chunks = []
            for si, bid, dx, dy in fr["ids"]:
                p, x, y = (c_op if si == 0 else c_al)[bid]
                bw, bh, _data = ubs[si][bid]
                chunks.append([p if si == 0 else p_op + p, x, y, dx, dy, bw, bh])
            frames_doc[fr["key"]] = {
                "w": fr["w"], "h": fr["h"], "ox": fr["ox"], "oy": fr["oy"],
                "cw": fr["cw"], "ch": fr["ch"], "chunks": chunks,
            }
        manifest = {
            "version": 1, "char": args.char, "group": g,
            "grid": args.grid, "page": page,
            "pages": pages_doc, "frames": frames_doc,
        }
        with open(os.path.join(odir, "manifest.json"), "w", encoding="utf-8", newline="\n") as f:
            json.dump(manifest, f, ensure_ascii=False, indent=1)

        row = dict(
            group=g, frames=len(frames), grid=args.grid, page=page,
            opaque_blocks=n_op, alpha_blocks=n_al,
            opaque_content_mb=mb(op_area), alpha_content_mb=mb(al_area),
            bc1_pages=p_op, bc3_pages=p_al, total_pages=p_op + p_al,
            baseline_pages=base_pages, baseline_vram_mb=mb(base_vram),
            split_vram_mb=mb(split_vram), save_mb=mb(base_vram - split_vram),
            touch_avg=round(float(np.mean(touch)), 2) if touch else 0.0,
            touch_max=max(touch) if touch else 0,
            checked=checked, mismatch=mismatch,
            page_png_mb=mb(png_bytes), source_png_mb=mb(src_bytes),
            seconds=round(time.time() - t0, 1),
        )
        report.append(row)
        print("  VRAM %.2f -> %.2fMB（省 %.2f）；页 %d -> %d；触页 avg %.2f max %d；校验 %d/%d；%.1fs" % (
            row["baseline_vram_mb"], row["split_vram_mb"], row["save_mb"],
            base_pages, p_op + p_al, row["touch_avg"], row["touch_max"],
            mismatch, checked, row["seconds"]), flush=True)

    with open(os.path.join(out_base, "report.json"), "w", encoding="utf-8", newline="\n") as f:
        json.dump({"char": args.char, "page": forced_page, "rows": report}, f,
                  ensure_ascii=False, indent=1)
    print("\n报告: %s" % os.path.join(out_base, "report.json"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
