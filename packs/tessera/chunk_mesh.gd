extends MeshInstance2D
## M1：一帧 = 一张 mesh（块网格顶点在帧坐标里），片元用单元格表查图集矩形。
## 与 ChunkAtlas.View（每块一个 Sprite2D + AtlasTexture）的区别：绘制调用从块数降到 1；
## 片元能按任意帧坐标取像素（flowmap / 内发光 / 描边这类跨块采样的模块才可能做对）；
## 采样直接落在图集页上、跨块逐值同式，所以没有 64px 缝，也不靠 filter_clip。
## 顶点覆盖内容格 + 四周各 1 格环形（环形格采样为透明，只是给位移/发光留出画的地方），_build_mesh 会去重。
## 不带 class_name（无头运行不刷新全局类缓存），识别靠节点 meta chunk_mesh。

const BASE_SHADER := "res://plugins/tessera/shader/chunk_frame.gdshader"

var sprite: AnimatedSprite2D
var frames: Dictionary = {}
var pages: Array = [] # res:// 路径
var page_array: Texture2DArray # 所有页装成的数组纹理（页号 = layer）
var cellmap: Texture2D
var cellmap_info: Dictionary = {}
var grid := 64.0
var ring := 1
var mirror := false

var identity_modules: Array = []
## 模块参数（FrameCanvas 建倒影材质时要照抄一份）
var params: Dictionary = {}
var event_modules: Array = []

var _mesh_cache: Dictionary = {}
var _key := ""
var _mat: ShaderMaterial
## MeshInstance2D 的 texture 为空时，canvas_item_add_mesh 拿到的是无效纹理 RID，
## 整条 mesh 干脆画不出来（踩过：顶点/材质全对，画面上什么都没有）。这里塞 1x1 白图，
## 只为了让绘制接口有合法纹理句柄；实际取色全在 shader 里按帧坐标查图集。

static var _white: ImageTexture = null

func setup(p_sprite: AnimatedSprite2D, p_frames: Dictionary, p_pages: Array,
		p_page_array: Texture2DArray, p_cellmap: Texture2D, p_cellmap_info: Dictionary, p_mirror := false) -> void:
	name = "ChunkMesh"
	sprite = p_sprite
	frames = p_frames
	pages = p_pages
	page_array = p_page_array
	cellmap = p_cellmap
	cellmap_info = p_cellmap_info
	grid = float(p_cellmap_info.get("grid", 64))
	mirror = p_mirror
	set_meta("chunk_mesh", true)
	texture = _white_tex()
	_build_material()

static func _white_tex() -> ImageTexture:
	if _white == null:
		var img := Image.create(1, 1, false, Image.FORMAT_RGBA8)
		img.fill(Color(1, 1, 1, 1))
		_white = ImageTexture.create_from_image(img)
	return _white

func configure_modules(identity: Array, event: Array, params: Dictionary = {}) -> void:
	identity_modules = identity
	event_modules = event
	_build_material()
	for k in params.keys():
		set_param(k, params[k])

func set_param(k: String, v) -> void:
	params[k] = v
	if _mat != null:
		_mat.set_shader_parameter(k, v)

func _make_mesh_shader() -> Shader:
	var tree := Engine.get_main_loop() as SceneTree
	var composer = tree.root.get_node_or_null("ShaderComposer") if tree != null else null
	if composer == null:
		return load(BASE_SHADER) as Shader
	var sh: Shader = composer.shader_for_entity("canvas_item", BASE_SHADER,
			identity_modules, event_modules, true, "frame_uv")
	if sh == null:
		sh = load(BASE_SHADER) as Shader
	return sh

func _build_material() -> void:
	var sh := _make_mesh_shader()
	if sh == null:
		return
	_mat = ShaderMaterial.new()
	_mat.shader = sh
	material = _mat
	_mat.set_shader_parameter("pages", page_array)
	_mat.set_shader_parameter("cellmap", cellmap)
	_mat.set_shader_parameter("cellmap_size", Vector2(
		float(cellmap_info.get("w", 1)), float(cellmap_info.get("h", 1))))
	var psz := Vector2(2048, 2048)
	if page_array != null:
		psz = Vector2(float(page_array.get_width()), float(page_array.get_height()))
	_mat.set_shader_parameter("page_size", psz)
	_mat.set_shader_parameter("cell_grid", grid)

func _process(_delta: float) -> void:
	if OS.get_environment("KIHAN_CHUNK_LOG") != "" and _key == "":
		print("[chunk_mesh] _process 首跑（sprite=%s）" % str(sprite))
	sync()

func sync() -> void:
	if sprite == null or not is_instance_valid(sprite):
		visible = false
		return
	var t: Transform2D = sprite.transform
	if mirror:
		t.y = -t.y
	transform = t
	# 组 alpha / 闪白走 CanvasGroup，这里只同步“单节点”那份（块绘制仍有 self_modulate 语义）
	self_modulate = sprite.self_modulate
	# 入场淡入 / 技能残影改的是 AnimatedSprite2D.modulate；切块后本体由本 mesh 画，
	# 不跟过来的话 sprite 已经透明、mesh 还是实心（水门 entry 就露馅）。
	modulate = sprite.modulate
	var key: String = "%s|%d" % [sprite.animation, sprite.frame]
	if key == _key:
		return
	_key = key
	var fd = frames.get(key)
	if not (fd is Dictionary):
		visible = false
		return
	visible = true
	mesh = _mesh_for(key, fd)
	_patch_uniforms(fd)

func _patch_uniforms(fd: Dictionary) -> void:
	if _mat == null:
		return
	var fw := float(fd.get("w", 1.0))
	var fh := float(fd.get("h", 1.0))
	_mat.set_shader_parameter("canvas_size", Vector2(fw, fh))
	_mat.set_shader_parameter("frame_origin", Vector2(fw * 0.5, fh * 0.5))
	_mat.set_shader_parameter("content_origin", Vector2(float(fd.get("ox", 0.0)), float(fd.get("oy", 0.0))))
	_mat.set_shader_parameter("grid_cols", float(fd.get("grid_cols", 1)))
	_mat.set_shader_parameter("grid_rows", float(fd.get("grid_rows", 1)))
	_mat.set_shader_parameter("cellmap_offset", float(fd.get("cellmap_offset", 0)))
	## 一帧的 mesh：内容格子 + 四周 ring 格的环形，去重后每个格子一个矩形（2 三角形）。

func _mesh_for(key: String, fd: Dictionary) -> ArrayMesh:
	if _mesh_cache.has(key):
		return _mesh_cache[key]
	var fw := float(fd.get("w", 1.0))
	var fh := float(fd.get("h", 1.0))
	var ox := float(fd.get("ox", 0.0))
	var oy := float(fd.get("oy", 0.0))
	var cols := int(fd.get("grid_cols", 1))
	var rows := int(fd.get("grid_rows", 1))

	var want := {}
	for c in fd.get("chunks", []):
		var cx := int(floor((float(c[3]) - ox) / grid))
		var cy := int(floor((float(c[4]) - oy) / grid))
		for dy in range(-ring, ring + 1):
			for dx in range(-ring, ring + 1):
				want[Vector2i(cx + dx, cy + dy)] = true

	var verts := PackedVector3Array()
	var uvs := PackedVector2Array()
	var idx := PackedInt32Array()
	var half := Vector2(fw * 0.5, fh * 0.5)
	var vi := 0
	for cell in want.keys():
		var p := Vector2(ox + float(cell.x) * grid, oy + float(cell.y) * grid) - half
		# UV 直接烘帧像素坐标（除以画布尺寸归一化）：片元拿 UV 就是帧坐标，
		# 不依赖 VERTEX 的坐标系语义（兼容渲染器里片元 VERTEX 拿到的是画布坐标，
		# 不是 item 本地坐标，踩过一次：整帧采样全落到格子外，画面全透明）。
		var u := Vector2(ox + float(cell.x) * grid, oy + float(cell.y) * grid)
		verts.append(Vector3(p.x, p.y, 0.0))
		verts.append(Vector3(p.x + grid, p.y, 0.0))
		verts.append(Vector3(p.x + grid, p.y + grid, 0.0))
		verts.append(Vector3(p.x, p.y + grid, 0.0))
		uvs.append(u / Vector2(fw, fh))
		uvs.append((u + Vector2(grid, 0)) / Vector2(fw, fh))
		uvs.append((u + Vector2(grid, grid)) / Vector2(fw, fh))
		uvs.append((u + Vector2(0, grid)) / Vector2(fw, fh))
		idx.append(vi); idx.append(vi + 1); idx.append(vi + 2)
		idx.append(vi); idx.append(vi + 2); idx.append(vi + 3)
		vi += 4

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = idx
	var m := ArrayMesh.new()
	m.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	_mesh_cache[key] = m
	return m
