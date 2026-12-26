# jrmd-packs

《假人慢打》扩展包仓库（多包一仓，只放源文件）。

[![deploy](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FHuru225%2Fjrmd-actions%2Fmain%2Fbadge.json)](https://github.com/Huru225/jrmd-actions/actions)
[![indexed](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FHuru225%2Fjrmd-actions%2Fmain%2Fstatus%2FHuru225__jrmd-packs.json)](https://github.com/Huru225/jrmd-actions)

- `packs/<目录>/`：包源文件，每个目录一份 `pack.json`
- 仓库 topic：`jrmd-pack`（`Huru225/jrmd-actions` 按这个标签自动发现）
- 索引与收录状态在 `Huru225/jrmd-actions`：`generated/packs.json` / `status/Huru225__jrmd-packs.json`
- 本仓不放任何构建产物；安装时客户端按 `pack.json` 取（仓库文件走 codeload 整仓快照，声明 `release_artifacts` 的走作者 Release 附件）

改包请升 `version_code`。包目录内容哈希会写进索引，客户端装完比对。

包目录可放 `.jrmdignore`（类似 `.gitignore`，支持 `#` 注释、`!` 反选、结尾 `/` 只匹配目录、`*` / `**` / `?`）；命中的文件不进哈希、校验、打包与安装，例如排除 `atlas/`、`*.bak_launch`。`pack.json` 与 `.jrmdignore` 本身不会被忽略。

未发布的草稿包：把 `pack.json` 改名为 `pack.draft.json`，扫描只认 `pack.json`，不会进工坊；发布时改回 `pack.json` 并确认 `id` 不与已有包重复。