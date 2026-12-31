# 千手柱间语音播报

千手柱间对局语音播报：11 个事件、13 条语音
命名空间 `huru_audio` · 包 id `huru_audio:voice_hashirama`

## 署名与来源

- KiHan 语音素材原作
- Huru225 整理封装

## 包里有什么

| 文件 | 说明 |
| --- | --- |
| `events.json` | 音频事件库（version 3）：11 个事件，`variants[].file` 按相对路径引用语音 |
| `pvp_ui_hashirama_*.wav` | 13 条语音文件 |

事件一览：

| 事件 id | 文本 | 语音 |
| --- | --- | --- |
| `round_1` ~ `round_5` | 第一~第五回合 | `c` / `d` / `e` / `f` / `g_01` |
| `round_final` | 最终回合 | `g_02` |
| `battle_start` | 战斗开始 | `b` |
| `victory` | 胜利 | `i` |
| `victory_perfect` | 完美胜利 | `j` |
| `winner_decided` | 胜负已分 | `h_01` / `h_02`（随机） |
| `load_complete` | 加载完成 | `a_01` / `a_02`（随机） |

## 分类与安装位置

分类是「音频 / 语音播报」（类型 `voice_announcement`），安装窗推荐位置 `res://content/audio/voice_announcement`

装完不会自动写进 `data/voice_packs.json`（不替玩家注册）。要用时在游戏里打开「假人慢打」插件菜单 →「编辑」→「内容注册表」→「语音播报」→「新增条目」，id 填 `huru_audio:voice_hashirama`（或安装目录名），点「设为默认」并保存，重开游戏生效。

## 依赖

无
