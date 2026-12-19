# 决斗场（huru）

作者：Huru225 · 命名空间 `huru` · 包 id `huru:duel`

多层视差背景的决斗场舞台，自带背景音乐。装好后会由 `runtime.gd` 调用
`PluginRegistry.register_stage("huru:duel", "决斗场", …)` 登记进舞台名单，
开局随机选图时就会抽到它（内置的 `normal` 不受影响）。

## 包里有什么

| 文件 | 说明 |
| --- | --- |
| `duel.tscn` | 舞台场景：天空 / 远山 / 建筑 / 地面四层 `Parallax2D`，挂宿主的 `res://stages/stage.gd` |
| `bg.png`、`0.png` ~ `3.png` | 各层背景图 |
| `终极战斗序曲.ogg` | 舞台 BGM，放在场景的 `bgm` 上 |
| `runtime.gd` | 包入口，`setup(registry)` 里登记舞台，场景路径按脚本自身目录拼 |

## 安装位置

- 默认装在 `res://plugins/huru__duel`，安装时可改到 `res://` 下任意目录。
- `duel.tscn` 里写的是默认前缀 `res://plugins/huru__duel/`：安装器改目录名时会把这些
  文本路径一起改写；`runtime.gd` 则从脚本自身路径算 `duel.tscn` 的位置。

## 依赖

无。需要宿主带 `PluginRegistry.register_stage`（4.0 起）。