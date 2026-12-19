# 大力王

实体 / 人物 角色包
命名空间 `huru_entity` · 包 id `huru_entity:daliwang`

## 包里有什么

| 文件 | 说明 |
| --- | --- |
| `entity.tscn` / `entity.gd` / `main.tres` | 角色主体场景、脚本与数值 |
| `visual_script.json` | 视觉脚本（已清掉 `ssn` 特效引用） |
| `attackboxes.json` / `entity_frame_data.json` / `info_points.json` | 攻击框、帧数据、骨骼挂点 |
| `effect_bindings.json` / `eff/` | 特效绑定与帧特效 |
| `img/` / `portraits/` | 帧贴图与选人/战斗头像 |
| `sub/` | 子实体 |
| `runtime.gd` | 包入口，向角色列表登记自己 |

## 安装位置

分类是「实体 -> 人物」，安装窗推荐位置 `res://content/entities`；装到别的父目录选人界面找不到角色。

## 不随包分发的文件

- `atlas/` 原图集
- `.uid`、`.import` 缓存与各种备份文件

见包根 `.jrmdignore`。

## 依赖

无
