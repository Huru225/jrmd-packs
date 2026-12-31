# 通用特效

包含不随编辑器分享包分发的四个通用打击特效：`bladeLight`、`blunt`、`hardCollision`、`common`。

## 分类与安装位置

分类是「特效」（类型 `effect`），默认安装目录 `res://plugins/huru_effect__fx_common`。

包内 `path_aliases` 记录了作者侧前缀 `res://content/entities/base/effects/fx_common/`；安装器会改写成实际安装目录，安装到别的位置也能正常加载贴图和脚本。四个特效仍继承宿主 `res://content/entities/base/effects/effects_base.tscn` 与 `EffectBase`。

## 目录

- `bladeLight/effects_base.tscn`
- `blunt/effects_base.tscn`
- `hardCollision/effects_base.tscn`
- `common/_common_hit.tscn`
