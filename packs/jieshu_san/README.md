# 解术·散

实体 / 秘卷 包
命名空间 `huru_entity` · 包 id `huru_entity:jieshu_san`

## 安装位置

分类是「实体 -> 秘卷」，安装窗推荐位置 `res://content/entities`。

包内自引用写的是作者目录 `res://content/entities/解术_散/`，清单里用 `path_aliases` 把它指向本包；工坊安装时会自动改写成实际安装目录，安装时改成别的目录名也不会找不到子实体。

默认安装后目录名是 `huru_entity__jieshu_san`；如果安装时改了目录名，下面注册表里的 id 要填实际的目录名。

## 注册

安装后到 **注册编辑器 -> 秘卷** 页新增条目：

- 名称：`解术·散`
- id：`huru_entity__jieshu_san`（实际安装目录名）

保存后测试模式会按 `data/scrolls.json` 的顺序带上第一个可用秘卷。

## 依赖

无。
