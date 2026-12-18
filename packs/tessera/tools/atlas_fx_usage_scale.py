#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""构建期原型：按“实际显示比例”给特效帧降采样后再打包。

输入 fx_usage_audit.json 的帧级 used_required_scale：
  - 实际显示比例 >= 阈值：保持原分辨率；
  - 小于阈值：把源帧缩到不超过实际显示比例的目标尺寸，运行时再放大回来。

只产出页、manifest、预览和 report；不改运行时。
用法：
  python plugins/tessera/tools/atlas_fx_usage_scale.py --groups 44,55,7481,9,8,7,1499,9098
  python plugins/tessera/tools/atlas_fx_usage_scale.py --groups all-low
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import time
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import atlas_pack as ap
import atlas_palette as alp

ROOT = Path(r"D:\Godot\假人慢打")
ENTITY = ROOT / "assets" / "entities" / "namikaze_minato"
TARGETS = (0.875, 0.75, 0.625, 0.5, 0.375, 0.25, 0.125)


def mb(n):
    return round(float(n) / 1e6, 3)


def target_scale(req: float, threshold: float) -> float:
    """按实际显示比例精确降采样：目标不大于 req，避免比屏幕需要更粗。"""
    if req >= threshold or req >= 0.999:
        return 1.0
    return max(0.125, int(req * 1000) / 1000.0)


def resize_premult(im: Image.Image, scale: float) -> Image.Image:
    """预乘 alpha 缩放，避免透明边缘出现黑边。"""
    if scale >= 0.999:
        return im.convert("RGBA")
    src = np.asarray(im.convert("RGBA")).astype(np.float32)
    a = src[:, :, 3:4] / 255.0
    premul = np.concatenate([src[:, :, :3] * a, src[:, :, 3:4]], axis=2)
    w = max(1, int(round(src.shape[1] * scale)))
    h = max(1, int(round(src.shape[0] * scale)))
    small = Image.fromarray(np.clip(premul, 0, 255).astype(np.uint8), "RGBA").resize(
        (w, h), Image.Resampling.LANCZOS
    )
    out = np.asarray(small).astype(np.float32)
    a2 = out[:, :, 3:4] / 255.0
    rgb = np.where(a2 > 0, out[:, :, :3] / np.maximum(a2, 1.0 / 255.0), 0)
    return Image.fromarray(
        np.clip(np.concatenate([rgb, out[:, :, 3:4]], axis=2), 0, 255).astype(np.uint8), "RGBA"
    )


def frame_key(g: int, n: int) -> str:
    return "g%d/%04d" % (g, int(n))


def canon_rgba(arr):
    out = arr.copy()
    out[arr[:, :, 3] == 0, :3] = 0
    return out


def preview_pair(src, rec, checker):
    top = np.zeros_like(src)
    a = src[:, :, 3:4].astype(np.float32) / 255.0
    top[:, :, :3] = (src[:, :, :3].astype(np.float32) * a + checker * (1 - a)).clip(0, 255)
    top[:, :, 3] = 255
    bot = np.zeros_like(rec)
    a = rec[:, :, 3:4].astype(np.float32) / 255.0
    bot[:, :, :3] = (rec[:, :, :3].astype(np.float32) * a + checker * (1 - a)).clip(0, 255)
    bot[:, :, 3] = 255
    return np.concatenate([top, bot], axis=0)


def frame_canvas_shape(fr):
    return max(1, fr["cw"]), max(1, fr["ch"])


def pack_group(g: int, fs: list[dict], targets: dict[str, float], reqs: dict[str, float], grid: int, base_page: int, base_pages: int, out_dir: Path):
    frames = []
    ubs = []
    uniq = {}
    for v in sorted(fs, key=lambda x: int(x.get("number", 0))):
        key = frame_key(g, int(v["number"]))
        path = ENTITY / str(v["path"])
        with Image.open(path) as im:
            scale = targets.get(key, 1.0)
            img = resize_premult(im, scale)
            rec = ap.plan_frame(img, grid, True, False)
            ids = []
            for dx, dy, bw, bh, data in rec["cells"]:
                h = hashlib.sha1(b"%d,%d|" % (bw, bh) + data).hexdigest()
                bid = uniq.get(h)
                if bid is None:
                    bid = len(ubs)
                    uniq[h] = bid
                    ubs.append((bw, bh, data))
                ids.append((bid, dx - rec["ox"], dy - rec["oy"], bw, bh))
            frames.append(
                dict(
                    key=key,
                    group=g,
                    n=int(v["number"]),
                    path=str(path),
                    orig_w=int(v.get("w", im.width)),
                    orig_h=int(v.get("h", im.height)),
                    w=rec["w"],
                    h=rec["h"],
                    ox=rec["ox"],
                    oy=rec["oy"],
                    cw=rec["cw"],
                    ch=rec["ch"],
                    scale=scale,
                    req=reqs.get(key, 1.0),
                    ids=ids,
                )
            )

    sizes = [(b[0], b[1]) for b in ubs]
    page_cands = [512, 1024, 2048]
    page_cap = max(8, base_pages + 2)
    trials = []
    for pg in page_cands:
        if pg < max(s[0] for s in sizes) or pg < max(s[1] for s in sizes):
            continue
        coords, n, psize, used = ap.pack_variable(sizes, [pg], 4, order="frame", window=512)
        vram = n * pg * pg  # BC3 1B/px
        trials.append(dict(page=pg, coords=coords, pages=n, vram=vram))
    if not trials:
        raise ValueError("没有可用页边")
    capped = [t for t in trials if t["pages"] <= page_cap] or trials
    best = min(t["vram"] for t in capped)
    pick = min([t for t in capped if t["vram"] <= best * 1.05], key=lambda t: (t["pages"], t["vram"]))
    page = pick["page"]
    coords = pick["coords"]
    pages = pick["pages"]

    # 页图
    canvas = [np.zeros((page, page, 4), dtype=np.uint8) for _ in range(pages)]
    for i, (bw, bh, data) in enumerate(ubs):
        p, x, y = coords[i]
        canvas[p][y:y + bh, x:x + bw] = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw, 4)
    out_dir.mkdir(parents=True, exist_ok=True)
    for old in out_dir.iterdir():
        if old.suffix in (".png", ".json"):
            old.unlink()
    page_names = []
    for pi, arr in enumerate(canvas):
        name = "page_%02d.png" % pi
        Image.fromarray(arr, "RGBA").save(out_dir / name, optimize=True)
        page_names.append(name)

    # 回拼（只在降采样后的坐标系里，应与页图无损一致）
    def reconstruct(fr):
        w, h = frame_canvas_shape(fr)
        out = np.zeros((h, w, 4), dtype=np.uint8)
        for bid, dx, dy, bw, bh in fr["ids"]:
            p, x, y = coords[bid]
            out[dy:dy + bh, dx:dx + bw] = canvas[p][y:y + bh, x:x + bw]
        return out

    # 质量：按原始尺寸做最近邻放大，模拟运行时 sprite.scale 回拉。
    def to_original(fr):
        rec = reconstruct(fr)
        full = np.zeros((fr["h"], fr["w"], 4), dtype=np.uint8)
        rh = min(rec.shape[0], full.shape[0] - fr["oy"])
        rw = min(rec.shape[1], full.shape[1] - fr["ox"])
        if rh > 0 and rw > 0:
            full[fr["oy"]:fr["oy"] + rh, fr["ox"]:fr["ox"] + rw] = rec[:rh, :rw]
        return np.asarray(
            Image.fromarray(full, "RGBA").resize((fr["orig_w"], fr["orig_h"]), Image.Resampling.NEAREST)
        )

    mismatch = 0
    psnr_rgb_all = []
    alpha_max = 0
    alpha_rmse = []
    for fr in frames:
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA"))
        rec = reconstruct(fr)
        # 与 resize 后的源帧比较；只确认页打包无损。
        with Image.open(fr["path"]) as im:
            resized = np.asarray(resize_premult(im, fr["scale"]).convert("RGBA"))
        ref_w, ref_h = frame_canvas_shape(fr)
        ref_small = np.zeros((ref_h, ref_w, 4), dtype=np.uint8)
        sh = min(ref_h, max(0, resized.shape[0] - fr["oy"]))
        sw = min(ref_w, max(0, resized.shape[1] - fr["ox"]))
        if sh > 0 and sw > 0:
            ref_small[:sh, :sw] = resized[fr["oy"]:fr["oy"] + sh, fr["ox"]:fr["ox"] + sw]
        if not np.array_equal(canon_rgba(rec), canon_rgba(ref_small)):
            mismatch += 1
            if mismatch <= 3:
                md = int(np.abs(rec.astype(np.int16) - ref_small.astype(np.int16)).max())
                nz = int(np.count_nonzero(rec != ref_small))
                print("  差异帧 %s rec=%s ref=%s scale=%.3f maxdiff=%d nz=%d bbox=%s" % (
                    fr["key"], rec.shape, ref_small.shape, fr["scale"], md, nz,
                    (min(fr["ids"][i][1] for i in range(len(fr["ids"]))),
                     min(fr["ids"][i][2] for i in range(len(fr["ids"]))),
                     max(fr["ids"][i][1] + fr["ids"][i][3] for i in range(len(fr["ids"]))),
                     max(fr["ids"][i][2] + fr["ids"][i][4] for i in range(len(fr["ids"]))))) )
                print("    src=%s resized=%s fr w/h=%s cw/ch=%s ox/oy=%s" % (
                    src.shape, resized.shape, (fr["w"], fr["h"]), (fr["cw"], fr["ch"]), (fr["ox"], fr["oy"])))
                dbg = np.concatenate([
                    np.asarray(Image.fromarray(src, "RGBA").resize((ref_w, ref_h), Image.Resampling.NEAREST)),
                    rec,
                    ref_small,
                ], axis=1)
                Image.fromarray(dbg, "RGBA").save(out_dir / ("debug_%s.png" % fr["key"].replace("/", "_")))

        # 质量指标按“实际显示尺寸”算：源完整纹理 vs 降采样后回拉，缩到同一屏幕尺寸再比。
        rec_orig = to_original(fr)
        dw = max(1, int(round(fr["orig_w"] * fr["req"])))
        dh = max(1, int(round(fr["orig_h"] * fr["req"])))
        src_d = np.asarray(Image.fromarray(src, "RGBA").resize((dw, dh), Image.Resampling.LANCZOS))
        rec_d = np.asarray(Image.fromarray(rec_orig, "RGBA").resize((dw, dh), Image.Resampling.LANCZOS))
        vis = src_d[:, :, 3] > 0
        if vis.any():
            d = np.abs(rec_d[:, :, :3][vis].astype(np.float32) - src_d[:, :, :3][vis].astype(np.float32))
            rmse = float(np.sqrt(np.mean(d ** 2)))
            psnr_rgb_all.append(20 * np.log10(255.0 / max(1e-6, rmse)))
        ad = np.abs(rec_d[:, :, 3].astype(np.int16) - src_d[:, :, 3].astype(np.int16))
        alpha_max = max(alpha_max, int(ad.max()))
        alpha_rmse.append(float(np.sqrt(np.mean(ad.astype(np.float32) ** 2))))

    # 预览：取一张“内容面积最大”的降采样帧，原尺寸上 / 重建下；同尺寸可直接对比。
    candidates = [f for f in frames if f["scale"] < 1.0] or frames
    picked = [max(candidates, key=lambda f: f["orig_w"] * f["orig_h"])]
    pvs = []
    for fr in picked:
        with Image.open(fr["path"]) as im:
            src = np.asarray(im.convert("RGBA"))
        rec_orig = to_original(fr)
        dw = max(1, int(round(fr["orig_w"] * fr["req"])))
        dh = max(1, int(round(fr["orig_h"] * fr["req"])))
        src_d = np.asarray(Image.fromarray(src, "RGBA").resize((dw, dh), Image.Resampling.LANCZOS))
        rec_d = np.asarray(Image.fromarray(rec_orig, "RGBA").resize((dw, dh), Image.Resampling.LANCZOS))
        pair = preview_pair(src_d, rec_d, alp.checker((dw, dh)))
        # 小图放大到可看的尺寸，最近邻保留像素边界。
        z = max(1, min(6, 320 // max(1, max(dw, dh))))
        if z > 1:
            pair = np.asarray(
                Image.fromarray(pair, "RGBA").resize((pair.shape[1] * z, pair.shape[0] * z), Image.Resampling.NEAREST)
            )
        pvs.append(pair)
    if pvs:
        Image.fromarray(alp.hstack_pad(pvs), "RGBA").save(out_dir / ("preview_g%d.png" % g), optimize=True)

    manifest = {
        "version": 1,
        "char": "namikaze_minato",
        "group": g,
        "grid": grid,
        "page": page,
        "pages": [{"path": n, "format": "bc3", "size": page} for n in page_names],
        "frames": {
            fr["key"]: {
                "w": fr["w"], "h": fr["h"], "ox": fr["ox"], "oy": fr["oy"],
                "cw": fr["cw"], "ch": fr["ch"],
                "orig_w": fr["orig_w"], "orig_h": fr["orig_h"],
                "scale": fr["scale"],
                "req": fr["req"],
                "chunks": [[coords[bid][0], coords[bid][1], coords[bid][2],
                            dx + fr["ox"], dy + fr["oy"], bw, bh]
                           for bid, dx, dy, bw, bh in fr["ids"]],
            }
            for fr in frames
        },
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")

    png_bytes = sum((out_dir / n).stat().st_size for n in page_names)
    src_bytes = sum(Path(fr["path"]).stat().st_size for fr in frames)
    return dict(
        group=g,
        frames=len(frames),
        page=page,
        pages=pages,
        baseline_pages=base_pages,
        baseline_page=base_page,
        baseline_vram_mb=mb(base_pages * base_page * base_page),
        vram_mb=mb(pages * page * page),
        save_mb=mb(base_pages * base_page * base_page - pages * page * page),
        psnr_rgb=round(float(np.mean(psnr_rgb_all)), 2) if psnr_rgb_all else 0.0,
        alpha_rmse=round(float(np.mean(alpha_rmse)), 2) if alpha_rmse else 0.0,
        alpha_maxdiff=alpha_max,
        mismatch=mismatch,
        page_png_mb=mb(png_bytes),
        source_png_mb=mb(src_bytes),
        downsample_frames=sum(1 for f in frames if f["scale"] < 1.0),
    )


def main():
    apd = argparse.ArgumentParser()
    apd.add_argument("--groups", default="all-low", help="逗号组号，或 all-low")
    apd.add_argument("--threshold", type=float, default=0.9)
    apd.add_argument("--grid", type=int, default=64)
    apd.add_argument("--page", type=int, default=0)
    apd.add_argument("--out", default=str(ROOT / "builds" / "fx_usage_scale"))
    args = apd.parse_args()

    audit = json.loads((ENTITY / "atlas" / "fx_usage_audit.json").read_text(encoding="utf-8"))
    frame_scale = {f["key"]: (f["used_required_scale"], f["category"]) for f in audit["frames"]}
    by = ap.load_sprite_groups(str(ENTITY))
    blocks = {}
    bp = ENTITY / "atlas" / "group_blocks.json"
    if bp.exists():
        blocks = {r["group"]: r for r in json.loads(bp.read_text(encoding="utf-8"))["rows"]}
    all_low = [g["group"] for g in audit["groups"] if g["low_only_bytes"] > 0]
    if args.groups.strip() == "all-low":
        groups = all_low
    else:
        groups = [int(x) for x in args.groups.split(",") if x.strip()]

    out_base = Path(args.out)
    out_base.mkdir(parents=True, exist_ok=True)
    (out_base / ".gdignore").write_text("", encoding="utf-8")
    report = []
    for g in groups:
        if g not in by:
            print("没有组 g%d，跳过" % g)
            continue
        t0 = time.time()
        base = blocks.get(g, {})
        base_page = int(base.get("page", 2048) or 2048)
        base_pages = int(base.get("pages", 0) or 0)
        fs = by[g]
        targets = {}
        reqs = {}
        for v in fs:
            n = int(v["number"])
            key = frame_key(g, n)
            req, category = frame_scale.get("%d,%d" % (g, n), (1.0, "unused"))
            # 没有调用者的帧不能因为 req=0 被误降到 0.125；保持原图。
            reqs[key] = req if category == "low" else 1.0
            targets[key] = target_scale(req, args.threshold) if category == "low" else 1.0
        print("\n== g%d %d 帧 ==" % (g, len(fs)), flush=True)
        try:
            row = pack_group(g, fs, targets, reqs, args.grid, base_page, base_pages, out_base / ("g%d" % g))
        except Exception as e:
            print("  失败：%s" % e, flush=True)
            report.append(dict(group=g, error=str(e)))
            continue
        row["seconds"] = round(time.time() - t0, 1)
        report.append(row)
        print(
            "  VRAM %.2f -> %.2fMB（省 %.2f）；页 %d -> %d；降采样 %d 帧；PSNR %.2f；alpha max %d；校验 %d 差异；%.1fs"
            % (row["baseline_vram_mb"], row["vram_mb"], row["save_mb"], row["baseline_pages"],
               row["pages"], row["downsample_frames"], row["psnr_rgb"], row["alpha_maxdiff"],
               row["mismatch"], row["seconds"]),
            flush=True,
        )
    (out_base / "report.json").write_text(
        json.dumps({"char": "namikaze_minato", "threshold": args.threshold, "rows": report}, ensure_ascii=False, indent=1) + "\n",
        encoding="utf-8",
    )
    print("\n报告: %s" % (out_base / "report.json"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
