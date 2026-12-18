extends RefCounted
## Tessera 分块图集的运行时接缝。
##
## 核心只在两个时点叫一声（tessera:sprite_ready / tessera:effects_ready），
## 并在水面倒影取整帧时走一次服务查询（tessera:frame_canvas）。
## 本包不在时这三处都是空操作，画面退回整帧原图，不报错、不残留。

const ChunkAtlas = preload("res://plugins/tessera/chunk_atlas.gd")

func setup(registry) -> void:
	registry.on("tessera:sprite_ready", _on_sprite_ready, {"id": "tessera:sprite_ready"})
	registry.on("tessera:effects_ready", _on_effects_ready, {"id": "tessera:effects_ready"})
	registry.provide("tessera:frame_canvas", Callable(ChunkAtlas, "frame_canvas"))

func _on_sprite_ready(owner_root: Node, spr: AnimatedSprite2D) -> void:
	ChunkAtlas.attach(owner_root, spr)

func _on_effects_ready(owner_root: Node) -> void:
	ChunkAtlas.attach_tree(owner_root)
