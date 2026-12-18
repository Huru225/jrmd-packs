# -*- coding: utf-8 -*-
"""L2 打包期切块 + 图集（离线脚本；制作期一律不动素材）。

设计见 `资源与性能优化方案.md` §L2（2026-12-01 定稿）与 `项目常识.md` §9.11。

做什么：
  1. 扫 `<角色>/*.tscn`、`*.tres`，只认 **SpriteFrames 里的帧贴图**（AnimatedSprite2D 的输入）。
  2. 每帧按 N px 网格（默认 64）切块；网格对齐到帧坐标，画布原点可越出原图，
     块在帧内的 `dx/dy` **原样写进 manifest**（不靠尺寸推算）。
  3. 全透明块直接丢弃；其余按 **整块 RGBA 字节 + 尺寸的 sha1** 精确去重（同一份数据只存一次）。
  4. 块按内容紧裁成变尺寸（默认 `--crop tight`，`--crop grid` 是旧的整块口径），
     skyline 装箱成 512/1024/2048/4096 图页，页边长按总页面积最省选。
  5. 产出 `atlas/atlas_page_N.png` + `atlas/frame_chunks.json`。
  6. 默认校验：A 模式（离线把块拼回整帧）与源帧逐像素 RGBA 比对，零差异才算过。

不做的事：不改源 PNG、不改帧数据/锚点/判定框；不跑 Godot、不写 `.godot/`；只写 `atlas/`。

用法：
  python plugins/tessera/tools/atlas_pack.py --only madara_jie
  python plugins/tessera/tools/atlas_pack.py --only 彳亍 --crop grid      # 复现旧口径
  python plugins/tessera/tools/atlas_pack.py --only 彳亍 --grid 32
  python plugins/tessera/tools/atlas_pack.py                  # 全部角色
  python plugins/tessera/tools/atlas_pack.py --only 彳亍 --no-verify

外部包（sprite_index.json 按 group 分组）：
  python plugins/tessera/tools/atlas_pack.py --only namikaze_minato --group-profile
  python plugins/tessera/tools/atlas_pack.py --only namikaze_minato --group-profile --groups 1800,1870
  python plugins/tessera/tools/atlas_pack.py --only namikaze_minato --group-profile --profile-sample 12
"""
import argparse
import collections
import hashlib
import json
import os
import re
import sys

import numpy as np
from PIL import Image

ENTITY_ROOT_REL = "content/entities"
ATLAS_DIR = "atlas"
MANIFEST_NAME = "frame_chunks.json"
CELLMAP_NAME = "cellmap.bin"
CELLMAP_W = 1024
GROUP_INDEX_NAME = "sprite_index.json"
PROFILE_NAME = "group_profile.json"
OVERRIDE_NAME = "override.json"
GROUP_FORMATS = ("palette4", "palette8", "luma8", "bc3")

ATTR_RE = re.compile(r'([A-Za-z_]+)="([^"]*)"')
EXTREF_RE = re.compile(r'ExtResource\("([^"]+)"\)')
SUBREF_RE = re.compile(r'sprite_frames\s*=\s*SubResource\("([^"]+)"\)')
EXTREF_SF_RE = re.compile(r'sprite_frames\s*=\s*ExtResource\("([^"]+)"\)')


def read_text(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


def blocks_of(text):
    out, header, body = [], None, []
    for line in text.splitlines():
        if line.startswith("["):
            if header is not None:
                out.append((header, "\n".join(body)))
            header, body = line, []
        elif header is not None:
            body.append(line)
    if header is not None:
        out.append((header, "\n".join(body)))
    return out


def attrs(header):
    return {k: v for k, v in ATTR_RE.findall(header)}


def parse_animations(body):
    """SpriteFrames 体 -> [(anim_name, [ExtResource id, ...]), ...]"""
    start = body.find("animations")
    if start < 0:
        return []
    br = body.find("[", start)
    if br < 0:
        return []
    depth, in_array, cur, dicts = 0, False, [], []
    for i in range(br, len(body)):
        ch = body[i]
        if ch == "[" and not in_array:
            in_array = True
            continue
        if not in_array:
            continue
        if ch == "{":
            depth += 1
            if depth == 1:
                cur = []
                continue
        if ch == "}":
            depth -= 1
            if depth == 0:
                dicts.append("".join(cur))
                continue
        if depth >= 1:
            cur.append(ch)
        elif ch == "]":
            break
    out = []
    for d in dicts:
        m = re.search(r'"name"\s*:\s*&"([^"]*)"', d)
        out.append((m.group(1) if m else "", EXTREF_RE.findall(d)))
    return out


def node_path(parent, name):
    parent = (parent or "").strip()
    return name if parent in ("", ".") else parent + "/" + name


def parse_sprite_frames_tres(text):
    """独立 SpriteFrames .tres -> {anim: [texture path]}"""
    ext = {}
    for header, _b in blocks_of(text):
        if header.startswith("[ext_resource"):
            a = attrs(header)
            if a.get("type") == "Texture2D":
                ext[a.get("id")] = a.get("path", "")
    return {name: [ext.get(r, "") for r in refs] for name, refs in parse_animations(text)}


def collect_scene_index(proj, char_dir):
    """{(scene_rel, node_path): {anim: [texture path]}}"""
    entries = {}
    root = os.path.join(proj, ENTITY_ROOT_REL, char_dir)
    tres_cache = {}
    for dirpath, _dirnames, filenames in os.walk(root):
        for fn in sorted(filenames):
            if not fn.endswith((".tscn", ".tres")):
                continue
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace("\\", "/")
            text = read_text(full)
            if rel.endswith(".tres"):
                if 'type="SpriteFrames"' in text and "[gd_resource" in text:
                    entries[(rel, "")] = parse_sprite_frames_tres(text)
                continue
            ext_tex, ext_frames, sub_bodies, node_sf, node_type = {}, {}, {}, {}, {}
            for header, body in blocks_of(text):
                if header.startswith("[ext_resource"):
                    a = attrs(header)
                    if a.get("type") == "Texture2D":
                        ext_tex[a.get("id")] = a.get("path", "")
                    elif a.get("type") == "SpriteFrames":
                        ext_frames[a.get("id")] = a.get("path", "")
                elif header.startswith("[sub_resource"):
                    a = attrs(header)
                    if a.get("type") == "SpriteFrames":
                        sub_bodies[a.get("id")] = body
                elif header.startswith("[node"):
                    a = attrs(header)
                    npath = node_path(a.get("parent"), a.get("name", ""))
                    # 节点可能没有 type（实例化节点），以名字兜底：运行时 A2DE / EffectBase
                    # 就是按 "AnimatedSprite2D" 这个名字找的。
                    node_type[npath] = a.get("type", "") or a.get("name", "")
                    m = SUBREF_RE.search(body)
                    if m:
                        node_sf[npath] = ("sub", m.group(1))
                    else:
                        m = EXTREF_SF_RE.search(body)
                        if m:
                            node_sf[npath] = ("ext", m.group(1))
            for npath, (kind, rid) in node_sf.items():
                # 只认运行时真正会画 SpriteFrames 的节点（AnimatedSprite2D）：块后端就是从它接管的，
                # 其余（AnimationPlayer / Sprite2D 贴图轨道）不打包，保持原图，避免成品缺图。
                if node_type.get(npath) != "AnimatedSprite2D":
                    continue
                if kind == "sub":
                    body = sub_bodies.get(rid)
                    if not body:
                        continue
                    anims = {n: [ext_tex.get(r, "") for r in refs]
                             for n, refs in parse_animations(body)}
                else:
                    tres = ext_frames.get(rid, "")
                    if not tres.startswith("res://"):
                        continue
                    tfull = os.path.join(proj, tres[len("res://"):].replace("/", os.sep))
                    if not os.path.isfile(tfull):
                        continue
                    if tres not in tres_cache:
                        tres_cache[tres] = parse_sprite_frames_tres(read_text(tfull))
                    anims = tres_cache[tres]
                entries[(rel, npath)] = anims
    return entries


IMPORT_STUB = '''[remap]

importer="texture"
type="CompressedTexture2D"
path="res://.godot/imported/%(name)s-%(hash)s.ctex"
metadata={
"vram_texture": true
}

[deps]

source_file="res://%(res)s"
dest_files=["res://.godot/imported/%(name)s-%(hash)s.ctex"]

[params]

compress/mode=2
compress/high_quality=false
compress/lossy_quality=0.7
compress/uastc_level=0
compress/rdo_quality_loss=0.0
compress/hdr_compression=1
compress/normal_map=0
compress/channel_pack=0
mipmaps/generate=false
mipmaps/limit=-1
roughness/mode=0
roughness/src_normal=""
process/channel_remap/red=0
process/channel_remap/green=1
process/channel_remap/blue=2
process/channel_remap/alpha=3
process/fix_alpha_border=false
process/premult_alpha=false
process/normal_map_invert_y=false
process/hdr_as_srgb=false
process/hdr_clamp_exposure=false
process/size_limit=0
detect_3d/compress_to=0
'''


def write_import_stub(proj, res_path):
    """给图集页写一份 [params] compress/mode=2 的导入配置（VRAM 压缩 / S3TC·BC3）。

    只在缺失时写，不覆盖编辑器已经生成过的配置。md5 取源文件路径——引擎首次导入若
    发现内容对不上会自己重写 dest_files，不影响。
    """
    full = os.path.join(proj, res_path[len("res://"):].replace("/", os.sep))
    stub = full + ".import"
    if os.path.exists(stub):
        return False
    with open(stub, "w", encoding="utf-8", newline="\n") as f:
        f.write(IMPORT_STUB % dict(
            name=os.path.basename(full), res=res_path,
            hash=hashlib.md5(res_path.encode("utf-8")).hexdigest()))
    return True


def resolve(proj, res_path):
    if not res_path.startswith("res://"):
        return ""
    return os.path.join(proj, res_path[len("res://"):].replace("/", os.sep))


def _tight_box(blk):
    """块内非透明部分的紧包围盒（块内坐标）-> (x0,y0,w,h)；全透明返回 None"""
    a = blk[:, :, 3]
    ys = np.nonzero(a.any(axis=1))[0]
    xs = np.nonzero(a.any(axis=0))[0]
    if ys.size == 0:
        return None
    return (int(xs[0]), int(ys[0]), int(xs[-1] - xs[0] + 1), int(ys[-1] - ys[0] + 1))


def _canon_bytes(canvas):
    """校验口径：alpha 全通道 + **仅可见处**的 RGB。

    紧裁（`--crop tight`）丢掉的只有 alpha=0 的像素，而这些像素的 RGB 往往是
    非零垃圾值（PS/引擎导出常见）。它们不可见，所以比对时把 `alpha=0` 处的 RGB
    归零——两边同一规范，仍然逐像素严格相等，只是不再对看不见的字节较真。
    """
    a = canvas[:, :, 3:4]
    rgb = np.where(a == 0, 0, canvas[:, :, :3])
    return np.ascontiguousarray(np.concatenate([rgb, a], axis=2)).tobytes()


def plan_frame(img, grid, crop_tight=False, merge_runs=False):
    """帧 -> {w,h,ox,oy,cw,ch,cells[(dx,dy,bw,bh,bytes)],cell_refs,dropped,total,area,hash}

    `crop_tight`：每块再按内容紧包围盒裁到变尺寸块（块数不变、面积大降，去重率会掉一些）；
    `merge_runs`：同行相邻块先横向合并成条（块数大降、面积不变，去重粒度变粗）。

    `cell_refs`：网格里**每个非空格**一条 `(块号, 帧内矩形 dx, dy, 宽, 高)`，
    就是 M1「任意帧坐标 → 图集像素」那张单元格表的源数据；空格不出现。
    紧裁后块矩形可能比格小、也可能跨格（merge_runs），所以矩形**逐格记**、不靠格宽推。
    """
    arr = np.asarray(img.convert("RGBA")) if img.mode != "RGBA" else np.asarray(img)
    h, w = int(arr.shape[0]), int(arr.shape[1])
    ys, xs = np.nonzero(arr[:, :, 3])
    if ys.size == 0:
        return dict(w=w, h=h, ox=0, oy=0, cw=0, ch=0, cells=[], cell_refs=[], dropped=0, total=0,
                    area=0, hash=hashlib.sha1(b"").hexdigest())
    x0, x1 = int(xs.min()), int(xs.max()) + 1
    y0, y1 = int(ys.min()), int(ys.max()) + 1
    ox, oy = (x0 // grid) * grid, (y0 // grid) * grid
    ex, ey = ((x1 + grid - 1) // grid) * grid, ((y1 + grid - 1) // grid) * grid
    cw, chh = ex - ox, ey - oy
    canvas = np.zeros((chh, cw, 4), dtype=np.uint8)
    cells, cell_refs, dropped, total, area = [], [], 0, 0, 0
    for dy in range(oy, ey, grid):
        row = []                      # 本行非空块：[(dx, blk), ...]
        for dx in range(ox, ex, grid):
            total += 1
            blk = np.zeros((grid, grid, 4), dtype=np.uint8)
            ix0, iy0 = max(dx, 0), max(dy, 0)
            ix1, iy1 = min(dx + grid, w), min(dy + grid, h)
            if ix1 > ix0 and iy1 > iy0:
                blk[iy0 - dy:iy1 - dy, ix0 - dx:ix1 - dx] = arr[iy0:iy1, ix0:ix1]
            if not blk[:, :, 3].any():
                dropped += 1
                continue
            canvas[dy - oy:dy - oy + grid, dx - ox:dx - ox + grid] = blk
            row.append((dx, blk))
        if not row:
            continue
        if merge_runs:
            # 同行里 dx 连续的块合成一条（中间断开的仍分开：合了也会把空白算进去）；
            # 条最长 1024px —— 再长就放不进任何候选页、而且一条横跨整行的块对批处理也没好处
            runs, cur = [], None
            for dx, blk in row:
                if (cur is not None and dx == cur["dx"] + cur["w"]
                        and cur["w"] + grid <= 1024):
                    cur["blocks"].append(blk)
                    cur["w"] += grid
                    continue
                cur = dict(dx=dx, w=grid, blocks=[blk])
                runs.append(cur)
            for r in runs:
                strip = np.concatenate(r["blocks"], axis=1)
                cells.append((r["dx"], dy, int(r["w"]), grid,
                              np.ascontiguousarray(strip).tobytes()))
                idx = len(cells) - 1
                for k in range(len(r["blocks"])):
                    cell_refs.append((idx, r["dx"] + k * grid, dy, grid, grid))
                area += int(r["w"]) * grid
            continue
        for dx, blk in row:
            if crop_tight:
                box = _tight_box(blk)
                tx, ty, tw, th = box
                sub = np.ascontiguousarray(blk[ty:ty + th, tx:tx + tw])
                cells.append((dx + tx, dy + ty, tw, th, sub.tobytes()))
                idx = len(cells) - 1
                # 格内矩形：紧裁后只有内容那几像素有效，矩形逐格记（可跨格时为负/大于格宽）
                cell_refs.append((idx, dx + tx, dy + ty, tw, th))
                area += tw * th
            else:
                cells.append((dx, dy, grid, grid, np.ascontiguousarray(blk).tobytes()))
                idx = len(cells) - 1
                cell_refs.append((idx, dx, dy, grid, grid))
                area += grid * grid
    return dict(w=w, h=h, ox=ox, oy=oy, cw=cw, ch=chh, cells=cells, cell_refs=cell_refs,
                dropped=dropped, total=total,
                hash=hashlib.sha1(_canon_bytes(canvas)).hexdigest())


def _align_up(v, a):
    return (v + a - 1) // a * a if a > 0 else v


class Skyline:
    """变尺寸块的 skyline 装箱：块的**占位**宽高都按 align 取整（默认 4）。

    取整不只是为了整齐：页是 VRAM 压缩（BC3 每 4×4 一个块），块左上角落在 4 的倍数、
    占位宽高也是 4 的倍数，才能保证每块自己的像素不与邻块共用同一个压缩块——
    否则压缩会把邻块颜色混进块边缘（`AtlasTexture.filter_clip` 只挡采样，不挡压缩）。
    """

    def __init__(self, size, align):
        self.size = size
        self.align = align
        self.seg = [(0, size, 0)]      # [(x0, x1, y), ...]

    def _split(self, x):
        for k, (a, b, y) in enumerate(self.seg):
            if a < x < b:
                self.seg[k:k + 1] = [(a, x, y), (x, b, y)]
                return

    def _coalesce(self):
        out = [self.seg[0]]
        for a, b, y in self.seg[1:]:
            if out[-1][2] == y and out[-1][1] == a:
                out[-1] = (out[-1][0], b, y)
            else:
                out.append((a, b, y))
        self.seg = out

    def place(self, bw, bh):
        """按 bottom-left 找位置；返回 (x, y)，放不下返回 None。"""
        aw, ah = _align_up(bw, self.align), _align_up(bh, self.align)
        if aw > self.size or ah > self.size:
            return None
        best = None
        seg = self.seg
        for i in range(len(seg)):
            sx = seg[i][0]
            if sx + aw > self.size:
                break
            need, j, y = aw, i, 0
            while j < len(seg) and need > 0:
                y = max(y, seg[j][2])
                need -= seg[j][1] - seg[j][0]
                j += 1
            if need > 0:
                break
            yy = _align_up(y, self.align)
            if yy + ah > self.size:
                continue
            if best is None or (yy, sx) < best:
                best = (yy, sx)
        return None if best is None else (best[1], best[0])

    def occupy(self, x, y, bw, bh):
        aw, ah = _align_up(bw, self.align), _align_up(bh, self.align)
        self._split(x)
        self._split(x + aw)
        for k, (a, b, _y) in enumerate(self.seg):
            if a >= x and b <= x + aw:
                self.seg[k] = (a, b, y + ah)
        self._coalesce()


def pack_variable(sizes, candidates, align=4, area_slack=0.05, order="frame", window=0):
    """sizes: [(w,h)] -> (每块 (page,x,y), 页数, 页边长, 占页面积)

    `order="frame"`（默认）：按块的**首次出现顺序**装页。块 id 就是首用顺序，
    所以同一帧的块基本落在同一张页上 —— 一帧的块越集中，运行时的纹理切换越少
    （实测 解斑：首用顺序 1.1 页/帧，按大小排序 9.1 页/帧）。
    `order="size"`：高 → 面积从大到小（大块先落、小块填缝），装得更紧但打散帧局部性。
    `window`：首用顺序下每 `window` 块为一个窗口，窗口内再按高 → 面积排序（默认 0 = 不排）。
    窗口把「帧局部性」和「同尺寸成组」折中：窗口大装得紧、窗口小切页少。

    页边长在候选里选总页面积最省的（尾页浪费按整页算）。若某个更大的页在总页面积上
    不比最省的多花 `area_slack`，优先选它 —— 尾页浪费更少、页数（数组层数）更少。

    页数**没有上限**：运行时页都装进一张 `Texture2DArray`，shader 只占一个采样器。
    """
    if order == "size":
        order_i = sorted(range(len(sizes)), key=lambda i: (-sizes[i][1], -sizes[i][0] * sizes[i][1]))
    elif window and window > 1:
        order_i = []
        for s in range(0, len(sizes), window):
            grp = list(range(s, min(s + window, len(sizes))))
            grp.sort(key=lambda i: (-sizes[i][1], -sizes[i][0] * sizes[i][1]))
            order_i.extend(grp)
    else:
        order_i = list(range(len(sizes)))
    # 比页还大的块永远放不进去：先把这种候选页剔除，别让装箱空转（合并长条会造出这种块）
    max_w = max((s[0] for s in sizes), default=0)
    max_h = max((s[1] for s in sizes), default=0)
    candidates = [c for c in candidates if c >= _align_up(max_w, align) and c >= _align_up(max_h, align)]
    if not candidates:
        raise ValueError("块 %dx%d 比所有候选页都大，先加大 --page" % (max_w, max_h))
    results = []
    for size in candidates:
        coords = [None] * len(sizes)
        pages, used = 0, 0
        sky = None
        for i in order_i:
            bw, bh = sizes[i]
            while True:
                fresh = sky is None
                if fresh:
                    sky = Skyline(size, align)
                    pages += 1
                pos = sky.place(bw, bh)
                if pos is not None:
                    break
                if fresh:
                    raise ValueError("块 %dx%d 放不进 %d 页（空页都放不下）" % (bw, bh, size))
                sky = None                 # 本页满了，开新页
            x, y = pos
            sky.occupy(x, y, bw, bh)
            coords[i] = (pages - 1, x, y)
            used += _align_up(bw, align) * _align_up(bh, align)
        results.append((pages * size * size, size, coords, pages, used))
    best = min(r[0] for r in results)
    pick = max((r for r in results if r[0] <= best * (1.0 + area_slack)),
               key=lambda r: r[1])
    return pick[2], pick[3], pick[1], pick[4]


def collect_plan(proj, char):
    """该角色里「可打包」的动画：{(场景, 节点路径, 动画): [贴图 res, ...]}

    只收帧贴图**全部落在该角色目录内**的动画；引用 `base/` 共享贴图的跳过，
    保持原图，免得成品里缺图。
    """
    root = os.path.join(proj, ENTITY_ROOT_REL, char)
    entries = collect_scene_index(proj, char)
    plan = {}
    for (scene, npath), anims in entries.items():
        for anim, texs in anims.items():
            if not texs or any(not t for t in texs):
                continue
            ok = all(
                os.path.isfile(resolve(proj, t)) and
                os.path.normcase(resolve(proj, t)).startswith(os.path.normcase(root + os.sep))
                for t in texs)
            if ok:
                plan[(scene, npath, anim)] = texs
    return plan


def load_sprite_groups(root):
    """读 `sprite_index.json` -> {group: [frame dict, ...]}；没有该文件返回 None。

    外部人物包（KiHan 导出）没有 SpriteFrames 树，帧按 `group` 分组；一个 group
    通常就是原包里同一张/同一批纹理的动画帧集合，也是可分卷加载的最小单位。
    """
    p = os.path.join(root, GROUP_INDEX_NAME)
    if not os.path.isfile(p):
        return None
    with open(p, "r", encoding="utf-8") as f:
        idx = json.load(f)
    by = {}
    for _key, v in idx.items():
        g = v.get("group")
        if g is None or not v.get("path"):
            continue
        by.setdefault(int(g), []).append(v)
    return by


def _accumulate_frame(arr, colors, chromas, alphas):
    """把一帧的统计并进三个集合；返回 (内容bbox面积, 可见像素数)。

    `colors` 记 **RGBA 四元组**（不是 RGB）——调色板条目带 alpha，所以透明边缘的
    多级 alpha 也要算进 256 色预算，不能只看 RGB。
    `chromas` 只在**去重后的颜色**上算：逐像素算 chroma 在 2.7 亿像素上太慢，
    而"不同颜色里有多少种色度"与"像素里有多少种"对判型等价。
    """
    a = arr[:, :, 3]
    vis = a > 0
    if not vis.any():
        return 0, 0
    ys, xs = np.nonzero(vis)
    bbox_px = int(xs.max() - xs.min() + 1) * int(ys.max() - ys.min() + 1)
    rgba = ((arr[:, :, 0].astype(np.uint32) << 24) |
            (arr[:, :, 1].astype(np.uint32) << 16) |
            (arr[:, :, 2].astype(np.uint32) << 8) |
            arr[:, :, 3].astype(np.uint32))
    uniq = np.unique(rgba[vis])
    colors.update(int(v) for v in uniq.tolist())
    alphas.update(int(v) for v in np.unique(a[vis]).tolist())
    r = ((uniq >> 24) & 255).astype(np.int32)
    g = ((uniq >> 16) & 255).astype(np.int32)
    b = ((uniq >> 8) & 255).astype(np.int32)
    mx = np.maximum(np.maximum(r, g), b)
    m = mx > 0
    if m.any():
        c = (np.stack([r[m], g[m], b[m]], axis=1) * 31 // mx[m, None]).clip(0, 31)
        chromas.update(int(v) for v in np.unique(
            (c[:, 0] << 10) | (c[:, 1] << 5) | c[:, 2]).tolist())
    return bbox_px, int(vis.sum())


def decide_group_format(colors, chroma):
    """构建期判型：组内唯一 RGBA 数决定调色板位宽（**已计入索引 0 = 透明**）。

    - 可见色 ≤15：4bpp 索引页（16 条调色板，显存减半）
    - 可见色 ≤255：8bpp 索引页（256 条，与 BC3 同为 1 B/px，但**无损**、盘体积更小）
    - 更多：BC3（有损但色域不受限）

    `chroma` 只记录、不参与判型：低色度且高色数的组（灰度渐变）以后可走 luma8，
    但 luma8 单独存 alpha 会变成 2 B/px，不如 BC3，先不做默认。
    """
    if colors <= 15:
        return "palette4"
    if colors <= 255:
        return "palette8"
    return "bc3"


def load_group_override(root):
    """读 `<角色>/atlas/override.json` 的 groups 段；没有返回 {}。"""
    p = os.path.join(root, ATLAS_DIR, OVERRIDE_NAME)
    if not os.path.isfile(p):
        return {}
    try:
        with open(p, "r", encoding="utf-8") as f:
            doc = json.load(f)
        return doc.get("groups") or {}
    except (OSError, ValueError):
        return {}


def ensure_group_override(root, char):
    """没有 override.json 时写一份空壳（**不预填**，避免把自动判型锁死）。"""
    p = os.path.join(root, ATLAS_DIR, OVERRIDE_NAME)
    if os.path.isfile(p):
        return False
    os.makedirs(os.path.dirname(p), exist_ok=True)
    doc = {
        "version": 1,
        "_readme": ("人工兜底：只写要强制改的组，例如 "
                    '{"groups": {"1870": {"format": "bc3"}, "1800": {"format": "palette8", '
                    '"grid": 32}}}。format 取 palette4/palette8/luma8/bc3；'
                    "未列出的组按 atlas/group_profile.json 的 rec 自动。"),
        "groups": {},
    }
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
    return True


def profile_groups(root, by, sample=0, override=None):
    """按 group 统计并判型 -> (rows, totals)。

    `sample` 为每组抽样帧数（0 = 全量）。判型要的是"这组到底有多少色"，
    抽样会把大组长尾颜色漏掉，构建期默认全量；只在快速试算时抽样。
    """
    override = override or {}
    rows = []
    totals = collections.Counter()
    for g in sorted(by):
        fs = by[g]
        picked = fs
        if sample and len(fs) > sample:
            step = len(fs) / float(sample)
            picked = [fs[int(i * step)] for i in range(sample)]
        colors, chromas, alphas = set(), set(), set()
        bbox_px = vis_px = 0
        for v in picked:
            p = os.path.join(root, v["path"])
            if not os.path.isfile(p):
                continue
            with Image.open(p) as im:
                arr = np.asarray(im.convert("RGBA"))
            bb, vis = _accumulate_frame(arr, colors, chromas, alphas)
            bbox_px += bb
            vis_px += vis
        n = len(picked)
        colors_n = len(colors)
        auto = decide_group_format(colors_n, len(chromas))
        ov = override.get(str(g)) or {}
        rec = ov.get("format") if ov.get("format") in GROUP_FORMATS else auto
        row = dict(
            group=g, frames=len(fs), sampled=n,
            content_mb=round(bbox_px * 4 / 1e6, 1),
            visible_mb=round(vis_px * 4 / 1e6, 1),
            colors=colors_n, chroma5=len(chromas), alpha_levels=len(alphas),
            rec=rec, auto=auto, source=("override" if rec != auto else "auto"),
        )
        if ov.get("grid"):
            row["grid"] = int(ov["grid"])
        rows.append(row)
        totals[rec] += 1
        totals["_mb_" + rec] += row["content_mb"]
    rows.sort(key=lambda r: -r["content_mb"])
    return rows, totals


def write_group_profile(root, char, rows, totals, sample):
    """写 `<角色>/atlas/group_profile.json`，并打印一张按体积排序的表。"""
    out_dir = os.path.join(root, ATLAS_DIR)
    os.makedirs(out_dir, exist_ok=True)
    out = os.path.join(out_dir, PROFILE_NAME)
    doc = {
        "version": 1, "char": char, "sample": sample,
        "groups": len(rows), "total_mb": round(sum(r["content_mb"] for r in rows), 1),
        "by_format": {k: totals[k] for k in GROUP_FORMATS if totals[k]},
        "by_format_mb": {k: round(totals["_mb_" + k], 1) for k in GROUP_FORMATS if totals[k]},
        "rows": rows,
    }
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
    print("group profile: %d 组 / %.1f MB / 抽样 %s -> %s" % (
        len(rows), doc["total_mb"], "全量" if not sample else sample, out))
    print("  " + " | ".join("%s %d 组 %.1f MB" % (
        k, doc["by_format"].get(k, 0), doc["by_format_mb"].get(k, 0.0)) for k in
        ("palette4", "palette8", "bc3") if doc["by_format"].get(k)))
    print("%-7s %5s %6s %6s %5s %5s %6s  %s" % (
        "组", "帧", "内容MB", "可见MB", "色数", "chroma", "alpha", "判型"))
    for r in rows[:12]:
        print("g%-6d %5d %6.1f %6.1f %5d %5d %6d  %s%s" % (
            r["group"], r["frames"], r["content_mb"], r["visible_mb"], r["colors"],
            r["chroma5"], r["alpha_levels"], r["rec"],
            "（人工）" if r["source"] == "override" else ""))
    if len(rows) > 12:
        print("  … 其余 %d 组见 JSON" % (len(rows) - 12))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--proj", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap.add_argument("--only", default="")
    ap.add_argument("--grid", type=int, default=64)
    ap.add_argument("--page", type=int, default=4096)
    ap.add_argument("--page-only", action="store_true",
                    help="只用 --page 指定的页边，不做「最省页面积」选择")
    ap.add_argument("--crop", choices=("grid", "tight"), default="tight",
                    help="grid = 整块 64×64（旧口径）；tight = 每块再按内容紧裁成变尺寸块")
    ap.add_argument("--merge-runs", action="store_true",
                    help="同行相邻块先横向合并成条（块数少、去重粒度粗）")
    ap.add_argument("--align", type=int, default=4,
                    help="块占位宽高与左上角对齐量（BC3 是 4×4，默认 4）")
    ap.add_argument("--order", choices=("frame", "size"), default="frame",
                    help="frame = 按首次出现顺序（帧局部性好、纹理切换少）；size = 大块先落")
    ap.add_argument("--window", type=int, default=512,
                    help="首用顺序下每个窗口内部再按大小排序（0 = 不排）")
    ap.add_argument("--no-verify", action="store_true")
    ap.add_argument("--group-profile", action="store_true",
                    help="按 sprite_index.json 的 group 统计颜色/色度/内容面积并判型（不打包）")
    ap.add_argument("--groups", default="",
                    help="逗号分隔的组号，配合 --group-profile；空 = 该角色全部组")
    ap.add_argument("--profile-sample", type=int, default=0,
                    help="每组抽样帧数；0 = 全量（默认，判型必须全量才准）")
    args = ap.parse_args()

    proj = args.proj
    ent_root = os.path.join(proj, ENTITY_ROOT_REL)
    chars = sorted(d for d in os.listdir(ent_root) if os.path.isdir(os.path.join(ent_root, d)))
    if args.only:
        chars = [c for c in chars if c == args.only]
        if not chars:
            print("没有这个角色目录:", args.only)
            return 1

    if args.group_profile:
        wanted = None
        if args.groups:
            wanted = set()
            for s in args.groups.split(","):
                s = s.strip()
                if not s:
                    continue
                try:
                    wanted.add(int(s))
                except ValueError:
                    print("组号不是整数，忽略:", s)
        for char in chars:
            root = os.path.join(ent_root, char)
            by = load_sprite_groups(root)
            if not by:
                print("跳过（没有 %s）: %s" % (GROUP_INDEX_NAME, char))
                continue
            if wanted is not None:
                missing = sorted(wanted - set(by))
                if missing:
                    print("该角色没有这些组:", missing)
                by = {g: fs for g, fs in by.items() if g in wanted}
            rows, totals = profile_groups(root, by, args.profile_sample,
                                          load_group_override(root))
            if ensure_group_override(root, char):
                print("  已写 override.json 空壳（只写要强制改的组，不预填）")
            write_group_profile(root, char, rows, totals, args.profile_sample)
        return 0

    page_candidates = [args.page] if args.page_only else \
        [s for s in (4096, 2048, 1024, 512) if s <= args.page]

    totals = dict(chars=0, frames=0, orig_px=0, cells=0, dropped=0, unique=0,
                  content_px=0, vram_px=0, png_before=0, png_atlas=0, pages=0,
                  mism=0, checked=0, imports=0, touch=0.0)
    report = []
    for char in chars:
        root = os.path.join(ent_root, char)
        plan = collect_plan(proj, char)
        if not plan:
            continue

        unique, ubuf, cache, frames_by_key = {}, [], {}, {}
        for key, texs in plan.items():
            out = []
            for t in texs:
                full = resolve(proj, t)
                rec = cache.get(t)
                if rec is None:
                    img = Image.open(full)
                    rec = plan_frame(img, args.grid, args.crop == "tight", args.merge_runs)
                    cache[t] = rec
                    totals["frames"] += 1
                    totals["orig_px"] += img.width * img.height
                    totals["png_before"] += os.path.getsize(full)
                ids = []
                for dx, dy, bw, bh, data in rec["cells"]:
                    # 尺寸进哈希：同内容不同尺寸（紧裁后可能出现）不能当同一块
                    h = hashlib.sha1(b"%d,%d|" % (bw, bh) + data).hexdigest()
                    bid = unique.get(h)
                    if bid is None:
                        bid = len(ubuf)
                        unique[h] = bid
                        ubuf.append((bw, bh, data))
                    ids.append((bid, dx, dy))
                totals["cells"] += rec["total"]
                totals["dropped"] += rec["dropped"]
                out.append(dict(w=rec["w"], h=rec["h"], ox=rec["ox"], oy=rec["oy"],
                                cw=rec["cw"], ch=rec["ch"], hash=rec["hash"], ids=ids,
                                cell_refs=rec["cell_refs"]))
            frames_by_key[key] = out

        try:
            coords, n_pages, page_size, used = pack_variable(
                [(b[0], b[1]) for b in ubuf], page_candidates, args.align,
                order=args.order, window=args.window)
        except ValueError as e:
            print("跳过 %s：%s" % (char, e))
            continue
        pages = [np.zeros((page_size, page_size, 4), dtype=np.uint8) for _ in range(n_pages)]
        for i, (bw, bh, data) in enumerate(ubuf):
            p, x, y = coords[i]
            pages[p][y:y + bh, x:x + bw] = np.frombuffer(data, dtype=np.uint8).reshape(bh, bw, 4)

        atlas_dir = os.path.join(root, ATLAS_DIR)
        os.makedirs(atlas_dir, exist_ok=True)
        for old in os.listdir(atlas_dir):
            if old.startswith("atlas_page_") and old.endswith(".png"):
                os.remove(os.path.join(atlas_dir, old))
        page_res = []
        page_bytes = 0
        for pi, arr in enumerate(pages):
            out = os.path.join(atlas_dir, "atlas_page_%d.png" % pi)
            Image.fromarray(arr).save(out, optimize=True)
            page_bytes += os.path.getsize(out)
            res = "res://%s/%s/%s/atlas_page_%d.png" % (ENTITY_ROOT_REL, char, ATLAS_DIR, pi)
            page_res.append(res)
            totals["imports"] += 1 if write_import_stub(proj, res) else 0

        sources = sorted(set(
            "res://" + os.path.relpath(resolve(proj, t), proj).replace(os.sep, "/")
            for texs in plan.values() for t in texs))

        manifest = {
            "version": 1, "char": char, "grid": args.grid, "page": page_size,
            "crop": args.crop, "merge_runs": bool(args.merge_runs), "align": args.align,
            "order": args.order, "window": args.window,
            "pages": page_res,
            "sources": sources,
            "frames": {},
        }
        mismatch = 0
        checked = 0
        touch = 0
        # M1 单元格表：**每帧一格一条（含空格）**，2 个 texel（RGBA32F）——
        #   texel0 = (图集页内 x, y, 宽, 高)，单位图集像素
        #   texel1 = (帧内矩形 dx, dy, 页号, 1)；空格 texel1.w = 0
        # 必须是**稠密**排布（行优先 cy*cols+cx）：shader 里要用 O(1) 下标直接定位，
        # 早先按「只写非空格」紧排过，结果 shader 查到的全是隔壁格的矩形（整帧错位）。
        # 全项目一格一条、按帧连续排，行宽固定 CELLMAP_W。
        cellmap_texels = []
        for key, frames in frames_by_key.items():
            out_frames = []
            for fr in frames:
                chunks = []
                for bid, dx, dy in fr["ids"]:
                    bw, bh, _data = ubuf[bid]
                    p, x, y = coords[bid]
                    chunks.append([p, x, y, dx, dy, bw, bh])
                cell_off = len(cellmap_texels)
                cols, rows = fr["cw"] // args.grid, fr["ch"] // args.grid
                by_cell = {}
                for ref in fr["cell_refs"]:
                    idx, rx, ry, rw, rh = ref
                    # 紧裁后 rect 原点不等于格原点（tx/ty 可能 >0），格号要从 rect 原点反推
                    by_cell[((rx - fr["ox"]) // args.grid, (ry - fr["oy"]) // args.grid)] = ref
                for cy in range(rows):
                    for cx in range(cols):
                        ref = by_cell.get((cx, cy))
                        if ref is None:
                            cellmap_texels.append((0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
                            continue
                        idx, rx, ry, rw, rh = ref
                        bid, cdx, cdy = fr["ids"][idx]
                        p, x, y = coords[bid]
                        cellmap_texels.append((x + (rx - cdx), y + (ry - cdy), rw, rh,
                                               rx, ry, p, 1.0))
                out_frames.append({
                    "w": fr["w"], "h": fr["h"],
                    "canvas": {"w": fr["w"], "h": fr["h"]},
                    "ox": fr["ox"], "oy": fr["oy"], "cw": fr["cw"], "ch": fr["ch"],
                    "grid_cols": cols,
                    "grid_rows": rows,
                    "cellmap_offset": cell_off,
                    "chunks": chunks,
                })
                # 一帧的块落在几张页上 = 这一帧最坏要几次纹理切换（批处理按页分组）
                if chunks:
                    touch += len({c[0] for c in chunks})
                if not args.no_verify:
                    canvas = np.zeros((fr["ch"], fr["cw"], 4), dtype=np.uint8)
                    for p, x, y, dx, dy, cw2, ch2 in chunks:
                        canvas[dy - fr["oy"]:dy - fr["oy"] + ch2,
                               dx - fr["ox"]:dx - fr["ox"] + cw2] = pages[p][y:y + ch2, x:x + cw2]
                    checked += 1
                    if hashlib.sha1(_canon_bytes(canvas)).hexdigest() != fr["hash"]:
                        mismatch += 1
            manifest["frames"]["%s|%s|%s" % key] = out_frames

        # 烘单元格表成裸 RGBA32F（Godot 侧 Image.FORMAT_RGBAF 直接吃字节，不需要 PNG）
        n_cells = len(cellmap_texels)
        cellmap_w = CELLMAP_W
        cellmap_h = max(1, (n_cells * 2 + cellmap_w - 1) // cellmap_w)
        buf = np.zeros((cellmap_h * cellmap_w, 4), dtype=np.float32)
        if n_cells:
            arr = np.asarray(cellmap_texels, dtype=np.float32)
            buf[:n_cells * 2] = arr.reshape(-1, 4)
        cellmap_bin = os.path.join(atlas_dir, CELLMAP_NAME)
        buf.reshape(cellmap_h, cellmap_w, 4).tofile(cellmap_bin)
        manifest["cellmap"] = {
            "bin": "res://%s/%s/%s/%s" % (ENTITY_ROOT_REL, char, ATLAS_DIR, CELLMAP_NAME),
            "w": cellmap_w, "h": cellmap_h, "format": "rgba32f", "cells": n_cells,
        }
        with open(os.path.join(atlas_dir, MANIFEST_NAME), "w", encoding="utf-8") as f:
            json.dump(manifest, f, ensure_ascii=False, separators=(",", ":"))

        content_px = sum(b[0] * b[1] for b in ubuf)
        vram_px = n_pages * page_size * page_size
        totals["chars"] += 1
        totals["unique"] += len(ubuf)
        totals["content_px"] += content_px
        totals["vram_px"] += vram_px
        totals["png_atlas"] += page_bytes
        totals["pages"] += n_pages
        totals["mism"] += mismatch
        totals["checked"] += checked
        totals["touch"] += touch
        report.append(dict(char=char, frames=len(cache), blocks=len(ubuf), pages=n_pages,
                           page=page_size, content_px=content_px, vram_px=vram_px,
                           png_bytes=page_bytes, cells=totals["cells"],
                           dropped=totals["dropped"], mismatch=mismatch, checked=checked,
                           touch_per_frame=(touch / checked) if checked else 0.0))

    print()
    print("%-30s %5s %7s %4s %6s %9s %9s %9s %6s %7s" % (
        "角色", "帧", "唯一块", "页", "页边", "内容px M", "页底px M", "图集PNG MB",
        "触页/帧", "校验"))
    for r in report:
        print("%-30s %5d %7d %4d %6d %9.2f %9.2f %9.1f %6.1f %7s" % (
            r["char"], r["frames"], r["blocks"], r["pages"], r["page"],
            r["content_px"] / 1e6, r["vram_px"] / 1e6, r["png_bytes"] / 1048576,
            r["touch_per_frame"], "OK" if r["mismatch"] == 0 else "差异%d" % r["mismatch"]))
    print("-" * 108)
    print("合计 %d 角色：帧 %d / 原图 %.1fM px / 块 %d（空块 %.1f%%）/ 去重后 %d / 图页 %d" % (
        totals["chars"], totals["frames"], totals["orig_px"] / 1e6, totals["cells"],
        (100.0 * totals["dropped"] / totals["cells"]) if totals["cells"] else 0.0,
        totals["unique"], totals["pages"]))
    print("账本：源 PNG %.1f MB → 图集 PNG %.1f MB（盘）｜内容 px %.1fM（BC3 %.1f MB）｜页底 px %.1fM（实际显存 BC3 %.1f MB，装填率 %.1f%%）｜平均每帧触页 %.1f｜校验 %d 帧差异 %d｜新写导入配置 %d 份" % (
        totals["png_before"] / 1048576, totals["png_atlas"] / 1048576,
        totals["content_px"] / 1e6, totals["content_px"] / 1048576,
        totals["vram_px"] / 1e6, totals["vram_px"] / 1048576,
        (100.0 * totals["content_px"] / totals["vram_px"]) if totals["vram_px"] else 0.0,
        (totals["touch"] / totals["checked"]) if totals["checked"] else 0.0,
        totals["checked"], totals["mism"], totals["imports"]))
    return 0 if totals["mism"] == 0 else 2


if __name__ == "__main__":
    sys.exit(main())
