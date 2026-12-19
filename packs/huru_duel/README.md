# 决斗场（huru）

Godot 移植与舞台封装：Huru225 · 场景素材提取自 KiHan（非 Huru225 原创）
命名空间 `huru` · 包 id `huru:duel`

多层视差背景的决斗场舞台，包里不带背景音乐。装好后会由 `runtime.gd` 调用
`PluginRegistry.register_stage("huru:duel", "决斗场", …)` 登记进舞台名单，
开局随机选图时就会抽到它（内置的 `normal` 不受影响）。

## 署名与来源

- 场景美术素材（背景图层）提取自 KiHan，原作者为 KiHan。
- Huru225 负责把素材移植到 Godot、搭建舞台场景并封装成包。

## 包里有什么

| 文件 | 说明 |
| --- | --- |
| `duel.tscn` | 舞台场景：天空 / 远山 / 建筑 / 地面四层 `Parallax2D`，挂宿主的 `res://stages/stage.gd` |
| `bg.png`、`0.png` ~ `3.png` | 各层背景图；`bg.png` 同时作为包封面 |
| `runtime.gd` | 包入口，`setup(registry)` 里登记舞台，场景路径按脚本自身目录拼 |

包内不包含任何音频文件；`duel.tscn` 的 `bgm` 留空，宿主 `stages/stage.gd` 对空
`bgm` 已做判空，不会因为缺少音乐报错。需要舞台音乐时，可在场景里给 `bgm` 指定
宿主已有的音频资源或自行添加音频后重新打包。

## 安装位置

- 分类是「舞台」，安装窗推荐位置 `res://stages/huru__duel`；安装时仍可改到 `res://` 下任意目录。
- `duel.tscn` 里写的是默认前缀 `res://plugins/huru__duel/`：安装器改目录名时会把这些
  文本路径一起改写；`runtime.gd` 则从脚本自身路径算 `duel.tscn` 的位置。

## 封面

`pack.json` 里 `"market": {"cover": "bg.png"}` 指定包封面（也可用根字段 `"icon"`）。
换成自己的封面：放一张正方形 PNG/JPG/WebP 到包目录，把 `cover` 改成对应相对路径即可。

## 依赖

无。需要宿主带 `PluginRegistry.register_stage`（4.0 起）。