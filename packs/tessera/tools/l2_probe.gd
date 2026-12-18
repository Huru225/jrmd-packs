extends Node2D

## L2 验收探针（离线取像，不依赖 Godot 导入）。
## 默认「清单直搭」：读 <角色>/atlas/frame_chunks.json + cellmap.bin + 图集页 PNG（未导入就 Image.load_from_file），
## 按节点路径搭出同样的精灵 + ChunkMesh 逐帧截像素落盘，编辑器还没扫进新 PNG 也能验 M1~M4 的画面。
## 这不是游戏内渲染路径，只是验收脚手架；KIHAN_PROBE_SCENE=1 才改用真场景 entity.tscn 验接线（要求资源已导入）。
## 环境变量：KIHAN_PROBE_CHAR / _ANIM / _FRAMES / _OUT / _ALPHA（组 alpha）/ _MODULES；JRMD_CHUNK_MODE（mesh 模式）。
## 用 SubViewport 取像：根窗口 get_texture().get_image() 在本机回读到全黑后备缓冲
## （frame_post_draw、force_draw 都试过），SubViewport 的渲染目标能稳定回读。

const ATLAS = preload("res://plugins/tessera/chunk_atlas.gd")
const CHUNK_MESH = preload("res://plugins/tessera/chunk_mesh.gd")
const MODULE_LIB = preload("res://shader/module_library.gd")
const VG_SHADER = preload("res://shader/visual_group.gdshader")

const SIZE := Vector2i(480, 640)

var _vp: SubViewport = null
var _group: Node = null
var _sprites: Array = []
var _anim := "idle"
var _frames_n := 6
var _out_dir := ""
var _shot := 0


func _ready() -> void:
	var char_name: String = OS.get_environment("KIHAN_PROBE_CHAR")
	if char_name == "":
		char_name = "鸣人"
	_anim = OS.get_environment("KIHAN_PROBE_ANIM")
	if _anim == "":
		_anim = "idle"
	var n: String = OS.get_environment("KIHAN_PROBE_FRAMES")
	if n != "":
		_frames_n = int(n)
	_out_dir = OS.get_environment("KIHAN_PROBE_OUT")
	if _out_dir == "":
		_out_dir = "user://l2_shots"
	# 相对路径一律落到 user://：早期直接把截图/glsl 导到项目根，编辑器会把
	# _mesh_shader.glsl 当着色器资源去导入，弹「GLSL 导入出错」——别再污染工程。
	if not _out_dir.begins_with("user://") and not _out_dir.is_absolute_path():
		_out_dir = "user://" + _out_dir
	DirAccess.make_dir_recursive_absolute(_out_dir)

	var composer = get_node_or_null("/root/ShaderComposer")
	if composer != null:
		MODULE_LIB.ensure(composer)

	_vp = SubViewport.new()
	_vp.size = SIZE
	# 视口要透明：CanvasGroup 的离屏缓冲会跟着视口清屏色走，视口不透明时组缓冲被清成
	# 不透明白，整组就变成一块白板（踩过）。底色改用一块铺满的 ColorRect 垫。
	# KIHAN_PROBE_OPAQUE=1：改成不透明视口（模拟游戏里根视口的实际条件）——
	# 组 alpha 的验收必须在这个模式下量，否则量到的是探针的透明底伪影。
	var opaque_vp: bool = OS.get_environment("KIHAN_PROBE_OPAQUE") == "1"
	_vp.transparent_bg = not opaque_vp
	_vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_vp.msaa_2d = Viewport.MSAA_DISABLED       # 像素统计不能被抗锯齿糊掉
	add_child(_vp)
	var bg := ColorRect.new()
	bg.color = Color(0.06, 0.07, 0.09, 1.0)
	bg.size = Vector2(SIZE)
	_vp.add_child(bg)
	RenderingServer.set_default_clear_color(Color(0.06, 0.07, 0.09, 1.0))

	var alpha := OS.get_environment("KIHAN_PROBE_ALPHA")
	var mods: Array = []
	var mtext: String = OS.get_environment("KIHAN_PROBE_MODULES")
	if mtext != "":
		for m in mtext.split(","):
			mods.append(m.strip_edges())
	print("[l2_probe] 角色=%s 动画=%s 行为=%s 模块=%s alpha=%s" % [char_name, _anim,
		"真场景" if OS.get_environment("KIHAN_PROBE_SCENE") == "1" else "清单直搭", str(mods),
		alpha if alpha != "" else "-"])

	if OS.get_environment("KIHAN_PROBE_SCENE") == "1":
		await _build_scene(char_name, alpha)
	else:
		_build_from_manifest(char_name, alpha, mods)

	if _sprites.is_empty():
		push_error("[l2_probe] 没有可画的精灵，检查清单/场景")
		get_tree().quit(1)
		return
	print("[l2_probe] 精灵 %d 个" % _sprites.size())
	await _shoot_loop()


## 清单直搭：一个节点一张 ChunkMesh，坐标用 layers.json 里记的（没有就居中）
func _build_from_manifest(char_name: String, alpha: String, mods: Array) -> void:
	var base := "res://content/entities/%s/" % char_name
	var man: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(base + "atlas/frame_chunks.json"))
	if man.is_empty():
		push_error("[l2_probe] 清单读不出来: " + base + "atlas/frame_chunks.json")
		get_tree().quit(1)
		return
	var pages: Array = man.get("pages", [])
	var info: Dictionary = man.get("cellmap", {})
	var grid: int = int(man.get("grid", 64))
	var cm: Texture2D = ATLAS.cellmap_texture(char_name)

	var use_group: bool = OS.get_environment("KIHAN_PROBE_NOGROUP") == ""
	if use_group:
		_group = CanvasGroup.new()
	else:
		_group = Node2D.new()
	_group.name = "VisualGroup"
	_vp.add_child(_group)
	_apply_group_material(alpha)
	var at := OS.get_environment("KIHAN_PROBE_AT")
	var gx := SIZE.x * 0.5
	var gy := 300.0
	if at != "":
		var xy := at.split(",")
		gx = float(xy[0])
		gy = float(xy[1])
	_group.position = Vector2(gx, gy)

	# 节点路径 → {动画: 帧数}
	var by_node: Dictionary = {}
	for key in man.get("frames", {}).keys():
		var parts: PackedStringArray = String(key).split("|")
		if parts.size() != 3 or parts[0] != "entity.tscn":
			continue
		var np: String = parts[1]
		var anim: String = parts[2]
		var cnt: int = (man["frames"][key] as Array).size()
		if not by_node.has(np):
			by_node[np] = {}
		by_node[np][anim] = cnt

	var pos_map := _layer_positions(base)
	var white := ImageTexture.create_from_image(_white_image())
	for np in by_node.keys():
		var node_name: String = String(np).get_file()
		var spr := AnimatedSprite2D.new()
		spr.name = node_name
		spr.sprite_frames = _stub_frames(by_node[np], white)
		if spr.sprite_frames.has_animation(_anim):
			spr.animation = _anim
		spr.frame = 0
		spr.position = pos_map.get(node_name, Vector2.ZERO)
		_group.add_child(spr)
		_sprites.append(spr)

		var map := {}
		var prefix := "entity.tscn|" + String(np) + "|"
		for key in man.get("frames", {}).keys():
			var kstr := String(key)
			if not kstr.begins_with(prefix):
				continue
			var an := kstr.substr(prefix.length())
			var arr: Array = man["frames"][key]
			for i in range(arr.size()):
				map["%s|%d" % [an, i]] = arr[i]

		var mv = CHUNK_MESH.new()
		var fd0: Dictionary = map.get("%s|0" % _anim, {})
		var fr_w := float(fd0.get("w", 1.0))
		var fr_h := float(fd0.get("h", 1.0))
		_group.add_child(mv)
		mv.setup(spr, map, pages, ATLAS.page_array(pages), cm,
				{"w": int(info.get("w", 1)), "h": int(info.get("h", 1)), "grid": grid})
		mv.configure_modules(mods, [], _module_params(char_name, mods))
		if OS.get_environment("KIHAN_PROBE_FLAT") != "":
			var flat := ShaderMaterial.new()
			var which: String = OS.get_environment("KIHAN_PROBE_FLAT")
			if which == "uv":
				flat.shader = load("res://tools/l2_uv.gdshader")
				flat.set_shader_parameter("canvas_size", Vector2(float(fr_w), float(fr_h)))
				flat.set_shader_parameter("frame_origin", Vector2(fr_w * 0.5, fr_h * 0.5))
			elif which == "vert":
				flat.shader = load("res://tools/l2_vert.gdshader")
			elif which == "hard":
				flat.shader = load("res://tools/l2_cm_hard.gdshader")
				flat.set_shader_parameter("cellmap", cm)
				flat.set_shader_parameter("cellmap_size", Vector2(float(info.get("w", 1)), float(info.get("h", 1))))
			elif which == "cm":
				flat.shader = load("res://tools/l2_cm.gdshader")
				flat.set_shader_parameter("cellmap", cm)
				flat.set_shader_parameter("cellmap_size", Vector2(float(info.get("w", 1)), float(info.get("h", 1))))
				flat.set_shader_parameter("canvas_size", Vector2(float(fr_w), float(fr_h)))
				flat.set_shader_parameter("frame_origin", Vector2(fr_w * 0.5, fr_h * 0.5))
				flat.set_shader_parameter("content_origin", Vector2(float(fd0.get("ox", 0)), float(fd0.get("oy", 0))))
				flat.set_shader_parameter("grid_cols", float(fd0.get("grid_cols", 1)))
				flat.set_shader_parameter("grid_rows", float(fd0.get("grid_rows", 1)))
				flat.set_shader_parameter("cellmap_offset", float(fd0.get("cellmap_offset", 0)))
			else:
				flat.shader = load("res://tools/l2_flat.gdshader")
			mv.material = flat
			var img_dbg := Image.create_from_data(int(info.get("w", 1)), int(info.get("h", 1)), false,
				Image.FORMAT_RGBAF, FileAccess.get_file_as_bytes(String(info.get("bin", ""))))
			if img_dbg != null:
				img_dbg.save_png("%s/_cellmap_back.png" % _out_dir)
				print("[l2_probe] cellmap 回读前 3 像素 %s %s %s" % [
					str(img_dbg.get_pixel(0, 0)), str(img_dbg.get_pixel(1, 0)), str(img_dbg.get_pixel(2, 0))])
			print("[l2_probe] 诊断 %s：canvas=%s origin=%s content=%s grid=%s/%s off=%s cm=%s 贴图尺寸=%s" % [
				which, str(flat.get_shader_parameter("canvas_size")), str(flat.get_shader_parameter("frame_origin")),
				str(flat.get_shader_parameter("content_origin")), str(flat.get_shader_parameter("grid_cols")),
				str(flat.get_shader_parameter("grid_rows")), str(flat.get_shader_parameter("cellmap_offset")),
				str(flat.get_shader_parameter("cellmap_size")),
				str((flat.get_shader_parameter("cellmap") as Texture2D).get_size() if
					flat.get_shader_parameter("cellmap") != null else "null")])
		if OS.get_environment("KIHAN_PROBE_DUMP_SHADER") != "":
			var sh: Shader = (mv.material as ShaderMaterial).shader
			var f := FileAccess.open("%s/_mesh_shader.glsl" % _out_dir, FileAccess.WRITE)
			if f != null and sh != null:
				f.store_string(sh.code)
				f.close()
			print("[l2_probe] shader 源码已落盘（%d 字节）" % (sh.code.length() if sh else -1))
		print("[l2_probe] %s：帧 %d｜页数组=%s｜cellmap=%s｜网格 %dx%d" % [node_name, map.size(),
			str(mv.material.get_shader_parameter("pages")),
			str(mv.material.get_shader_parameter("cellmap")),
			int(info.get("w", 1)), int(info.get("h", 1))])
		if OS.get_environment("KIHAN_PROBE_DIAG") != "":
			mv.sync()
			var m: ShaderMaterial = mv.material
			print("[diag] canvas=%s origin=%s content=%s grid=%s/%s off=%s page_size=%s cm_size=%s" % [
				str(m.get_shader_parameter("canvas_size")), str(m.get_shader_parameter("frame_origin")),
				str(m.get_shader_parameter("content_origin")), str(m.get_shader_parameter("grid_cols")),
				str(m.get_shader_parameter("grid_rows")), str(m.get_shader_parameter("cellmap_offset")),
				str(m.get_shader_parameter("page_size")), str(m.get_shader_parameter("cellmap_size"))])
			print("[diag] 首帧首块 %s" % str((map["%s|0" % _anim] as Dictionary)["chunks"][0]))


func _build_scene(char_name: String, alpha: String) -> void:
	var path := "res://content/entities/%s/entity.tscn" % char_name
	if not ResourceLoader.exists(path):
		push_error("[l2_probe] 没有实体场景: " + path)
		get_tree().quit(1)
		return
	var ent = load(path).instantiate()
	_vp.add_child(ent)
	var stub = load("res://plugins/tessera/tools/l2_probe_arena.gd").new()
	stub.name = "ArenaStub"
	_vp.add_child(stub)
	ent.set("arena", stub)
	ent.position = Vector2(SIZE.x * 0.5, SIZE.y * 0.82)
	await get_tree().process_frame
	_group = ent.get_node_or_null("Visuals/VisualGroup")
	_apply_group_material(alpha)
	var spr: AnimatedSprite2D = ent.get_anim_sprite() if ent.has_method("get_anim_sprite") else null
	if spr != null and spr.sprite_frames != null and spr.sprite_frames.has_animation(_anim):
		spr.play(_anim)
	_collect_sprites(ent)
	print("[l2_probe] 场景内相框：%d" % _sprites.size())


func _collect_sprites(root: Node) -> void:
	if root is AnimatedSprite2D and not root.is_queued_for_deletion():
		_sprites.append(root)
	for c in root.get_children():
		_collect_sprites(c)


func _apply_group_material(alpha: String) -> void:
	if _group == null:
		return
	var mat := ShaderMaterial.new()
	mat.shader = VG_SHADER
	if alpha != "":
		mat.set_shader_parameter("base_alpha", float(alpha))
	_group.material = mat


func _module_params(char_name: String, mods: Array) -> Dictionary:
	var p := {}
	for m in mods:
		if m == "flowmap":
			p["flowmap_on"] = 1.0
			p["flowmap_speed"] = float(OS.get_environment("KIHAN_FLOW_SPEED") if
				OS.get_environment("KIHAN_FLOW_SPEED") != "" else "0.06")
			p["flowmap_time_speed"] = float(OS.get_environment("KIHAN_FLOW_TIME") if
				OS.get_environment("KIHAN_FLOW_TIME") != "" else "3.0")
			p["flowmap_pow"] = 1.0
			p["flowmap_mask_int"] = 1.0
			p["flowmap_mask_fea"] = 1.0
			p["flowmap_dist"] = Vector2.ZERO
			p["flowmap_dist_h"] = 0.0
			# 相位偏移：CONTROL 探针的定时点在 TIME 上不可控，用这个把相位钉死，
			# 才能在同一帧画面上按相位梯度逐张对照（不让 TIME 随机漂）。
			p["flowmap_phase_off"] = float(OS.get_environment("KIHAN_FLOW_PHASE") if
				OS.get_environment("KIHAN_FLOW_PHASE") != "" else "0.0")
			var fm_env := OS.get_environment("KIHAN_FLOW_TEX")
			var fm := fm_env if fm_env != "" else "res://content/entities/%s/flowmap.png" % char_name
			if FileAccess.file_exists(ProjectSettings.globalize_path(fm)):
				p["flowmap_tex"] = ATLAS.page_texture(fm)
			# 原版 _DetailTex（noise_han_003）：有就开，没有回退程序化 fbm
			var dn := "res://content/entities/%s/detail_noise.png" % char_name
			if FileAccess.file_exists(ProjectSettings.globalize_path(dn)):
				p["flowmap_detail_on"] = 1.0
				p["flowmap_detail_tex"] = ATLAS.page_texture(dn)
		elif m == "inglow":
			p["inglow_on"] = 1.0
			p["inglow_strength"] = 0.85
			p["inglow_radius"] = 0.014
			p["inglow_edge"] = 0.95
			p["inglow_color"] = Color(1.0, 0.86, 0.62, 1.0)
	return p


func _white_image() -> Image:
	var img := Image.create(1, 1, false, Image.FORMAT_RGBA8)
	img.fill(Color(1, 1, 1, 1))
	return img


func _stub_frames(counts: Dictionary, tex: Texture2D) -> SpriteFrames:
	var sf := SpriteFrames.new()
	sf.remove_animation("default")
	for anim in counts.keys():
		sf.add_animation(String(anim))
		sf.set_animation_speed(String(anim), 30.0)
		sf.set_animation_loop(String(anim), true)
		for i in range(int(counts[anim])):
			sf.add_frame(String(anim), tex, 1.0)
	return sf


## layers.json：{键: {node, kind, position, size}} → {节点名: 位置}
func _layer_positions(base: String) -> Dictionary:
	var out := {}
	var f: String = base + "layers.json"
	if not FileAccess.file_exists(ProjectSettings.globalize_path(f)):
		return out
	var data = JSON.parse_string(FileAccess.get_file_as_string(f))
	if not (data is Dictionary):
		return out
	for key in data.keys():
		var rec: Dictionary = data[key]
		var kind: String = String(rec.get("kind", ""))
		var node_name := "AnimatedSprite2D"
		if kind != "body_A":
			var buf := ""
			for part in kind.split("_"):
				buf += String(part).substr(0, 1).to_upper() + String(part).substr(1)
			node_name = "Layer" + buf
		var pos = rec.get("position", [0.0, 0.0])
		out[node_name] = Vector2(float(pos[0]), float(pos[1]))
	return out


func _shoot_loop() -> void:
	var frames_per: int = 0
	for spr in _sprites:
		if spr.sprite_frames != null and spr.sprite_frames.has_animation(_anim):
			frames_per = maxi(frames_per, spr.sprite_frames.get_frame_count(_anim))
	print("[l2_probe] 动画 %s 共 %d 帧，截 %d 张" % [_anim, frames_per, _frames_n])
	for i in range(_frames_n):
		var fi: int = i % maxi(frames_per, 1)
		for spr in _sprites:
			if spr.sprite_frames != null and spr.sprite_frames.has_animation(_anim):
				spr.animation = _anim
				spr.frame = fi
		await get_tree().process_frame
		if i == 0 and OS.get_environment("KIHAN_PROBE_DIAG") != "":
			for c in _group.get_children():
				if c.has_meta("chunk_mesh"):
					_dump_mesh_state(c)
		await RenderingServer.frame_post_draw
		var img := _vp.get_texture().get_image()
		img.save_png("%s/%s_%s_%02d.png" % [_out_dir, _probe_name(), _anim, i])
		_shot += 1
	print("[l2_probe] 落盘 %d 张 -> %s" % [_shot, ProjectSettings.globalize_path(_out_dir)])
	get_tree().quit(0)


func _dump_mesh_state(mv) -> void:
	print("[diag] visible=%s mesh=%s surf=%d aabb=%s xform=%s" % [
		str(mv.visible), str(mv.mesh),
		mv.mesh.get_surface_count() if mv.mesh != null else -1,
		str(mv.mesh.get_aabb()) if mv.mesh != null else "-",
		str(mv.transform)])
	if mv.mesh != null and mv.mesh.get_surface_count() > 0:
		var arr: Array = mv.mesh.surface_get_arrays(0)
		var v: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		print("[diag] 顶点 %d，前 4 个 %s" % [v.size(), str(v.slice(0, 4))])


func _probe_name() -> String:
	var c: String = OS.get_environment("KIHAN_PROBE_CHAR")
	return c if c != "" else "鸣人"
