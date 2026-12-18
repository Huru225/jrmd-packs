extends RefCounted
## L2“打包期切块 + 运行时按块绘制”的运行时入口（B 模式）。
## 数据来自 atlas_pack.py 产出的 <角色>/atlas/frame_chunks.json：
## frames["<场景路径>|<节点路径>|<动画>"][帧号] = { w, h, chunks: [[页号,x,y,dx,dy,块宽,块高], ...] }
## 块按 64px 网格切，dx/dy 是块左上角在帧纹理坐标里的位置（可越出原图，负值合法，不靠尺寸推算）；
## 因此整帧中心 (w/2, h/2) 不动，锚点 / 攻击框 / 受击框的坐标系不变。
## 模式由本包 config.json 的 mode 决定：0 原图整帧（默认）/ 1 按块 Sprite / 2 网格 mesh；冒烟可用 TESSERA_MODE 覆盖。
## 不带 class_name：无头运行不刷新全局类缓存会解析不到，调用方一律 preload 后调静态函数。

const MODE_ORIGINAL := 0
const MODE_CHUNKS := 1
const MODE_MESH := 2

const MANIFEST_NAME := "frame_chunks.json"
const CELLMAP_NAME := "cellmap.bin"
const ENTITY_ROOT := "res://content/entities/"
const ChunkMeshApi := preload("res://plugins/tessera/chunk_mesh.gd")

static var _mode := -1
static var _manifests := {}
static var _pages := {}
static var _regions := {}
static var _cellmaps := {}
static var _views := 0
static var _arrays := {}

static func mode() -> int:
	if _mode >= 0:
		return _mode
	var env: String = OS.get_environment("TESSERA_MODE")
	if env == "":
		env = OS.get_environment("JRMD_CHUNK_MODE") # 旧探针沿用
	if env != "":
		_mode = int(env)
	else:
		_mode = int(config().get("mode", MODE_ORIGINAL))
	if _mode != MODE_CHUNKS and _mode != MODE_MESH:
		_mode = MODE_ORIGINAL
	return _mode
	## 本包自己的配置。放在插件目录里，核心 project.godot 不留任何键名。

static var _config := {}

static func config() -> Dictionary:
	if not _config.is_empty():
		return _config
	var text := FileAccess.get_file_as_string("res://plugins/tessera/config.json")
	var parsed = JSON.parse_string(text) if text != "" else null
	_config = parsed if parsed is Dictionary else {}
	return _config

static func manifest(char_dir: String) -> Dictionary:
	if _manifests.has(char_dir):
		return _manifests[char_dir]
	var path: String = ENTITY_ROOT + char_dir + "/atlas/" + MANIFEST_NAME
	var data := {}
	if FileAccess.file_exists(path):
		var parsed = JSON.parse_string(FileAccess.get_file_as_string(path))
		if parsed is Dictionary:
			data = parsed
	_manifests[char_dir] = data
	return data

static func page_texture(res: String) -> Texture2D:
	if _pages.has(res):
		return _pages[res]
	var tex: Texture2D = load(res) if ResourceLoader.exists(res) else null
	if tex == null:
		tex = _load_raw_png(res)
		if tex != null:
			print("[chunk] 图集页未导入，按裸 PNG 读盘: %s (%s)" % [res, str(tex.get_size())])
		else:
			push_warning("[chunk] 图集页读不出来: " + res)
	_pages[res] = tex
	return tex
	## 没过导入的 PNG 直接读盘造纹理。离线验收（探针 / CI）用：项目刚加了图集、编辑器
	## 还没扫进来的那一小段时间里，块绘制不该整片空白。正常游戏里 load 先命中，走不到这。

static func _load_raw_png(res: String) -> Texture2D:
	var path: String = ProjectSettings.globalize_path(res)
	if not FileAccess.file_exists(path):
		return null
	var img := Image.load_from_file(path)
	if img == null:
		return null
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)
	## 把整份图集的页装成一张 Texture2DArray：页号 = layer。shader 只吃一个
	## sampler2DArray，所以页数没有上限（以前是 page0..page7 每页一个采样器）。
	## 页 PNG 导入后是 BC3（1 B/px），get_image 拿到的是压缩数据，直接进数组
	## 不增显存；只有“某页走了裸 PNG 回退”导致格式不一致时才解压成 RGBA8。

static func page_array(page_res: Array) -> Texture2DArray:
	var parts := PackedStringArray()
	for p in page_res:
		parts.append(String(p))
	var key := ",".join(parts)
	if _arrays.has(key):
		return _arrays[key]
	var imgs: Array = []
	for p in page_res:
		var tex := page_texture(String(p))
		if tex == null:
			push_warning("[chunk] 图集页读不出来，跳过数组纹理: " + String(p))
			return null
		var img: Image = tex.get_image()
		if img == null:
			return null
		imgs.append(img)
	var fmt: int = (imgs[0] as Image).get_format()
	var mixed := false
	for img in imgs:
		if (img as Image).get_format() != fmt or (img as Image).get_size() != (imgs[0] as Image).get_size():
			mixed = true
			break
	if mixed:
	# 尺寸/格式不一致 = 有的页还没被编辑器导入（load 拿到的是旧 ctex、新页是裸 PNG）。
	# 一律改成裸 PNG 读盘：同尺寸、同格式，数组才建得起来（此时是 RGBA8，4 B/px，
	# 编辑器导入一次之后就会回到 BC3 的 1 B/px）。
		imgs.clear()
		for p in page_res:
			var path: String = ProjectSettings.globalize_path(String(p))
			if not FileAccess.file_exists(path):
				push_warning("[chunk] 图集页读不出来，跳过数组纹理: " + String(p))
				return null
			var raw := Image.load_from_file(path)
			if raw == null:
				return null
			if raw.has_mipmaps():
				raw.clear_mipmaps()
			imgs.append(raw)
	for img in imgs:
		if (img as Image).has_mipmaps():
			(img as Image).clear_mipmaps() # 数组要求各层 mipmap 一致，图集页不需要
	var arr := Texture2DArray.new()
	if arr.create_from_images(imgs) != OK:
		push_warning("[chunk] Texture2DArray 创建失败（%d 页 %d 格式）" % [imgs.size(), fmt])
		return null
	_arrays[key] = arr
	return arr

static func region_tex(res: String, x: int, y: int, w: int, h: int) -> Texture2D:
	var key: String = "%s|%d|%d|%d|%d" % [res, x, y, w, h]
	if _regions.has(key):
		return _regions[key]
	var at := AtlasTexture.new()
	at.atlas = page_texture(res)
	at.region = Rect2(x, y, w, h)
	# 块与块贴边排列，线性过滤会把邻块颜色吸过来；filter_clip 把采样夹在本区域内。
	at.filter_clip = true
	_regions[key] = at
	return at
	## 在编辑器里（实体预览面板）一律不接管，制作期所见即所得。

static func _skip_context() -> bool:
	return Engine.is_editor_hint()
	## 场景相对路径 + 节点路径 -> {"map": {动画|序号: 帧数据}, "pages": [页路径], "w"/"h": 0}。
	## attach / snapshot / mirror 三处共用同一套查表逻辑。

static func _lookup(scene: String, node_path: String) -> Dictionary:
	if not scene.begins_with(ENTITY_ROOT):
		return {}
	var tail: String = scene.substr(ENTITY_ROOT.length())
	var sep: int = tail.find("/")
	if sep <= 0:
		return {}
	var char_dir: String = tail.substr(0, sep)
	var rel: String = tail.substr(sep + 1)
	var data: Dictionary = manifest(char_dir)
	var all_frames: Dictionary = data.get("frames", {})
	var prefix: String = rel + "|" + node_path + "|"
	var map := {}
	for key in all_frames.keys():
		var kstr: String = String(key)
		if kstr.begins_with(prefix):
			var anim_name: String = kstr.substr(prefix.length())
			var arr: Array = all_frames[key]
			for i in range(arr.size()):
				map["%s|%d" % [anim_name, i]] = arr[i]
	if map.is_empty():
		return {}
	return {"map": map, "pages": data.get("pages", []), "char": char_dir, "node": node_path,
			"cellmap": data.get("cellmap", {}), "grid": data.get("grid", 64)}
			## 单元格表贴图（每角色一张，RGBAF 裸字节直接用 Image 造，不走 PNG 导入）：
			## 207,027 格 x 2 texel x 16B ~ 6.6MB 显存，换来片元里 O(1) 的“帧坐标 -> 图集矩形”。

static func cellmap_texture(char_dir: String) -> Texture2D:
	if _cellmaps.has(char_dir):
		return _cellmaps[char_dir]
	var data: Dictionary = manifest(char_dir)
	var info = data.get("cellmap", {})
	var tex: Texture2D = null
	if info is Dictionary and info.has("bin"):
		var path: String = String(info["bin"])
		var w := int(info.get("w", 0))
		var h := int(info.get("h", 0))
		if FileAccess.file_exists(path) and w > 0 and h > 0:
			var bytes := FileAccess.get_file_as_bytes(path)
			if bytes.size() >= w * h * 16:
				var img := Image.create_from_data(w, h, false, Image.FORMAT_RGBAF, bytes)
				tex = ImageTexture.create_from_image(img)
	_cellmaps[char_dir] = tex
	return tex
	## 一帧的块摆到哪里：块左上角（帧纹理坐标）-> 相对帧中心的本地坐标。

static func place_chunk(s: Sprite2D, c: Array, fw: float, fh: float) -> void:
	s.centered = false
	s.position = Vector2(float(c[3]) - fw * 0.5, float(c[4]) - fh * 0.5)
	## 按“当前动画 + 当前帧”生成一棵静态副本节点（无父，帧中心在原点）。
	##
	## 残影 / 白闪这类“一次性拷贝一整帧”的特效用它：拿到的是当前帧的块，不是整帧贴图。
	## 非块模式、没有清单、或该节点未被接管时返回 null，调用方照旧走整帧贴图。

static func snapshot(spr: AnimatedSprite2D) -> Node2D:
	if mode() == MODE_ORIGINAL or _skip_context():
		return null
	if spr == null or not is_instance_valid(spr) or spr.owner == null:
		return null
	var root: Node = spr.owner
	var found := _lookup(String(root.scene_file_path), String(root.get_path_to(spr)))
	if found.is_empty():
		return null
	var fd = found["map"].get("%s|%d" % [spr.animation, spr.frame])
	if not (fd is Dictionary):
		return null
	var holder := Node2D.new()
	holder.name = "ChunkSnapshot"
	var fw: float = float(fd.get("w", 0.0))
	var fh: float = float(fd.get("h", 0.0))
	var pages: Array = found["pages"]
	for c in fd.get("chunks", []):
		var s := Sprite2D.new()
		place_chunk(s, c, fw, fh)
		var pid: int = int(c[0])
		var res: String = String(pages[pid]) if pid >= 0 and pid < pages.size() else ""
		s.texture = region_tex(res, int(c[1]), int(c[2]), int(c[5]), int(c[6]))
		holder.add_child(s)
	holder.set_meta("frame_w", fw)
	holder.set_meta("frame_h", fh)
	return holder
	## 给“需要整帧纹理”的特效（水面倒影：它的 shader 要跨块做纵向模糊/波纹采样）造一张
	## 离屏整帧图。直接把块贴图喂那个 shader 会在块边界上出现接缝与错位，所以先合成。
	## 非块模式 / 没清单返回 null，调用方照旧用整帧贴图。

static func frame_canvas(spr: AnimatedSprite2D) -> Node:
	if mode() == MODE_ORIGINAL or _skip_context():
		return null
	if spr == null or not is_instance_valid(spr) or spr.owner == null:
		return null
	var root: Node = spr.owner
	var found := _lookup(String(root.scene_file_path), String(root.get_path_to(spr)))
	if found.is_empty():
		return null
	var c := FrameCanvas.new()
	# 页贴图在这里先解析成资源列表传进去：内嵌类调不到本脚本的静态函数
	var ptex: Array = []
	for p in found["pages"]:
		ptex.append(page_texture(String(p)))
	c.setup(spr, found["map"], ptex)
	return c
	## 离屏画布：内部一个 SubViewport，尺寸取该节点所有帧的最大尺寸（一次分配，不随换帧重分配），
	## 当前帧居中摆进去。texture 给倒影当贴图，region 给出当前帧在画布里的矩形。

class FrameCanvas extends Node:
## 离屏画布 v2：里面放的是本体那张 mesh，不是一池块精灵。
## v1 逐块画 Sprite2D 再合成，块过滤/接缝/池子复用和本体 mesh 的采样口径对不上，
## 倒影会“错误化”；v2 让倒影画同一份 mesh、走同一张单元格表，像素天然一致。
	var vp: SubViewport
	var holder: Node2D
	var mi: MeshInstance2D
	var sprite: AnimatedSprite2D
	var frames: Dictionary = {}
	var pages: Array = []
	var _key := ""
	var _fw := 0.0
	var _fh := 0.0
	var _own_mat: ShaderMaterial = null
	var _mat_mesh: Node = null
	var _always := false
	var _last_tick := -1

	func setup(p_sprite: AnimatedSprite2D, p_map: Dictionary, p_pages: Array) -> void:
		name = "ChunkFrameCanvas"
		sprite = p_sprite
		frames = p_map
		pages = p_pages
		var mw := 4
		var mh := 4
		for k in frames.keys():
			var fd = frames[k]
			if fd is Dictionary:
				mw = maxi(mw, int(fd.get("w", 0)))
				mh = maxi(mh, int(fd.get("h", 0)))
				# 视口只能建一个：尺寸取所有帧的最大尺寸。
				# 这段缩进只要落进 for 里就出问题：每帧建一个 SubViewport，水门 303 帧就是
				# 303 个离屏视口 x 每个实体，显存/提交直接爆掉；而且尺寸还是循环到一半的
				# 局部最大值。图集模式“更卡、倒影出错”的根就在这。
		vp = SubViewport.new()
		vp.name = "ChunkFrameViewport"
		vp.transparent_bg = true
		vp.disable_3d = true
		vp.render_target_update_mode = SubViewport.UPDATE_ONCE
		vp.size = Vector2i(mw, mh)
		add_child(vp)
		holder = Node2D.new()
		holder.name = "Frame"
		vp.add_child(holder)
		mi = MeshInstance2D.new()
		mi.name = "FrameMesh"
		holder.add_child(mi)
		## 组一份“和本体同一条模块链”的画布材质；画布里直接采单元格表。

	func _ensure_material() -> void:
		var p := sprite.get_parent()
		var mv: Node = null
		if p != null:
			for c in p.get_children():
				if c.has_meta("chunk_mesh"):
					mv = c
					break
		if mv == null:
			_own_mat = null
			_mat_mesh = null
			_material_reset()
			return
		if mv == _mat_mesh and _own_mat != null:
			return
		_mat_mesh = mv
		var idm: Array = []
		var prm: Dictionary = {}
		if mv.identity_modules != null:
			idm = mv.identity_modules
		if mv.params != null:
			prm = mv.params
		var tree := Engine.get_main_loop() as SceneTree
		var composer = tree.root.get_node_or_null("ShaderComposer") if tree != null else null
		var sh: Shader = null
		if composer != null:
			sh = composer.shader_for_entity("canvas_item",
				"res://plugins/tessera/shader/chunk_canvas.gdshader", idm, [], true, "frame_uv")
		if sh == null:
			sh = load("res://plugins/tessera/shader/chunk_canvas.gdshader") as Shader
		if sh == null:
			return
		var mat := ShaderMaterial.new()
		mat.shader = sh
		if mv.cellmap != null:
			mat.set_shader_parameter("cellmap", mv.cellmap)
		var cinfo: Dictionary = mv.cellmap_info if mv.cellmap_info != null else {}
		mat.set_shader_parameter("cellmap_size", Vector2(float(cinfo.get("w", 1)), float(cinfo.get("h", 1))))
		mat.set_shader_parameter("cell_grid", float(cinfo.get("grid", 64)))
		if mv.page_array != null:
			mat.set_shader_parameter("pages", mv.page_array)
		var psz := Vector2(2048, 2048)
		if mv.page_array != null:
			psz = Vector2(float(mv.page_array.get_width()), float(mv.page_array.get_height()))
		mat.set_shader_parameter("page_size", psz)
		for k in prm.keys():
			mat.set_shader_parameter(k, prm[k])
			## 描边要 4 tap：倒影不做，留本体
		mat.set_shader_parameter("flowmap_rim", 0.0)
		mat.set_shader_parameter("flowmap_dark", 0.0)
		mat.set_shader_parameter("flowmap_space", 1.0)
		_own_mat = mat
		mi.material = mat
		## 模块里有 TIME（细节贴图在滚）-> 每帧重绘；纯采样则只在换帧/移动时重绘
		_always = not idm.is_empty()
		vp.render_target_update_mode = (SubViewport.UPDATE_ALWAYS if _always else SubViewport.UPDATE_ONCE)

	func _material_reset() -> void:
		var fallback: Material = sprite.material
		if mi.material != fallback:
			mi.material = fallback

	func texture() -> Texture2D:
		return vp.get_texture() if vp != null else null

	func region() -> Rect2:
		return Rect2((float(vp.size.x) - _fw) * 0.5, (float(vp.size.y) - _fh) * 0.5, _fw, _fh)
		## 跟上当前帧。world_off 每帧都要更新（本体在动），换帧才换 mesh。

	func sync() -> bool:
		if sprite == null or not is_instance_valid(sprite):
			return false
		_ensure_material()
		if _mat_mesh == null or _own_mat == null:
			return false
		if _mat_mesh.mesh == null:
			return false
		var key: String = "%s|%d" % [sprite.animation, sprite.frame]
		if key != _key:
			var fd = frames.get(key)
			if not (fd is Dictionary):
				return false
			_key = key
			_fw = float(fd.get("w", 0.0))
			_fh = float(fd.get("h", 0.0))
			holder.position = Vector2((float(vp.size.x) - _fw) * 0.5, (float(vp.size.y) - _fh) * 0.5)
			mi.position = Vector2(_fw * 0.5, _fh * 0.5)
			mi.mesh = _mat_mesh.mesh
			_own_mat.set_shader_parameter("canvas_size", Vector2(_fw, _fh))
			_own_mat.set_shader_parameter("content_origin", Vector2(float(fd.get("ox", 0.0)), float(fd.get("oy", 0.0))))
			_own_mat.set_shader_parameter("grid_cols", float(fd.get("grid_cols", 1)))
			_own_mat.set_shader_parameter("grid_rows", float(fd.get("grid_rows", 1)))
			_own_mat.set_shader_parameter("cellmap_offset", float(fd.get("cellmap_offset", 0)))
			## 世界原点：mesh 画布左上角 -> 世界像素（倒影纹理也钉在关卡里）
		_own_mat.set_shader_parameter("vp_size", Vector2(vp.size))
		var world_tl: Vector2 = (_mat_mesh as Node2D).global_transform * Vector2(-_fw * 0.5, -_fh * 0.5)
		_own_mat.set_shader_parameter("world_off", world_tl - holder.position)
		# UPDATE_ONCE 渲染一帧后引擎会切回 UPDATE_DISABLE，必须每次重挂；
		# 否则只有第一帧会画，之后换帧/移动都不更新（倒影停在首帧）。
		# 同一物理 tick 内只重绘一次：物理末尾 _sync_one 一次、绘制前又补一次，
		# 两次都重绘等于把离屏画布的成本翻倍。
		var tick := Engine.get_physics_frames()
		if _always or tick != _last_tick:
			_last_tick = tick
			vp.render_target_update_mode = (SubViewport.UPDATE_ALWAYS if _always else SubViewport.UPDATE_ONCE)
		return true
		## 给一个 AnimatedSprite2D 接管绘制；返回挂上的视图节点（未接管时为 null）。
		## owner_root 是场景根（实体根 / 特效根），用来算节点路径。

static func attach(owner_root: Node, spr: AnimatedSprite2D) -> Node:
	if mode() == MODE_ORIGINAL or _skip_context():
		return null
	if spr == null or not is_instance_valid(spr) or spr.get_parent() == null:
		return null
	var root: Node = spr.owner if spr.owner != null else owner_root
	if root == null or not is_instance_valid(root):
		return null
	var scene: String = String(root.scene_file_path)
	var node_path: String = String(root.get_path_to(spr))
	var found := _lookup(scene, node_path)
	if found.is_empty():
		return null
	var char_dir: String = String(found.get("char", ""))
	var map: Dictionary = found["map"]
	var page_res: Array = found["pages"]
	var view: Node = null
	if mode() == MODE_MESH:
		view = _attach_mesh(spr, map, page_res, char_dir)
		if view == null:
			return null
	else:
		var provider := func(pid: int, x: int, y: int, w: int, h: int) -> Texture2D:
			var res: String = String(page_res[pid]) if pid >= 0 and pid < page_res.size() else ""
			return region_tex(res, x, y, w, h)
		view = View.new()
		view.name = "ChunkView"
		view.setup(spr, map, page_res, provider)
		# 标记：整帧拷贝时（EntityBase.capture_frame_node）要靠它认出“这块是按块画的”
		view.set_meta("chunk_view", true)
		spr.get_parent().add_child(view)
		if view.get_index() > spr.get_index():
			spr.get_parent().move_child(view, spr.get_index() + 1)
		view.z_index = spr.z_index
		view.z_as_relative = spr.z_as_relative
		view.texture_filter = spr.texture_filter
	spr.visible = false
	_views += 1
	if OS.get_environment("JRMD_CHUNK_LOG") != "":
		print("[chunk] %s | %s | 帧 %d 页 %d mesh=%s" % [char_dir, node_path, map.size(),
				page_res.size(), str(mode() == MODE_MESH)])
	return view
	## M1：一帧一张 MeshInstance2D。兄弟位摆放，逐帧照抄精灵 transform（和 View 一致）。

static func _attach_mesh(spr: AnimatedSprite2D, map: Dictionary, page_res: Array, char_dir: String) -> Node:
	var cm := cellmap_texture(char_dir)
	if cm == null:
		push_warning("[chunk] %s 有图集清单但单元格表 cellmap.bin 缺失/损坏，回退整帧" % char_dir)
		return null
	var arr := page_array(page_res)
	if arr == null:
		push_warning("[chunk] %s 的图集页装不进数组纹理，回退整帧" % char_dir)
		return null
	var info: Dictionary = manifest(char_dir).get("cellmap", {})
	var mv = ChunkMeshApi.new()
	mv.setup(spr, map, page_res, arr, cm, {
		"w": int(info.get("w", 1)), "h": int(info.get("h", 1)),
		"grid": int(manifest(char_dir).get("grid", 64)),
	})
	mv.z_index = spr.z_index
	mv.z_as_relative = spr.z_as_relative
	mv.show_behind_parent = spr.show_behind_parent
	mv.texture_filter = spr.texture_filter
	spr.get_parent().add_child(mv)
	if mv.get_index() > spr.get_index():
		spr.get_parent().move_child(mv, spr.get_index() + 1)
	return mv
	## 递归给子树里所有 AnimatedSprite2D 接管（特效树用：一个特效场景可能挂多个精灵）。

static func attach_tree(owner_root: Node) -> int:
	if mode() == MODE_ORIGINAL or _skip_context():
		return 0
	var n := 0
	var stack: Array = [owner_root]
	while not stack.is_empty():
		var node: Node = stack.pop_back()
		if node is AnimatedSprite2D:
			if attach(owner_root, node) != null:
				n += 1
		for child in node.get_children():
			stack.append(child)
	return n
	## 一帧 = 一组 Sprite2D（AtlasTexture 区域）。挂在被接管精灵的兄弟位，
	## 每帧同步它的 transform / self_modulate / 材质，再按 manifest 摆块。
	## 块之间不重叠、无层级，绘制顺序无关（不排序）；逻辑层一概不参与，这里只画。

class View extends Node2D:
	var sprite: AnimatedSprite2D = null
	var frames: Dictionary = {}
	var pages: Array = []
	var provider: Callable
	var mirror := false

	var _pool: Array = []
	var _key := ""
	var _material: Material = null

	func setup(p_sprite: AnimatedSprite2D, p_frames: Dictionary, p_pages: Array,
			p_provider: Callable, p_mirror := false) -> void:
		sprite = p_sprite
		frames = p_frames
		pages = p_pages
		provider = p_provider
		mirror = p_mirror

	func _process(_delta: float) -> void:
		sync()

	func sync() -> void:
		if sprite == null or not is_instance_valid(sprite):
			visible = false
			return
			# transform 整份照抄（含 facing 的负缩放、anim_scale、旋转）；镜像时把 y 轴翻过来
		var t: Transform2D = sprite.transform
		if mirror:
			t.y = -t.y
		transform = t
		if _material != sprite.material:
			_material = sprite.material
			for s in _pool:
				s.material = _material
				# 受击闪白走的是 sprite.self_modulate，块绘制要跟着一起变
		self_modulate = sprite.self_modulate
		var key: String = "%s|%d" % [sprite.animation, sprite.frame]
		if key == _key:
			return
		_key = key
		var frame_data = frames.get(key)
		var used := 0
		if frame_data is Dictionary:
			var fw: float = float(frame_data.get("w", 0))
			var fh: float = float(frame_data.get("h", 0))
			# 按页号排序再摆：块之间不重叠、无层级，谁先画结果都一样，但同一页的块
			# 连在一起画才能被 2D 批处理合批——一帧的块本来会散落在多张页上，
			# 不排序就是“一块一次纹理切换”。
			var chunks: Array = frame_data.get("chunks", []).duplicate()
			chunks.sort_custom(func(a, b): return int(a[0]) < int(b[0]))
			for c in chunks:
				var s = _child(used)
				used += 1
				# 块 = [page, x, y, dx, dy, 块宽, 块高]（7 项）
				s.texture = provider.call(int(c[0]), int(c[1]), int(c[2]), int(c[5]), int(c[6]))
				# 块左上角（帧纹理坐标）-> 相对帧中心的本地坐标；帧中心不动，锚点/判定框不受影响
				s.position = Vector2(float(c[3]) - fw * 0.5, float(c[4]) - fh * 0.5)
				s.visible = true
		for i in range(used, _pool.size()):
			_pool[i].visible = false

	func _child(i: int):
		while _pool.size() <= i:
			var s := Sprite2D.new()
			s.name = "chunk_%d" % _pool.size()
			s.centered = false
			s.material = _material
			add_child(s)
			_pool.append(s)
		return _pool[i]
		## 把“此刻画出来的这一帧”拷成一份不再跟随动画的静态副本。
		## 坐标系与 View 自己一致（父节点空间）；材质 / self_modulate 一并带过去。
		## 残影、白闪这类一次性拷贝用它，不用再自己拼块。

	func snapshot() -> Node2D:
		var out := Node2D.new()
		out.name = "ChunkSnapshot"
		out.transform = transform
		out.self_modulate = self_modulate
		out.z_index = z_index
		out.z_as_relative = z_as_relative
		for s in _pool:
			if not s.visible or s.texture == null:
				continue
			var cp := Sprite2D.new()
			cp.texture = s.texture
			cp.centered = false
			cp.position = s.position
			cp.flip_h = s.flip_h
			cp.flip_v = s.flip_v
			cp.modulate = s.modulate
			cp.self_modulate = s.self_modulate
			cp.material = s.material
			out.add_child(cp)
		return out
