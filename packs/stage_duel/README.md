# 决斗场

KiHan 场景移植
命名空间 `huru_stage` · 包 id `huru_stage:duel`

## 署名与来源

- KiHan 美术素材
- Huru225 移植封装

## 包里有什么

| 文件 | 说明 |
| --- | --- |
| `duel.tscn` | 舞台场景：天空 / 远山 / 建筑 / 地面四层 `Parallax2D`，挂宿主的 `res://content/stages/stage.gd` |
| `bg.png`、`0.png` ~ `3.png` | 各层背景图；`bg.png` 同时作为包封面 |
| `runtime.gd` | 包入口，`setup(registry)` 里登记舞台，场景路径按脚本自身目录拼 |

## 安装位置

- 分类是「舞台」，安装窗推荐位置 `res://content/stages`；安装时仍可改到 `res://` 下任意目录

## 封面

`pack.json` 里 `"market": {"cover": "bg.png"}` 指定包封面（也可用根字段 `"icon"`）
换成自己的封面：放一张正方形 PNG/JPG/WebP 到包目录，把 `cover` 改成对应相对路径即可

## 依赖

无
