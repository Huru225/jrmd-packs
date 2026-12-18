# -*- coding: utf-8 -*-
"""L2 的「还能省多少」探针（只量不改；不写 atlas/）。

回答四件事，全部可复现：
  1. 信息下限：可见像素总数（每帧按 alpha>0 数一遍，不去重）。
  2. 矩形下限：64/32 网格 + 整块去重 / 紧裁去重后的面积，以及块内空占比
     —— 紧裁后仍然多出来的那部分，就是「轮廓 / mesh」方案的理论上限。
  3. 镜像：唯一块里有多少块的「左右翻转版本」也在块集合里（翻转存图能省多少）。
  4. 四通道：RGBA 拆成四张单通道后各自的唯一块数，与 BC3 比成本。

用法：
  python plugins/tessera/tools/atlas_probe.py --only madara_jie
  python plugins/tessera/tools/atlas_probe.py --only madara_jie --grid 64 32
"""
import argparse
import hashlib
import os
import sys

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import atlas_pack as ap


def h8(b):
    return hashlib.sha1(np.ascontiguousarray(b).tobytes()).hexdigest()


def scan(proj, char, grids):
    plan = ap.collect_plan(proj, char)
    imgs = {}
    for _key, texs in plan.items():
        for t in texs:
            if t not in imgs:
                imgs[t] = ap.resolve(proj, t)

    st = {g: dict(frames=0, orig_px=0, vis=0, cells=0, empty=0, whole=set(), tight=set(),
                  whole_area=0, tight_area=0, vis_in_whole=0, vis_in_tight=0,
                  mirror=0, mirror_area=0, ch=[set() for _ in range(4)])
          for g in grids}

    for t, full in imgs.items():
        img = Image.open(full)
        arr = np.asarray(img.convert("RGBA")) if img.mode != "RGBA" else np.asarray(img)
        h, w = arr.shape[:2]
        vis = int(np.count_nonzero(arr[:, :, 3]))
        for g in grids:
            s = st[g]
            s["frames"] += 1
            s["orig_px"] += w * h
            s["vis"] += vis
            ys, xs = np.nonzero(arr[:, :, 3])
            if ys.size == 0:
                continue
            ox, oy = (int(xs.min()) // g) * g, (int(ys.min()) // g) * g
            ex = ((int(xs.max()) + 1 + g - 1) // g) * g
            ey = ((int(ys.max()) + 1 + g - 1) // g) * g
            for dy in range(oy, ey, g):
                for dx in range(ox, ex, g):
                    s["cells"] += 1
                    blk = np.zeros((g, g, 4), dtype=np.uint8)
                    ix0, iy0 = max(dx, 0), max(dy, 0)
                    ix1, iy1 = min(dx + g, w), min(dy + g, h)
                    if ix1 > ix0 and iy1 > iy0:
                        blk[iy0 - dy:iy1 - dy, ix0 - dx:ix1 - dx] = arr[iy0:iy1, ix0:ix1]
                    a = blk[:, :, 3]
                    if not a.any():
                        s["empty"] += 1
                        continue
                    hw = h8(blk)
                    if hw in s["whole"]:
                        continue                       # 整块已见过：后面都不必重算
                    s["whole"].add(hw)
                    s["whole_area"] += g * g
                    s["vis_in_whole"] += int(np.count_nonzero(a))
                    # 镜像：整块左右 flip 后是否也在集合里（先记下，稍后统一判命中）
                    hf = h8(np.fliplr(blk))
                    if hf != hw:
                        s.setdefault("_flip", set()).add(hf)
                    # 四通道
                    for ci in range(4):
                        s["ch"][ci].add(h8(blk[:, :, ci]))
                    # 紧裁
                    ys2 = np.nonzero(a.any(axis=1))[0]
                    xs2 = np.nonzero(a.any(axis=0))[0]
                    sub = np.ascontiguousarray(blk[ys2[0]:ys2[-1] + 1, xs2[0]:xs2[-1] + 1])
                    hs = hashlib.sha1(b"%d,%d|" % (sub.shape[1], sub.shape[0])
                                      + np.ascontiguousarray(sub).tobytes()).hexdigest()
                    if hs in s["tight"]:
                        continue
                    s["tight"].add(hs)
                    s["tight_area"] += sub.shape[0] * sub.shape[1]
                    s["vis_in_tight"] += int(np.count_nonzero(sub[:, :, 3]))

    for g in grids:
        s = st[g]
        flips = s.pop("_flip", set())
        s["mirror"] = len(flips & s["whole"])
        s["mirror_area"] = s["mirror"] * g * g
    return st


def main():
    ap_ = argparse.ArgumentParser()
    ap_.add_argument("--proj", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap_.add_argument("--only", default="madara_jie")
    ap_.add_argument("--grid", type=int, nargs="+", default=[64, 32])
    args = ap_.parse_args()
    proj = args.proj
    chars = [args.only] if args.only else sorted(
        d for d in os.listdir(os.path.join(proj, ap.ENTITY_ROOT_REL))
        if os.path.isdir(os.path.join(proj, ap.ENTITY_ROOT_REL, d)))

    for char in chars:
        st = scan(proj, char, args.grid)
        g = args.grid[0]
        s = st[g]
        print("\n=== %s ===" % char)
        print("帧 %d｜整帧 %.1fM px｜可见像素 %.1fM px（%.1f%% 整帧）" % (
            s["frames"], s["orig_px"] / 1e6, s["vis"] / 1e6,
            100.0 * s["vis"] / s["orig_px"] if s["orig_px"] else 0))
        print("%-6s %7s %8s %10s %10s %9s %8s %8s" % (
            "网格", "唯一块", "块内空%", "整块px M", "紧裁px M", "紧裁/可见", "镜像块", "四通道块"))
        for gg in args.grid:
            t = st[gg]
            chn = sum(len(c) for c in t["ch"])
            pad = (1.0 - t["vis_in_tight"] / t["tight_area"]) if t["tight_area"] else 0
            print("%-6d %7d %8.1f %10.2f %10.2f %9.2fx %8d %8d" % (
                gg, len(t["whole"]), 100.0 * pad, t["whole_area"] / 1e6,
                t["tight_area"] / 1e6,
                (t["tight_area"] / t["vis"]) if t["vis"] else 0,
                t["mirror"], chn))
            # 成本对照（BC3 = 1 B/px；BC4 单通道 = 0.5 B/px）
            bc3 = t["tight_area"] * 1.0
            bc4x4 = chn * gg * gg * 0.5
            print("       紧裁 BC3 %.1f MB｜四通道 BC4×4 %.1f MB（块数 %.2fx RGBA）" % (
                bc3 / 1048576, bc4x4 / 1048576, chn / float(len(t["whole"]) or 1)))


if __name__ == "__main__":
    sys.exit(main())
