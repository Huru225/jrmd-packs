# composite_renderer_entity.gd
# 基于 UFE 碎片拼合的实体渲染器（本包名 ufe，核心只按路径 extends 它，没有全局类名）
# 继承 EntityBase，按角色从本包的 ufe_data_cache 取 sprites/animations 数据
# 通过多个 Sprite2D 子节点拼合出完整角色姿态
extends EntityBase

const UfeCacheScript = preload("res://plugins/ufe/ufe_data_cache.gd")
## 包内单例：核心不再注册 UFEDataCache 这个 autoload，第一个用到的实例自己建一份。
static var _cache_node: Node = null

static func ufe_cache() -> Node:
	if _cache_node == null:
		_cache_node = UfeCacheScript.new()
	return _cache_node
# 部件节点池

var _part_nodes: Dictionary = {} # {sprite_id: Sprite2D}
# 本角色的 UFE 数据 {sprites, animations, textures}。缓存按角色分槽，
# 这里持一份引用，不随别的角色加载而变化。

var _ufe: Dictionary = {}
# 帧引擎状态

var _current_anim: String = ""
var _current_frame: int = 0
var _frame_timer: float = 0.0
var _speed_scale: float = 1.0
var _paused: bool = false
var _loop: bool = true
# 锁步开始的那一帧做过相位对齐没有。对齐只做一次，之后按逻辑帧数推。
var _lockstep_aligned: bool = false
# 分层动画（可选数据，旧数据不声明 layer 时整条路径不启用）
# 主轴（_current_anim）之外的附加层。目前只支持一条附加层：
# 上半身攻击压在下半身跑动之上，锚点仍由 anchor_layer 指定的那层出。

var _sec_active: bool = false
var _sec_layer: String = ""
var _sec_anim: String = ""
var _sec_frame: int = 0
var _sec_total: int = 0
var _sec_starts: Array = []
var _sec_loop: bool = true
var _sec_elapsed: int = 0
var _sec_scale_acc: float = 0.0
var _layer_scanned: bool = false
var _layer_data: bool = false
# VisualScriptComponent

var _vs_component: VisualScriptComponent
var _vs_has_script: bool = false
# EntityBase 抽象接口实现

func get_animator_node() -> Node:
	return self

func _ufe_anims() -> Dictionary:
	return _ufe.get("animations", {})

func _ufe_sprites() -> Dictionary:
	return _ufe.get("sprites", {})

func _ufe_textures() -> Dictionary:
	return _ufe.get("textures", {})
	# 分层数据
	# sprites.json / animations.json 的可选字段：
	# animations[anim].layer 该动画所有碎片所属层（lower/upper/full）
	# animations[anim].anchor_layer 该动画由哪一层的帧数据提供锚点，缺省 lower
	# sprites[id].layer 单碎片覆盖层（用于 full 动画里拆上下半身）
	# 三处都没有时 _layer_data 为 false，渲染与锚点完全走旧路径。

func _scan_layer_data():
	if _layer_scanned:
		return
	_layer_scanned = true
	for a in _ufe_anims().values():
		if a is Dictionary and (a.has("layer") or a.has("anchor_layer")):
			_layer_data = true
			return
	for s in _ufe_sprites().values():
		if s is Dictionary and s.has("layer"):
			_layer_data = true
			return

func has_layer_data() -> bool:
	_scan_layer_data()
	return _layer_data

func _anim_layer(anim_name: String) -> String:
	var d = _ufe_anims().get(anim_name, null)
	if d is Dictionary:
		return str(d.get("layer", ""))
	return ""

func _anim_anchor_layer(anim_name: String) -> String:
	var d = _ufe_anims().get(anim_name, null)
	if d is Dictionary:
		var v := str(d.get("anchor_layer", "lower"))
		return v if v != "" else "lower"
	return "lower"

func _sprite_layer(spr_name: String) -> String:
	var d = _ufe_sprites().get(spr_name, null)
	if d is Dictionary:
		return str(d.get("layer", ""))
	return ""

func _layer_rank(layer: String) -> int:
	match layer:
		"lower":
			return 0
		"upper":
			return 10
	return 20
	## 当前主轴所在层。旧数据没有 layer 字段，统一视为 lower。

func get_current_layer() -> String:
	if not has_layer_data():
		return ""
	var l := _anim_layer(_current_anim)
	return l if l != "" else "lower"

func has_animation(anim_name: String) -> bool:
	return _ufe_anims().has(anim_name)

func play_animation(anim_name: String, custom_speed: float = 1.0, start_frame: int = 0):
	if immobilize_active:
		return
	if not has_animation(anim_name):
		return
		# 新动画若落在附加层上，与附加层冲突，先撤掉附加层
	if _sec_active and _anim_layer(anim_name) == _sec_layer:
		_clear_secondary(true)
	current_animation = anim_name
	_current_anim = anim_name
	_current_frame = 0
	_frame_timer = 0.0
	_speed_scale = custom_speed if custom_speed > 0 else 1.0
	_paused = false
	# 读取循环设置（默认循环）
	var anim_data: Dictionary = _ufe_anims()[anim_name]
	_loop = anim_data.get("loop", true)
	_tick_begin(anim_name, _speed_scale)
	# 通知 EntityBase 动画已变更（触发锚点/滑步/入场等）
	_on_animation_changed()
	# 起始帧：seek 放在 _apply_current_frame 之前，本次就直接画起始帧
	_apply_play_start_frame(anim_name, start_frame)
	_apply_current_frame()
	_on_animation_play_started(anim_name, start_frame)
	## 播放指定层的动画。
	## layer 为空或数据没有分层字段时退化为 play_animation；与主轴同层时也按主轴切。
	## 附加层只影响渲染与锚点归属，不动 current_animation，判定仍看主轴。

func play_layer(layer: String, anim_name: String, custom_speed: float = 1.0, start_frame: int = 0):
	if immobilize_active:
		return
	if not has_animation(anim_name):
		return
	if not has_layer_data() or layer == "" or layer == "full":
		play_animation(anim_name, custom_speed, start_frame)
		return
		# 动画自己声明的层优先，避免脚本传错层名
	var dl := _anim_layer(anim_name)
	if dl != "":
		layer = dl
	if layer == get_current_layer():
		play_animation(anim_name, custom_speed, start_frame)
		return
	if _sec_active and (_sec_layer != layer or _sec_anim != anim_name):
		_clear_secondary(true)
	_start_secondary(layer, anim_name, start_frame)

func _start_secondary(layer: String, anim_name: String, start_frame: int):
	_sec_active = true
	_sec_layer = layer
	_sec_anim = anim_name
	_sec_frame = 0
	_sec_elapsed = 0
	_sec_scale_acc = 0.0
	var table := _tick_table(anim_name)
	_sec_total = int(table.get("total", 0))
	_sec_starts = table.get("starts", [])
	_sec_loop = _anim_is_loop(anim_name)
	if start_frame > 0 and not _sec_starts.is_empty():
		var si: int = clampi(start_frame, 0, _sec_starts.size() - 1)
		_sec_elapsed = int(_sec_starts[si])
		_sec_frame = si
	_apply_ufe_frame(_current_anim, _current_frame)
	_apply_current_frame(false)
	## 附加层按固定 tick 推进，与主轴共用同一条时钟，两端可复现。

func _advance_secondary():
	if not _sec_active or _sec_total <= 0:
		return
	if hitstop_active:
		return
	_sec_scale_acc += Engine.time_scale
	if _sec_scale_acc < 1.0:
		return
	_sec_scale_acc -= 1.0
	_sec_elapsed += 1
	if _sec_elapsed >= _sec_total:
		if _sec_loop:
			_sec_elapsed = 0
		else:
			_finish_secondary()
			return
	var idx := 0
	for i in range(_sec_starts.size()):
		if _sec_elapsed >= int(_sec_starts[i]):
			idx = i
		else:
			break
	_sec_set_frame(idx)

func _sec_set_frame(idx: int):
	var total := get_animation_frame_count(_sec_anim)
	if total <= 0:
		return
	idx = clampi(idx, 0, total - 1)
	if _sec_frame == idx:
		return
	_sec_frame = idx
	# 锚点可能由附加层提供，帧变了要重算
	_apply_ufe_frame(_current_anim, _current_frame)
	_apply_current_frame(false)

func _finish_secondary():
	var layer := _sec_layer
	var anim := _sec_anim
	_sec_active = false
	_sec_layer = ""
	_sec_anim = ""
	_sec_total = 0
	_sec_starts = []
	_sec_frame = 0
	_sec_elapsed = 0
	if anim != "":
		layer_animation_exit.emit(layer, anim)
		# 事件处理里可能已经接着起了同层的新动画，别再拿 idle 盖掉它
	if _sec_active:
		return
	if _try_layer_idle(layer):
		return
	_apply_current_frame(false)
	## 该层没有动画时回退到同层 idle；找不到就清掉这一层。

func _try_layer_idle(layer: String) -> bool:
	if not _ufe_anims().has("idle"):
		return false
	if _anim_layer("idle") != layer:
		return false
	_start_secondary(layer, "idle", 0)
	return true

func _clear_secondary(fire_exit: bool):
	if not _sec_active:
		return
	var layer := _sec_layer
	var anim := _sec_anim
	_sec_active = false
	_sec_layer = ""
	_sec_anim = ""
	_sec_total = 0
	_sec_starts = []
	_sec_frame = 0
	_sec_elapsed = 0
	if fire_exit and anim != "":
		layer_animation_exit.emit(layer, anim)
	_apply_current_frame(false)

func get_current_frame() -> int:
	return _current_frame
	## 只有逐 tick 推进中的动画才有逻辑意义上的帧号。非联机时引擎自走的那一类返回 -1，
	## 免得它的渲染帧相位把两端哈希带偏。

func logic_animation_frame() -> int:
	if _tick_active and _tick_anim == _current_anim:
		return _current_frame
		# 锁步下循环动画也由逻辑帧推，帧号两端一致；它决定锚点与受击框几何，属于判定
		# 状态，必须进哈希。非联机时由渲染帧推，帧号不可复现，仍返回 -1。
	if _lockstep_passive():
		return _current_frame
	return -1

func get_current_animation() -> String:
	return _current_anim

func get_animation_frame_count(anim_name: String) -> int:
	if not _ufe_anims().has(anim_name):
		return 0
	return _ufe_anims()[anim_name].get("frames", {}).size()

func get_animation_list() -> PackedStringArray:
	return PackedStringArray(_ufe_anims().keys())

func pause_animation():
	_paused = true
	_tick_paused = true

func resume_animation():
	_paused = false
	_tick_paused = false

func set_animation_frame(frame_idx: int):
	_current_frame = frame_idx
	_frame_timer = 0.0
	if _tick_active and _tick_anim == _current_anim:
		var starts: Array = _tick_tables.get(_tick_anim, {}).get("starts", [])
		if frame_idx >= 0 and frame_idx < starts.size():
			_tick_elapsed = int(starts[frame_idx])
			_tick_scale_acc = 0.0
			_tick_finished = false
	_apply_current_frame()

func set_animation_speed_scale(speed: float):
	_speed_scale = speed

func get_animation_speed_scale() -> float:
	return _speed_scale

func stop_animation():
	_paused = true
	_tick_active = false
	_tick_finished = true
	_tick_paused = false
	_current_anim = ""
	_sec_active = false
	_sec_layer = ""
	_sec_anim = ""
	_sec_total = 0
	_sec_starts = []
	for sp in _part_nodes.values():
		sp.visible = false

func get_current_frame_texture() -> Texture2D:
# TODO: SubViewport 缓存方案（残影合成纹理）
	return null

func get_anim_sprite_scale() -> Vector2:
	if visuals_node:
		return visuals_node.scale
	return Vector2.ONE

func get_visuals_extra_scale() -> Vector2:
# get_anim_sprite_scale 返回的就是 Visuals.scale，锚点补偿里已经算过一次，不再重复乘
	return Vector2.ONE

func get_anim_global_scale() -> Vector2:
	if visuals_node:
		return visuals_node.global_scale
	return Vector2.ONE

func get_anim_global_position() -> Vector2:
	if visuals_node:
		return visuals_node.global_position
	return Vector2.ZERO

func get_anim_material() -> Material:
	if visuals_node:
		return visuals_node.material
	return null

func set_anim_material(mat: Material):
	if visuals_node:
		visuals_node.material = mat

func set_anim_self_modulate(color: Color):
	if visuals_node:
		visuals_node.self_modulate = color
		# 初始化

func _ready():
# 运行时加载本角色的 UFE 合成数据 (编辑器预览器自己加载; 运行时此前无人加载,
# 导致 CRE 角色只能预览不能实战 — 2026-10-24 修复)
	if res_path != "":
		var ufe_dir = res_path.get_base_dir() + "/ufe/"
		if DirAccess.dir_exists_absolute(ufe_dir):
			_ufe = ufe_cache().load_character_data(ufe_dir, name)
	super._ready()

func _deferred_heavy_init():
	super._deferred_heavy_init()
	# 此时 visuals_node 已由 _setup_components 设置
	if not _ufe.is_empty():
		_create_part_nodes()
		if _ufe_anims().has("idle"):
			play_animation("idle")
	else:
		push_warning("CompositeRendererEntity: %s 的 UFE 数据未加载" % name)

func _deferred_heavy_init_phase4():
	super._deferred_heavy_init_phase4()
	# 挂载 VisualScriptComponent（manifest 声明了 core:visual_script，或目录里有 visual_script.json）
	if res_path != "":
		var dir := res_path.get_base_dir()
		if EntityPaths.component_path(EntityPaths.manifest_for(dir), dir, "core:visual_script") != "":
			_vs_component = VisualScriptComponent.new()
			_vs_component.bind_entity(self)
			_vs_component.name = "VisualScriptComponent"
			add_child(_vs_component)
			_vs_has_script = true
		call_deferred("_vs_init_component")

func _vs_init_component():
	if _vs_component:
		_vs_component.vs_init()
		# CRE 没有场景里的受击框节点，按基础场景同构补齐 3 个 (Area2D + CollisionShape2D
		# + RectangleShape2D, 挂在 visuals_node 下)。已存在的必须复用：本函数可能被重复调用，
		# 每次新建会让场上每多跑一轮就多 3 个 Area2D。

func _setup_hurtboxes():
	if visuals_node:
		for i in range(3):
			var area_name := "Hurtbox%d" % (i + 1)
			var area := visuals_node.get_node_or_null(area_name) as Area2D
			if area == null:
				area = Area2D.new()
				area.name = area_name
				area.collision_layer = 0
				area.collision_mask = 0
				var cs = CollisionShape2D.new()
				cs.shape = RectangleShape2D.new()
				area.add_child(cs)
				visuals_node.add_child(area)
				# CRE 是程序化补框，名字只用于复用；识别统一靠 metadata。
			area.set_meta("hurtbox_id", i + 1)
	super._setup_hurtboxes()
	# 无 AnimatedSprite2D 信号可连

func _connect_signals():
	pass
	# 创建部件节点（按 sprite_id 字母序）

func _create_part_nodes():
	if not visuals_node:
		return
	var sorted_ids := _ufe_sprites().keys()
	sorted_ids.sort()
	for spr_id in sorted_ids:
		var sp := Sprite2D.new()
		sp.name = spr_id
		sp.centered = true
		sp.texture = _ufe_textures().get(spr_id, null)
		sp.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		sp.visible = false
		visuals_node.add_child(sp)
		_part_nodes[spr_id] = sp
		# 帧引擎（普通动画由 _process 驱动，逐 tick 的那部分由 _tick_advance 驱动）

func _physics_process(delta):
# 锁步闸门必须在 _tick_advance 之前：它挂在父类逻辑之前，只拦父类会让动画照推。
# 推帧放在父类逻辑之前，本 tick 的帧事件、攻击框开合与实体逻辑落在同一个 tick。
	if MatchConfig.is_logic_waiting():
		return
	_sync_lockstep_phase()
	_tick_advance()
	_advance_secondary()
	# 锁步下引擎自走的那类循环动画也交给逻辑帧推。_process 吃的是渲染 delta，
	# 两端帧率不同就累出不同的 _frame_timer，同一个逻辑帧会停在不同动画帧上；
	# 帧号一变，_apply_current_frame 算出来的锚点与受击框位置也跟着差一截，
	# 判定就在这一帧上分家。物理帧的 delta 是固定的，两端累出来的值才一样。
	if _lockstep_passive():
		_advance_passive(delta)
	super._physics_process(delta)
	## 锁步开始的那一帧把当前动画对齐到首帧。开打前动画由渲染帧推，两端相位本就不同；
	## 循环动画的每一帧带着锚点与受击框几何，相位差着同一记攻击就会命中不同。

func _sync_lockstep_phase() -> void:
	if not _lockstep_passive():
		_lockstep_aligned = false
		return
	if _lockstep_aligned:
		return
	_lockstep_aligned = true
	_frame_timer = 0.0
	if _current_anim.is_empty() or not _ufe_anims().has(_current_anim):
		return
	if _tick_active and _tick_anim == _current_anim:
		_tick_elapsed = 0
		_tick_scale_acc = 0.0
		_tick_finished = false
	_current_frame = 0
	_apply_current_frame()
	## 锁步：逻辑帧驱动一切动画推进，不走渲染 delta。

func _lockstep_passive() -> bool:
	return MatchConfig.netplay_active and MatchConfig.netplay_stepping
	## 非判定动画推一帧。与 _process 里那段同一套规则，步长换成固定的名义 tick 时长。
	## 不能用 _physics_process 传进来的 delta：那个值乘过 Engine.time_scale，慢放期间
	## 动画会比逻辑帧慢一拍。这里按“每个 tick 固定走 1/tick_rate 秒”再乘时间缩放，
	## 与 _tick_advance 的 _tick_scale_acc 语义一致，两端累出来的值才必然相同。

func _advance_passive(_delta: float) -> void:
	if _tick_active and _tick_anim == _current_anim:
		return
	if _paused or _current_anim.is_empty():
		return
	if not _ufe_anims().has(_current_anim):
		return
	var anim_data: Dictionary = _ufe_anims()[_current_anim]
	var fps: float = anim_data.get("fps", 30.0)
	var frame_dur: float = 1.0 / fps
	var overrides: Dictionary = anim_data.get("frame_overrides", {})
	var step: float = Engine.time_scale / float(maxi(1, Engine.physics_ticks_per_second))
	_frame_timer += step * _speed_scale
	var extra: float = overrides.get(str(_current_frame), 0.0)
	if _frame_timer >= frame_dur + extra:
		_frame_timer -= frame_dur + extra
		_advance_frame()

func _process(delta: float):
	super._process(delta)
	# 已经由 _tick_advance 逐 tick 推帧的动画，引擎再走一遍会算两遍
	if _tick_active and _tick_anim == _current_anim:
		return
		# 锁步下这一路已经由 _physics_process 推过，这里不能再吃渲染 delta
	if _lockstep_passive():
		return
	if _paused or _current_anim.is_empty():
		return
	if not _ufe_anims().has(_current_anim):
		return

	var anim_data: Dictionary = _ufe_anims()[_current_anim]
	var fps: float = anim_data.get("fps", 30.0)
	var frame_dur: float = 1.0 / fps
	var overrides: Dictionary = anim_data.get("frame_overrides", {})

	_frame_timer += delta * _speed_scale

	var extra: float = overrides.get(str(_current_frame), 0.0)
	if _frame_timer >= frame_dur + extra:
		_frame_timer -= frame_dur + extra
		_advance_frame()

func _advance_frame():
	var total = get_animation_frame_count(_current_anim)
	if total <= 0:
		return
	var next = _current_frame + 1
	if next >= total:
		if _loop:
			next = 0
		else:
			_paused = true
			_on_animation_finished()
			return
	_current_frame = next
	_apply_current_frame()
	# 逻辑帧驱动（本体动画）。本体每帧带锚点、受击框几何与滑步/帧事件，帧号属于判定状态。
	# 逐 tick 部分收在 _tick_advance；其余循环动画非联机时走 _process，锁步下由 _advance_passive 推，
	# 光圈与特效不在此列。逐 tick 判据与 AnimatedSprite2DEntity 同一套：bind_animation 指向它 /
	# 帧事件按动画名指向它 / 非循环动画（结束 tick 决定动作解锁）/ scroll、summon 首帧。
	# CRE 的帧引擎原本全由 _process 推帧，攻击位移、攻击框开合与帧事件都跟着渲染帧走；
	# 两端渲染帧相位不同就会出现一端已滑出去、另一端没滑，锁步对账在命中那一帧分开（实测第 37 帧差 3.25）。
	# 帧时长按累计边界取整，与 AnimatedSprite2DEntity 的换算一致。

const TICK_DRIVE_FPS: float = 30.0
const TICK_FRAME_EVENT_BLOCKS: Array = [
	"when_animation_playing",
	"when_frame_changed",
	"when_any_animation_frame_changed",
]

var _tick_anim: String = ""
var _tick_elapsed: int = 0
var _tick_active: bool = false
var _tick_paused: bool = false
var _tick_finished: bool = false
var _tick_scale_acc: float = 0.0
var _tick_tables: Dictionary = {}
var _tick_box_anims: Dictionary = {}
var _tick_frame_event_anims: Dictionary = {}
var _tick_vs_parsed: bool = false
var _tick_part_built: bool = false
var _tick_part_final: bool = false

func _tick_advance():
	if not _tick_active or _tick_paused or _tick_finished:
		return
	if hitstop_active:
		return
	if _current_anim != _tick_anim:
		_tick_active = false
		return
	var table: Dictionary = _tick_tables.get(_tick_anim, {})
	if table.is_empty():
		return
		# 慢放：缩放值累到 1 个 tick 的份额再推帧；缩放为 0 时永远不推。
	_tick_scale_acc += Engine.time_scale
	if _tick_scale_acc < 1.0:
		return
	_tick_scale_acc -= 1.0
	_tick_elapsed += 1
	var total: int = int(table["total"])
	if _tick_elapsed >= total:
		if bool(table["loop"]):
		# 循环回首帧。攻击框的命中记录要在这里清：回绕不经过 play_animation。
			_tick_elapsed = 0
			if attackbox_manager:
				attackbox_manager.on_animation_loop(_tick_anim)
		else:
			_tick_finished = true
			_tick_set_frame((table["starts"] as Array).size() - 1)
			_on_animation_finished()
			return
	var starts: Array = table["starts"]
	var idx := 0
	for i in range(starts.size()):
		if _tick_elapsed >= int(starts[i]):
			idx = i
		else:
			break
	_tick_set_frame(idx)

func _tick_set_frame(idx: int):
	var total := get_animation_frame_count(_tick_anim)
	if total <= 0:
		return
	idx = clampi(idx, 0, total - 1)
	if _current_frame == idx:
		return
	_current_frame = idx
	_frame_timer = 0.0
	_apply_current_frame()
	## 开始一次播放时重建驱动状态。变速播放（custom_speed 非 1）交给引擎，不做折算。

func _tick_begin(anim_name: String, custom_speed: float):
	_tick_paused = false
	_tick_finished = false
	_tick_anim = anim_name
	_tick_elapsed = 0
	_tick_scale_acc = 0.0
	_tick_active = false
	if custom_speed > 0.0 and absf(custom_speed - 1.0) > 0.001:
		return
	if not _tick_participates(anim_name):
		return
	_tick_active = not _tick_table(anim_name).is_empty()

func _tick_participates(anim_name: String) -> bool:
	if anim_name == "scroll" or anim_name == "summon":
		return true
	if not _anim_is_loop(anim_name):
		return true
	_tick_build_participation()
	return _tick_box_anims.has(anim_name) or _tick_frame_event_anims.has(anim_name)

func _anim_is_loop(anim_name: String) -> bool:
	if not _ufe_anims().has(anim_name):
		return false
	return bool(_ufe_anims()[anim_name].get("loop", true))
	## 攻击框数据在 _deferred_heavy_init_phase2 才加载，load_done 之前每次重建，
	## 之后冻结 —— 首次起播可能早于攻击框加载，否则会漏掉所有绑框动画。

func _tick_build_participation():
	if _tick_part_built and _tick_part_final:
		return
	_tick_part_built = true
	_tick_part_final = load_done
	if not _tick_vs_parsed:
		_tick_parse_vs_anims()
	_tick_box_anims.clear()
	if attackbox_manager:
		for a in attackbox_manager.get_bound_animation_names():
			_tick_box_anims[a] = true

func _tick_parse_vs_anims():
	_tick_vs_parsed = true
	if res_path == "":
		return
	var dir := res_path.get_base_dir()
	var path := EntityPaths.component_path(EntityPaths.manifest_for(dir), dir, "core:visual_script")
	if path == "":
		return
	var file := FileAccess.open(path, FileAccess.READ)
	if not file:
		return
	var json := JSON.new()
	var ok := json.parse(file.get_as_text()) == OK
	file.close()
	if ok:
		_tick_collect_vs_anims(json.data)
		## 递归扫整份可视脚本：画布块用 "name"，事件表行用 "block_name"，两种都收。

func _tick_collect_vs_anims(node):
	if node is Dictionary:
		var block_name := str(node.get("block_name", node.get("name", "")))
		if TICK_FRAME_EVENT_BLOCKS.has(block_name):
			var params = node.get("params", {})
			if params is Dictionary:
				var anim_name := str(params.get("anim_name", ""))
				if anim_name != "":
					_tick_frame_event_anims[anim_name] = true
		for key in node.keys():
			_tick_collect_vs_anims(node[key])
	elif node is Array:
		for item in node:
			_tick_collect_vs_anims(item)
			## 单条动画的 tick 表：starts[i] = 第 i 帧起始 tick，total = 总 tick。
			## 第 i 帧时长 = 1/fps + frame_overrides[i]，与 _process 那条路径同一份公式。
			## 解析失败也缓存空表，避免每帧重算。

func _tick_table(anim_name: String) -> Dictionary:
	if _tick_tables.has(anim_name):
		return _tick_tables[anim_name]
	_tick_tables[anim_name] = {}
	if not _ufe_anims().has(anim_name):
		return {}
	var anim_data: Dictionary = _ufe_anims()[anim_name]
	var count := get_animation_frame_count(anim_name)
	var fps: float = float(anim_data.get("fps", TICK_DRIVE_FPS))
	if count <= 0 or fps <= 0.0:
		return {}
	var frame_dur: float = 1.0 / fps
	var overrides: Dictionary = anim_data.get("frame_overrides", {})
	var starts: Array[int] = []
	var acc := 0.0
	for i in range(count):
		starts.append(roundi(acc))
		acc += (frame_dur + float(overrides.get(str(i), 0.0))) * TICK_DRIVE_FPS
	var total := roundi(acc)
	if total <= 0:
		return {}
	var table := {
		"total": total,
		"starts": starts,
		"loop": bool(anim_data.get("loop", true)),
	}
	_tick_tables[anim_name] = table
	return table
	# 帧数据覆盖（锚点从 UFE 数据读取）
	# UFE 的 frames 以原始帧号作键，可能是稀疏的、也可能不从 0 起（Sasuke 的 s2_3 是 8..28、
	# launched 只有键 1）。帧引擎推进的是 0 起的帧位置，直接拿位置当键就会落到空帧上：
	# 部件全隐藏、锚点归零 —— 画面上就是角色位置与锚点一闪一闪。
	# 编辑器预览器早在 _frame_keys 里按排序后的键表取帧（animation_preview.gd），
	# 运行时漏了这一步，同一份数据在编辑器里正常、进游戏就闪。

var _frame_keys_cache: Dictionary = {}

func _anim_frame_keys(anim_name: String) -> Array:
	if _frame_keys_cache.has(anim_name):
		return _frame_keys_cache[anim_name]
	var keys: Array[int] = []
	if _ufe_anims().has(anim_name):
		var frames: Dictionary = _ufe_anims()[anim_name].get("frames", {})
		for k in frames.keys():
			keys.append(int(k))
		keys.sort()
	_frame_keys_cache[anim_name] = keys
	return keys
	## 0 起的帧位置 -> UFE 帧键

func _frame_key(anim_name: String, frame_pos: int) -> int:
	var keys := _anim_frame_keys(anim_name)
	if keys.is_empty():
		return frame_pos
	return int(keys[clampi(frame_pos, 0, keys.size() - 1)])
	## frame_idx 一律是帧位置（0 起、与 entity_frame_data.json 的键一致）；
	## UFE 那边另用 _frame_key 换算成帧键。

func apply_frame_data_forced(anim_name: String, frame_idx: int):
	_apply_ufe_frame(anim_name, frame_idx)
	## 普通路径只比强制路径多一道空动画判据：当前没有动画时什么都不做，
	## 强制路径照旧把锚点清零并同步受击框（快照恢复需要这个行为）。

func _apply_frame_data():
	if _current_anim.is_empty():
		return
	_apply_ufe_frame(_current_anim, _current_frame)

func _apply_ufe_frame(anim_name: String, frame_idx: int):
	if not _ufe_anims().has(anim_name):
		current_anchor_offset = Vector2.ZERO
		_apply_anchor_constraint()
		_apply_cre_hurtboxes(anim_name, frame_idx)
		return
		# 锚点只由 anchor_layer 指定的那一层提供，另一层不参与，
		# 这样上半身出招时下半身继续跑，角色不会被招式的锚点拽着跳。
	var anchor_anim := anim_name
	var anchor_frame := frame_idx
	if has_layer_data() and _sec_active:
		var want := _anim_anchor_layer(anim_name)
		if _sec_layer == want and get_current_layer() != want:
			anchor_anim = _sec_anim
			anchor_frame = _sec_frame
	var frames: Dictionary = _ufe_anims()[anchor_anim].get("frames", {})
	var fd: Dictionary = frames.get(str(_frame_key(anchor_anim, anchor_frame)), {})
	var arr: Array = fd.get("anchor", [0.0, 0.0])
	current_anchor_offset = Vector2(arr[0], arr[1])
	_apply_anchor_constraint()
	_apply_cre_hurtboxes(anim_name, frame_idx)
	## CRE 自己的帧引擎只处理锚点，不会自动调基类 _apply_hurtbox_transforms。
	## 不补这一步，3 个受击框会一直停在默认 20x20、挂在原点（表现为"脚下一小块、随深度漂移"）。
	## 受击框数据来自 entity_frame_data.json（_load_frame_data 读入的 animation_frame_data）。

func _apply_cre_hurtboxes(anim_name: String, frame_idx: int):
	if hurtbox_areas.is_empty():
		return
	var ad = animation_frame_data.get(anim_name, null)
	if ad == null:
	# 该动画没有受击框数据 -> 保持默认，绝不隐藏（隐藏=角色隐身无敌）
		return
	current_frame_data = ad.get(frame_idx, null)
	_apply_hurtbox_transforms()
	# 核心：应用当前帧的部件姿态

func _apply_current_frame(notify: bool = true):
	if _current_anim.is_empty():
		return
	if not _ufe_anims().has(_current_anim):
		return

	var visible_set := {}
	if not has_layer_data():
	# 旧单层路径：与加入分层之前逐行一致
		_compose_parts(_current_anim, _current_frame, "", visible_set)
	else:
		var p_layer := get_current_layer()
		if _sec_active and _sec_anim != "":
		# 只有两条轨道，按层序直接决定叠加先后
			if _layer_rank(p_layer) <= _layer_rank(_sec_layer):
				_compose_parts(_current_anim, _current_frame, p_layer, visible_set)
				_compose_parts(_sec_anim, _sec_frame, _sec_layer, visible_set)
			else:
				_compose_parts(_sec_anim, _sec_frame, _sec_layer, visible_set)
				_compose_parts(_current_anim, _current_frame, p_layer, visible_set)
		else:
			_compose_parts(_current_anim, _current_frame, p_layer, visible_set)
			# 隐藏未出现的部件

	for spr_name in _part_nodes:
		if not visible_set.has(spr_name):
			_part_nodes[spr_name].visible = false
			# 通知 EntityBase 帧变化（驱动受击框、信息点、特效绑定）

	if notify:
		_on_frame_changed()
		## 把一条动画轨道当前帧的碎片叠到部件节点上。
		## layer_override 为空表示旧单层路径，不写 z_index（保持原有显式 z 的行为）。
		## 同 id 碎片后叠的轨道覆盖先叠的，实现 lower -> upper -> full 的顺序。

func _compose_parts(anim_name: String, frame_idx: int, layer_override: String, visible_set: Dictionary):
	var frames: Dictionary = _ufe_anims()[anim_name].get("frames", {})
	var fd: Dictionary = frames.get(str(_frame_key(anim_name, frame_idx)), {})
	var parts: Dictionary = fd.get("parts", {})

	for spr_name in parts:
		var p: Dictionary = parts[spr_name]
		var sp: Sprite2D = _part_nodes.get(spr_name)
		if not sp:
			continue
		if not _ufe_sprites().has(spr_name):
			continue
		var s: Dictionary = _ufe_sprites()[spr_name]
		# 基础位置（cx/cy 已在 UFE 侧完成 Y 翻转）

		var pos := Vector2(s.get("cx", 0.0), s.get("cy", 0.0))
		# @scale 还原: PNG 已预缩放 at_scale 倍(名字 @N), 节点乘 1/at_scale 还原完整尺寸
		var at_scale: float = s.get("at_scale", 1.0)
		var inv_at: float = 1.0 / at_scale if at_scale > 0.0 else 1.0
		var sx: float = p.get("sx", 1.0) * inv_at
		var sy: float = p.get("sy", 1.0) * inv_at
		if sx != 1.0 or sy != 1.0:
		# pivot 修正用还原后完整尺寸, 缩放基准为动画原始缩放(sx/inv_at)
			var pw: float = s.get("w", 0.0) * inv_at
			var ph: float = s.get("h", 0.0) * inv_at
			var pivot_x: float = s.get("px", 0.5)
			var pivot_y: float = s.get("py", 0.5)
			pos.x -= (pivot_x - 0.5) * pw * (sx / inv_at - 1.0)
			pos.y -= (pivot_y - 0.5) * ph * (sy / inv_at - 1.0)

		sp.position = pos
		sp.scale = Vector2(sx, sy)
		sp.visible = true

		if p.has("z"):
			var new_z: int = int(p["z"])
			if sp.z_index != new_z:
				sp.z_index = new_z
		elif layer_override != "":
		# 分层模式下没有显式 z 的碎片按层给默认层级：lower 0 / upper 10 / full 20
			var spr_layer := _sprite_layer(spr_name)
			var z := _layer_rank(spr_layer if spr_layer != "" else layer_override)
			if sp.z_index != z:
				sp.z_index = z

		visible_set[spr_name] = true
		# EntityBase 帧事件回调

func _on_animation_changed():
	super._on_animation_changed()

func _on_frame_changed():
	super._on_frame_changed()

func _on_attack_hit(hit_result):
	super._on_attack_hit(hit_result)
	if _vs_component:
		_vs_component._on_attack_hit(hit_result)

func setup_icon():
	super.setup_icon()
	if _vs_component:
		_vs_component.setup_icon()
