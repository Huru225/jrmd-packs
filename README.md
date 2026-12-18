# jrmd-packs

《假人慢打》扩展包仓库（多包一仓，只放源文件）。

[![deploy](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FHuru225%2Fjrmd-actions%2Fmain%2Fbadge.json)](https://github.com/Huru225/jrmd-actions/actions)

- `packs/<目录>/`：包源文件，每个目录一份 `pack.json`
- 仓库 topic：`jrmd-pack`（`Huru225/jrmd-actions` 按这个标签自动发现）
- 构建产物、Release 与快照都在 `Huru225/jrmd-actions`：
  `https://raw.githubusercontent.com/Huru225/jrmd-actions/main/generated/packs.json`

改包请升 `version_code`；同一个版本号内容变化会被构建拒绝。隐藏项、`.godot`、缓存、符号链接不进包。