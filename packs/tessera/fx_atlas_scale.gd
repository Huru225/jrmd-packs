extends RefCounted
## C 线：按实际显示比例降采样后的特效页运行时。
## 构建期 atlas_fx_usage_scale.py 产出 builds/fx_usage_scale_whitelist/g<组>/，fx_scale_runtime.py 收进
## content/entities/namikaze_minato/atlas/fx_scale/g<组>/ 并生成 atlas/fx_usage_scale_manifest.json。
## 调用方是 air_effect.gd 的普通 Sprite2D（centered=false），不是 AnimatedSprite2D：每帧按 manifest 摆块；
## 块坐标是降采样后的帧坐标，内容节点再按 orig_w / w 放大回原显示尺寸 —— sx/sy、锚点、旋转、pivot.scale 都不用改。
## 页数没有 8 页限制（g55 有 13 页），走 AtlasTexture，块之间不重叠、不排序。不带 class_name，调用方 preload。

const ATLAS_ROOT := "res://content/entities/namikaze_minato/atlas/fx_scale/"
const MANIFEST_FILE := "fx_usage_scale_manifest.json"
const MANIFEST_PATH := "res://content/entities/namikaze_minato/atlas/manifests/fx_usage_scale_manifest.json"

static var _manifest: Dictionary = {}
static var _loaded := false
static var _pages: Dictionary = {}
static var _regions: Dictionary = {}

static var _cfg := {}

static func _config() -> Dictionary:
	if not _cfg.is_empty():
		return _cfg
	var text := FileAccess.get_file_as_string("res://plugins/tessera/config.json")
	var parsed = JSON.parse_string(text) if text != "" else null
	_cfg = parsed if parsed is Dictionary else {}
	return _cfg

static func enabled() -> bool:
	if Engine.is_editor_hint():
		return false
	var env: String = OS.get_environment("JRMD_FX_SCALE")
	if env != "":
		return int(env) != 0
	return int(_config().get("fx_atlas_scale", 1)) != 0

static func manifest() -> Dictionary:
	if _loaded:
		return _manifest
	_loaded = true
	var path: String = MANIFEST_PATH
	# 兼容旧产物把合并清单直接放在 atlas/ 下；优先 manifests/ 新布局。
	if not FileAccess.file_exists(path):
		path = "res://content/entities/namikaze_minato/atlas/" + MANIFEST_FILE
	if not FileAccess.file_exists(path):
		return _manifest
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(path))
	if parsed is Dictionary:
		_manifest = parsed
	return _manifest

static func group(g: int) -> Dictionary:
	var groups: Dictionary = manifest().get("groups", {})
	var key := str(g)
	if not groups.has(key):
		return {}
	var entry = groups[key]
	return entry if entry is Dictionary else {}

static func frame(g: int, n: int) -> Dictionary:
	var entry := group(g)
	if entry.is_empty():
		return {}
	var frames: Dictionary = entry.get("frames", {})
	var key := "g%d/%04d" % [g, n]
	var fd = frames.get(key, {})
	return fd if fd is Dictionary else {}
	## 动作里只要有一帧落在 C 清单里，就值得挂 view；具体缺帧仍逐帧回退原图。

static func has_any(frames: Array) -> bool:
	for f in frames:
		if not (f is Dictionary):
			continue
		var g := int(f.get("g", -1))
		if g < 0:
			continue
		if not frame(g, int(f.get("n", 0))).is_empty():
			return true
	return false

static func page_texture(res: String) -> Texture2D:
	if _pages.has(res):
		return _pages[res]
	var tex: Texture2D = null
	# 只有真正的导入产物存在时才走 load；刚写 .import、还没跑过导入时，
	# ResourceLoader.exists 会为真但 load 会报“ctex 打不开”，这里直接走裸 PNG。
	if ResourceLoader.exists(res) and _has_imported(res):
		tex = load(res) as Texture2D
	if tex == null:
		var disk: String = ProjectSettings.globalize_path(res)
		if FileAccess.file_exists(disk):
			var img := Image.load_from_file(disk)
			if img != null:
				tex = ImageTexture.create_from_image(img)
				if OS.get_environment("JRMD_FX_SCALE_LOG") != "":
					print("[fx_scale] 页未导入，按裸 PNG 读盘: %s (%s)" % [res, str(tex.get_size())])
	_pages[res] = tex
	return tex

static func _has_imported(res: String) -> bool:
	var stub := res + ".import"
	if not FileAccess.file_exists(stub):
		return false
	var text := FileAccess.get_file_as_string(stub)
	for line in text.split("\n"):
		line = line.strip_edges()
		if not line.begins_with("path"):
			continue
		var eq := line.find("=")
		if eq < 0:
			continue
		var value := line.substr(eq + 1).strip_edges().trim_prefix("\"").trim_suffix("\"")
		if value.begins_with("res://") and FileAccess.file_exists(value):
			return true
	return false

static func region(g: int, pid: int, x: int, y: int, w: int, h: int) -> Texture2D:
	var entry := group(g)
	if entry.is_empty():
		return null
	var pages: Array = entry.get("pages", [])
	if pid < 0 or pid >= pages.size():
		return null
	var page_info = pages[pid]
	var page_res: String = String(page_info.get("path", "")) if page_info is Dictionary else String(page_info)
	if page_res.is_empty():
		return null
	var key := "%d|%s|%d|%d|%d|%d" % [g, page_res, x, y, w, h]
	if _regions.has(key):
		return _regions[key]
	var page := page_texture(page_res)
	if page == null:
		return null
	var at := AtlasTexture.new()
	at.atlas = page
	at.region = Rect2(x, y, w, h)
	at.filter_clip = true
	_regions[key] = at
	return at
	## 给 air_effect 的 sprite 挂一个块绘制视图。调用方负责把它设为 sprite 的兄弟节点。

static func attach(spr: Sprite2D) -> Node2D:
	var view := View.new()
	view.name = "FxAtlasView"
	view.setup(spr, func(g: int, pid: int, x: int, y: int, w: int, h: int) -> Texture2D:
		return region(g, pid, x, y, w, h)
	)
	return view
	## 一帧 = 一组 Sprite2D（AtlasTexture 区域）。外面 copy sprite 的完整 transform
	## （position / scale / rotation / 负缩放），里面 content 把降采样坐标放大回原尺寸。

class View extends Node2D:
	var sprite: Sprite2D = null
	var content: Node2D = null
	var provider: Callable
	var active := true

	var _pool: Array = []
	var _key := ""
	var _group := -1
	var _mat: Material = null
	var _anchored_center := false

	func setup(p_sprite: Sprite2D, p_provider: Callable) -> void:
		sprite = p_sprite
		provider = p_provider
		_anchored_center = sprite.centered
		content = Node2D.new()
		content.name = "FxAtlasContent"
		add_child(content)
		texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		set_process(true)

	func _process(_delta: float) -> void:
		sync()

	func sync() -> void:
		if sprite == null or not is_instance_valid(sprite):
			visible = false
			return
			# 整份照抄：air_effect 的 position（含锚点补偿）、sx/sy、负缩放和旋转都在这里。
		transform = sprite.transform
		z_index = sprite.z_index
		z_as_relative = sprite.z_as_relative
		show_behind_parent = sprite.show_behind_parent
		modulate = sprite.modulate
		visible = active
		if sprite.material != _mat:
			_mat = sprite.material
			for s in _pool:
				s.material = _mat
		var own_mod := sprite.self_modulate
		for s in _pool:
			s.self_modulate = own_mod

	func set_active(on: bool) -> void:
		active = on
		visible = on
		## 换帧；返回 false 表示这一帧的页/块不可用，调用方回退原图。

	func set_frame(g: int, fd: Dictionary, n: int = -1) -> bool:
		if fd.is_empty():
			return false
		var fw := float(fd.get("w", 0.0))
		var fh := float(fd.get("h", 0.0))
		if fw <= 0.0 or fh <= 0.0:
			return false
		var key := "%d|%d|%.6f|%.6f|%d|%d" % [g, n, fw, fh, int(fd.get("orig_w", 0)), int(fd.get("orig_h", 0))]
		if key == _key:
			return true
			# 先确认这帧所有页都可用，避免画到一半才回退，留下半帧。
		var chunks: Array = fd.get("chunks", [])
		if chunks.is_empty():
			return false
			# 同页的块排在一起画，减少纹理切换；块之间不重叠，顺序不影响画面。
		chunks = chunks.duplicate()
		chunks.sort_custom(func(a, b): return int(a[0]) < int(b[0]))
		for c in chunks:
			if not (c is Array) or c.size() < 7:
				return false
			var pid := int(c[0])
			if provider.call(g, pid, int(c[1]), int(c[2]), int(c[5]), int(c[6])) == null:
				return false # 页按 manifest 的页数组索引；块宽高是降采样后的像素。
		var orig_w := float(fd.get("orig_w", fw))
		var orig_h := float(fd.get("orig_h", fh))
		content.scale = Vector2(orig_w / fw, orig_h / fh)
		var used := 0
		for c in chunks:
			var s = _child(used)
			used += 1
			var pid := int(c[0])
			s.texture = provider.call(g, pid, int(c[1]), int(c[2]), int(c[5]), int(c[6]))
			s.centered = false
			# 坐标是降采样帧的绝对坐标；content 的缩放负责回到原图尺寸。
			# air_effect 的 sprite 是 centered=false；保留 centered=true 的通用分支。
			var px := float(c[3])
			var py := float(c[4])
			if _anchored_center:
				px -= fw * 0.5
				py -= fh * 0.5
			s.position = Vector2(px, py)
			s.visible = true
			s.material = sprite.material if sprite != null else null
			s.self_modulate = sprite.self_modulate if sprite != null else Color.WHITE
		for i in range(used, _pool.size()):
			_pool[i].visible = false
		_group = g
		_key = key
		visible = active
		return true

	func _child(i: int) -> Sprite2D:
		if i < _pool.size():
			return _pool[i]
		var s := Sprite2D.new()
		s.name = "fx_chunk_%d" % i
		s.centered = false
		s.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		content.add_child(s)
		_pool.append(s)
		return s
