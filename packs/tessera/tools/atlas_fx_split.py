# -*- coding: utf-8 -*-
"""生成大特效组的拆组清单（构建期，不写页）。

按「同一动画用到的帧」做并查集：两条动画只要共用一个帧就连在一起，得到若干
互不重叠的帧集合（连通分量）。每个分量将来烘成一个虚拟子组，动画只加载自己
那一个子组，单次加载量就从整组降到子组。

用法：
  python plugins/tessera/tools/atlas_fx_split.py --char namikaze_minato
  python plugins/tessera/tools/atlas_fx_split.py --char namikaze_minato --min-mb 4
输出 `<角色>/atlas/fx_split.json`。
"""
import argparse
import json
import os
from collections import defaultdict

import atlas_pack as ap

MIN_MB_DEFAULT = 4.0


def load_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def components_for(group, anims, valid=None):
    """返回 (帧集合列表, 动画名列表)。只并「同一组内共帧」的动画。

    `valid`：该组在 sprite_index 里真实存在的帧号；动画引用到不存在帧时丢掉，
    否则子组烘不出来。单帧动画也要登记（否则它那一帧会从子组里消失）。
    """
    a2f = []
    for a in anims:
        fs = {f["n"] for f in a["frames"]
              if f.get("g") == group and f.get("n") is not None
              and (valid is None or f["n"] in valid)}
        if fs:
            a2f.append((a.get("name", "?"), fs))
    if not a2f:
        return [], {}
    parent = {}

    def find(x):
        parent.setdefault(x, x)
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a, b):
        ra, rb = find(a), find(b)
        if ra != rb:
            parent[rb] = ra

    for _name, fs in a2f:
        fs = list(fs)
        for x in fs:                 # 单帧动画：先把自己登记进并查集
            parent.setdefault(x, x)
        for i in range(1, len(fs)):
            union(fs[0], fs[i])
    comp = defaultdict(set)
    for x in parent:
        comp[find(x)].add(x)
    # 动画名归到它所在的分量
    comp_anims = defaultdict(list)
    for name, fs in a2f:
        comp_anims[find(next(iter(fs)))].append(name)
    return list(comp.values()), comp_anims


def main():
    apd = argparse.ArgumentParser()
    apd.add_argument("--char", required=True)
    apd.add_argument("--min-mb", type=float, default=MIN_MB_DEFAULT)
    apd.add_argument("--out", default="")
    args = apd.parse_args()
    proj = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    root = os.path.join(proj, ap.ENTITY_ROOT_REL, args.char)
    anims = load_json(os.path.join(root, "fx_animations.json"))
    idx = load_json(os.path.join(root, "sprite_index.json"))
    valid = defaultdict(set)
    for v in idx.values():
        if v.get("group") is not None and v.get("number") is not None:
            valid[v["group"]].add(v["number"])
    blocks = {r["group"]: r for r in load_json(os.path.join(root, ap.ATLAS_DIR, "group_blocks.json"))["rows"]}
    prof = {r["group"]: r for r in load_json(os.path.join(root, ap.ATLAS_DIR, ap.PROFILE_NAME))["rows"]}
    ov = ap.load_group_override(root)

    rows = []
    for g in sorted(blocks):
        r = blocks[g]
        fmt = (ov.get(str(g)) or {}).get("format") or prof[g]["rec"]
        comps, comp_anims = components_for(g, anims, valid.get(g))
        rec = args.min_mb * 1e6
        split = len(comps) > 1 and r["content_bytes"] >= rec
        row = dict(group=g, format=fmt, content_bytes=r["content_bytes"],
                   vram_bytes=r["vram_bytes"], pages=r["pages"], animations=len(comp_anims),
                   components=len(comps), recommended=split)
        if split:
            ordered = sorted(comps, key=lambda s: -len(s))
            # 保证 id 稳定：按最小帧号排序
            ordered = sorted(comps, key=lambda s: min(s))
            row["subgroups"] = [
                dict(id="g%d_s%02d" % (g, i),
                     frames=sorted(c),
                     frame_count=len(c),
                     animations=comp_anims.get(next(iter(c)), []))
                for i, c in enumerate(ordered)
            ]
        rows.append(row)

    out = args.out or os.path.join(root, ap.ATLAS_DIR, "fx_split.json")
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(dict(char=args.char, min_mb=args.min_mb, rows=rows), f,
                  ensure_ascii=False, indent=1)

    recs = [x for x in rows if x["recommended"]]
    print("拆组清单 -> %s" % out)
    print("建议拆组 %d 个（内容 ≥%.1fMB 且有 ≥2 个连通分量）" % (len(recs), args.min_mb))
    print("%-7s %7s %5s %4s %4s %s" % ("组", "内容MB", "页底MB", "动画", "子组", "最大子组帧数"))
    for x in sorted(recs, key=lambda y: -y["content_bytes"]):
        mx = max(s["frame_count"] for s in x["subgroups"])
        print("g%-6d %7.2f %5.2f %4d %4d %d" % (
            x["group"], x["content_bytes"] / 1e6, x["vram_bytes"] / 1e6,
            x["animations"], x["components"], mx))


if __name__ == "__main__":
    main()
