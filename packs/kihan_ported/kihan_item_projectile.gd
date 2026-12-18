# KiHan 脱手攻击（item / 飞行物）运行时：纯判定发射器，不建渲染实体，只在世界坐标推进 clip 帧与判定框。
# 数据由工具链从 KiHan 原始数据生成（ufe/items.json + hit_data.json 的 item_spawns），禁止手写招式表。
# 生成点 = 施法者位置 + offset（KiHan 单位x100）；followTarget 决定跟随施法者还是独立世界坐标。
# 1005 argInt = 目标状态号(0-based)，状态序列 = 排除 name="null" 占位后的 clips。
# 框世界 y 口径与角色判定框一致：y = FEET_OFF_PX - 框中心绝对离地高度；深度走 detached_y 的 1D 判定。
extends Node2D

const KIHAN_PTU := 100.0 # KiHan 单位 -> px
const FEET_OFF_PX := 12.9 # 与角色判定框同一垂直基准（实体 origin 离脚底 px）
const LOGIC_FPS := 30.0 # KiHan 逻辑帧率（与本工程 physics tick 1:1）
const BOX_TAIL_FRAMES := 2 # 框在定义帧后再存活几帧（与角色侧 BOX_TAIL_FRAMES 一致）

var kihan_debug: bool = false

var _entity: Node = null # 施法者
var _manager: Node = null # AttackboxManager
var _states: Array = [] # 状态 clip 列表（排除 "null" 占位）
var _hit: Dictionary = {} # 命中参数（注入 _facing/_box_name/_item_ref）
var _spawn_anim: String = ""

var _delay_left := 0
var _life_left := -1 # -1 = 按 clip 链播完
var _disappear_on_action_end := false
var _follow := false
var _state_idx := 0
var _frame := -1 # 当前 clip 帧号（对齐 KiHan kf index，0 起；
# 初始 -1：首个 tick 即 kf0，clip 第 0 帧的脚本/位移才不会错过）
var _origin_x := 0.0 # item 原点：世界横向
var _origin_depth := 0.0 # item 原点：绝对深度（position_3d.y 口径）
var _origin_height := 0.0 # item 原点：绝对离地高度（向上为正）
var _facing := 1 # 生成时施法者朝向（飞行物方向冻结）
var _vx := 0.0 # 横向速度 px/逻辑帧（1010）
var _accum := 0.0
var _active: Array = [] # [{box_id, until_frame}]
var _dead := false

func setup(entity: Node, manager: Node, item_id: String, item_def: Dictionary,
		hit_params: Dictionary, spawn_anim: String, spawn_index: int) -> void:
	_entity = entity
	_manager = manager
	_hit = hit_params
	_spawn_anim = spawn_anim
	# 框名唯一：实体用它把命中路由到本 item 自己的参数（skillOffset 段）
	_hit["_box_name"] = "item_%s_%s_%d" % [item_id, spawn_anim, spawn_index]
	for c in item_def.get("clips", []):
		if str(c.get("name", "")) == "null":
			continue # 占位 clip（snames="small"），不是状态
		_states.append(c)
	_follow = bool(_hit.get("follow", false))
	_delay_left = int(_hit.get("delay", 0))
	var life := int(_hit.get("life", 0))
	_life_left = life if life > 0 else -1
	_disappear_on_action_end = int(_hit.get("disappear_type", 0)) == 1
	_facing = int(_hit.get("_facing", 1))
	_apply_origin()
	if kihan_debug:
		print("[KihanItem] 生成 %s (%s) follow=%s dis=%d 状态数=%d offset=(%.2f,%.2f,%.2f) 原点=(%.0f, %.1f, %.1f)" % [
			item_id, str(_hit["_box_name"]), str(_follow), int(_hit.get("disappear_type", 0)),
			_states.size(), float(_hit.get("ox", 0)), float(_hit.get("oy", 0)), float(_hit.get("oz", 0)),
			_origin_x, _origin_depth, _origin_height])
			## 计算原点。initial=true 时无条件取施法者当前位置（生成瞬间）；
			## 之后仅 follow=true 每帧重算（脱手飞行物不随施法者移动）。

func _apply_origin() -> void:
	if not is_instance_valid(_entity):
		return
	var ox: float = float(_hit.get("ox", 0.0)) * KIHAN_PTU
	var oy: float = float(_hit.get("oy", 0.0)) * KIHAN_PTU
	var oz: float = float(_hit.get("oz", 0.0)) * KIHAN_PTU
	if _follow:
		_facing = _entity.get_facing() # 跟随物随施法者转向镜像
	_origin_x = _entity.position_3d.x + ox * _facing
	_origin_depth = _entity.position_3d.y + oz
	_origin_height = _entity.position_3d.z + oy

func _physics_process(delta: float) -> void:
	if _dead:
		return
		# 全局顿帧（卡肉）：item 一并停，与 KiHan“整场停”一致
	if GameFeel.is_frozen():
		return
	_accum += delta
	var step := 1.0 / LOGIC_FPS
	while _accum >= step and not _dead:
		_accum -= step
		_step_frame()

func _step_frame() -> void:
	if _delay_left > 0:
		_delay_left -= 1
		return
		# 施法者动作结束 -> disappearType=1 的 item 消失（推断语义，待实测）
	if _disappear_on_action_end:
		if not is_instance_valid(_entity) or _entity.current_animation != _spawn_anim:
			_kill()
			return
			# follow 跟随：每帧重算原点
	if _follow:
		_apply_origin()
	if _states.is_empty():
		_kill()
		return
	var clip: Dictionary = _states[_state_idx]
	_frame += 1
	# 1005 状态切换：argInt = 目标状态号(0-based)，切换后从新 clip 的 f0 继续。
	# 必须先于 1010 处理：切换当帧就是新 clip 的 f0，其 stop/move 脚本要立即生效
	# （90059101 切到 attack_102 后靠 f0 的 stop=1 停住，顺序反了就永远停不下来）。
	for ns in clip.get("next_states", []):
		if int(ns.get("frame", -1)) != _frame:
			continue
		var tgt := int(ns.get("arg", 0))
		if tgt >= 0 and tgt < _states.size() and tgt != _state_idx:
			_state_idx = tgt
			_frame = 0
			clip = _states[_state_idx]
			if kihan_debug:
				print("[KihanItem] %s 状态切换 -> 状态%d (%s)" % [
					str(_hit["_box_name"]), tgt, str(clip.get("snames", ""))])
			break
			# 1010 自身位移：同帧 stop+move = 先关再开（与角色侧规则一致）
	for s in clip.get("slides", []):
		if int(s.get("frame", -1)) != _frame:
			continue
		if int(s.get("stop", 0)) == 1:
			_vx = 0.0
		else:
			var fr := float(s.get("fRate", 1.0))
			if fr <= 0.0:
				fr = 1.0
			var dir_sign := 1 if int(s.get("dirValue", 1)) >= 0 else -1
			# 每逻辑帧位移 = x/fRate（KiHan 单位）-> px；y/z 分量语义未定案，暂不应用
			_vx = float(s.get("x", 0.0)) / fr * KIHAN_PTU * dir_sign
	_origin_x += _vx * _facing
	# 生命周期：lifeFrames>0 按帧数；否则按当前 clip 播完（无后续 1005 即结束）
	var tf := int(clip.get("tf", 1))
	if _life_left > 0:
		_life_left -= 1
		if _life_left <= 0:
			_kill()
			return
	elif _life_left < 0 and _frame >= tf:
		_kill()
		return
		# 开框：item clip 在该帧定义了 KHAttackData
	var frames: Dictionary = clip.get("frames", {})
	if frames.has(str(_frame)):
		for b in frames[str(_frame)]:
			_open_box(b)
			# 回收过期框
	var keep: Array = []
	for e in _active:
		if int(e["until"]) > _frame:
			keep.append(e)
		else:
			_manager.remove_world_box(e["box_id"])
	_active = keep

func _open_box(b: Dictionary) -> void:
	var local: Dictionary = b.get("local", {})
	var size: Dictionary = b.get("size", {})
	var w := float(size.get("x", 0.0))
	var d := float(size.get("y", 0.0))
	var h := float(size.get("z", 0.0))
	if w <= 0.0 and d <= 0.0 and h <= 0.0:
		return
		# 框中心：item 原点 + local 偏移（dx 随朝向镜像；dh 高度向上为正）
	var pos := Vector2(
		_origin_x + float(local.get("dx", 0.0)) * _facing,
		FEET_OFF_PX - (_origin_height + float(local.get("dh", 0.0)))
	)
	var depth: float = _origin_depth + float(local.get("dy_depth", 0.0))
	var box_id: String = _manager.create_world_box(str(_hit["_box_name"]), pos, Vector3(w, d, h), depth)
	_active.append({"box_id": box_id, "until": _frame + BOX_TAIL_FRAMES})
	if kihan_debug:
		print("[KihanItem] %s 开框 f%d pos=%s depth=%.1f size=(%.0f,%.0f,%.0f)" % [
			str(_hit["_box_name"]), _frame, str(pos), depth, w, d, h])
			## 命中回调（实体 _on_attack_hit 确认命中后调用）：脱手物默认命中即消失

func notify_hit(_target: Node) -> void:
	if _dead:
		return
	_kill()

func _kill() -> void:
	if _dead:
		return
	_dead = true
	if _manager:
		for e in _active:
			_manager.remove_world_box(e["box_id"])
	_active.clear()
	queue_free()

func _exit_tree() -> void:
# 兜底：场景切换/实体销毁时清掉还活着的框，防泄漏
	if _manager:
		for e in _active:
			_manager.remove_world_box(e["box_id"])
	_active.clear()
