# kihan_combat_entity.gd
# 移植角色的通用战斗状态机（本包名 kihan_ported），角色脚本只留薄壳：extends + _ready 设 res_path。
# 依赖 ufe 包的合成渲染器，缺包时本包按路径 extends 失败、整包不装载，属预期。
# 数据源 <实体>/ufe/combat_data.json，由 kihan_logic_parser.py 从 LogicData XML 生成，运行时不再解析 XML。
# 字段口径来自 dump.cs 反汇编与实测：chains 推进链 / chain_windows 步进窗口 / cancel 取消窗口 / end_anims 链尾后摇 / slide_sequences 位移 / can_turn 可转向帧。
extends "res://plugins/ufe/composite_renderer_entity.gd"
## 排障开关: true 时打印 slide 触发/参数 与 转向决策 (进编辑器 inspector 勾选)

@export var kihan_debug: bool = false
# 脱手攻击（Item/飞行物）运行时 —— 路线 B“世界坐标轻量脱手攻击发射器”。
# 数据: ufe/items.json (item clip/框/1005/1010) + hit_data.item_spawns (生成事件+命中参数)。
# 用 preload 不用 class_name: 免去全局类缓存刷新依赖。

const KihanItemProjectile = preload("res://plugins/kihan_ported/kihan_item_projectile.gd")

var _combat_data: Dictionary = {}
var _chains: Dictionary = {} # 组 -> [动画序列], 例 "a":["a1".."a5"]
var _start_anim: Dictionary = {} # 组 -> 起手动画
var _attack_groups: Dictionary = {} # 组 -> 输入槽位
var _cancel: Dictionary = {} # 动画 -> {cancel_window, vkeys}
var _chain_windows: Dictionary = {} # 动画 -> [起点, 末帧] (1007 连段步进窗口)
# 相机脚本 (10004 震屏 / 10016 缩放相机): 动画 -> [{frame, type, ...}]，按帧触发
var _camera_scripts: Dictionary = {}
var _cam_last_anim: String = ""
var _cam_fired: Dictionary = {} # "动画|帧|序号" 去重
var _current_group: String = "" # 当前攻击所属组
var _waiting_for_land_anim: String = ""
var _raw_input: Vector2 = Vector2.ZERO # 攻击物理期输入 (转向/移动系数用)
var _dbg_attack_phys_printed: bool = false # 排障: 每次攻击只打印一次首帧信息
# 脱手攻击（Item）运行时状态

var _item_defs: Dictionary = {} # item id -> items.json 条目
var _item_spawns: Dictionary = {} # anim -> [生成事件]（combat_data）
var _item_hit_params: Dictionary = {} # anim -> [命中参数]（hit_data，与生成事件同序）
var _item_params_by_box: Dictionary = {} # box_name -> 该 item 的命中参数
var _item_fired: Dictionary = {} # "anim|帧|序号" 去重
var _item_last_anim: String = ""
# 本组件【不要】定义 _ready 存根: GDScript 的 super._ready 只调直接父类,
# 若这里定义 _ready 而不调 super, 子类 -> 组件 -> CRE/EntityBase 的整条
# 初始化链(UFEDataCache 加载/hurtbox/_setup_slide_sequences)全被吞掉,
# 实体带病运行 -> 进游戏黑屏 (2026-10-24 报障)。子类 _ready 里自行 super._ready。
# 规范挂载点: 基类 _ready 期间调用 (entity_base.gd:869)。

func _setup_slide_sequences():
# 先给空表: combat_data.json 缺失时 _load_combat_data 会提前 return,
# 留 Nil 的话所有 attack_configs.has 在第一条动画播完时就会炸 (2026-11-01 实测)
	attack_configs = {}
	_load_combat_data()
	_load_hit_data()
	_load_item_data()
	## 数据源加载。子类可覆写以更换数据源 (如运行时 XML)。

func _load_combat_data():
	var p = res_path.get_base_dir() + "/ufe/combat_data.json"
	if not FileAccess.file_exists(p):
		push_error("[KihanCombat] 找不到 combat_data.json: " + p)
		return
	var f = FileAccess.open(p, FileAccess.READ)
	var j = JSON.new()
	j.parse(f.get_as_text())
	f.close()
	_combat_data = j.data
	_chains = _combat_data.get("chains", {})
	_start_anim = _combat_data.get("start_anim", {})
	_attack_groups = _combat_data.get("attack_groups", {})
	_cancel = _combat_data.get("cancel", {})
	_chain_windows = _combat_data.get("chain_windows", {})
	# 相机脚本 (10004 震屏 / 10016 缩放相机) —— 按帧触发的真实运镜数据
	_camera_scripts = _combat_data.get("camera_scripts", {})
	# 脱手 Item 生成事件（10001，路线 B 世界坐标发射器的数据源）
	_item_spawns = _combat_data.get("item_spawns", {})
	var slides: Dictionary = _combat_data.get("slide_sequences", {})
	var can_turn: Dictionary = _combat_data.get("can_turn", {})
	# 重建 attack_configs (数据驱动): 规范字段齐全, 供本组件推进连段,
	# 也供基类招式识别 (get_move_info / get_chain_root) 只读消费。
	attack_configs = {}
	slide_sequences = {}
	for grp in _chains.keys():
		var seq: Array = _chains[grp]
		for i in seq.size():
			var anim: String = seq[i]
			var nxt: String = seq[i + 1] if i + 1 < seq.size() else ""
			var cw: Array = _cancel.get(anim, {}).get("cancel_window", [])
			# JSON.parse 把所有数字读成 float: frame in can_turn 用哈希比较,
			# int 帧号与 float 帧号哈希不同 -> 永远不命中 -> 转向全程失效
			# (2026-10-25 报障, 运行日志铁证: frame=0 can_turn首帧=0.0 命中=false)。
			# 载入时必须转 int。cancel_window/chain_windows 已用 int 显式转换, 无此问题。
			var ct: Array = []
			for v in can_turn.get(anim, [0]):
				ct.append(int(v))
			attack_configs[anim] = {
				"next_attack": nxt,
				"cancel_window": cw, # 二元范围 [非空注册帧, 末帧-1]
				"can_turn_frames": ct,
				"move_during_attack": 0.0,
				"z_movement": "grounded",
				"air_cancel": false,
				"end_anim": "",
				"group": grp,
			}
			if slides.has(anim):
				slide_sequences[anim] = slides[anim]
				# 后摇衔接(数据驱动): end_anims = {最后推进段: [后摇序列]}。
				# 推进段播完自动接后摇(end_anim), 后摇播完由 _on_animation_finished 复位回 idle;
				# 后摇不再由输入推进(否则 a5 会被取消窗口瞬间推进到 a6, 第五段一闪而过)。
	var end_anims: Dictionary = _combat_data.get("end_anims", {})
	for anim in end_anims.keys():
		var recov: Array = end_anims[anim]
		if recov.is_empty() or not attack_configs.has(anim):
			continue
		attack_configs[anim]["end_anim"] = recov[0]
		var src_group: String = attack_configs[anim].get("group", "")
		for i in recov.size():
			var r: String = recov[i]
			var r_end: String = recov[i + 1] if i + 1 < recov.size() else ""
			if attack_configs.has(r):
				attack_configs[r]["end_anim"] = r_end
				continue
			var ct2: Array = []
			for v in can_turn.get(r, [0]):
				ct2.append(int(v))
			attack_configs[r] = {
				"next_attack": "",
				"cancel_window": _cancel.get(r, {}).get("cancel_window", []),
				"can_turn_frames": ct2,
				"move_during_attack": 0.0,
				"z_movement": "grounded",
				"air_cancel": false,
				"end_anim": r_end,
				"group": src_group,
			}
			if slides.has(r):
				slide_sequences[r] = slides[r]
	if kihan_debug:
		for anim in slide_sequences.keys():
			print("[KihanDebug] slide[%s] = %s" % [anim, str(slide_sequences[anim])])
	print("[KihanCombat] combat_data 已加载: 组=%s 攻击配置=%d slide=%d" % [str(_chains.keys()), attack_configs.size(), slide_sequences.size()])
	# 输入 (结构对齐 Obito/彳亍 模板: 完全自管, 不调 super._handle_input)

func _handle_input():
	_raw_input = Vector2.ZERO
	# 入场中 / 战斗未开始时不响应
	if entry_action != EntryAction.NONE:
		return
	if not arena.battle_started:
		is_running = false
		return
		# 攻击输入
	if inputs[0]: _try_attack_input(0)
	if inputs[1]: _try_attack_input(1)
	if inputs[2]: _try_attack_input(2)
	if inputs[3]: _try_attack_input(3)
	# 移动输入 (根据移动键判断; 攻击期由 _handle_attack_physics 按 can_turn 转向)
	if _can_move() or is_attacking:
		if input_left:
			_raw_input.x -= 1
			if not is_attacking: facing_direction = -1
		if input_right:
			_raw_input.x += 1
			if not is_attacking: facing_direction = 1
		if input_up: _raw_input.y -= 1
		if input_down: _raw_input.y += 1
		if not is_attacking: is_running = _raw_input != Vector2.ZERO
		_handle_normal_movement(_raw_input)

func _handle_normal_movement(input_dir: Vector2):
	if is_attacking:
		is_running = input_dir != Vector2.ZERO
		return
	if input_dir.x != 0:
		facing_direction = 1 if input_dir.x > 0 else -1
	is_running = input_dir != Vector2.ZERO

func _group_for_slot(slot: int) -> String:
	for g in _attack_groups.keys():
		if int(_attack_groups[g]) == slot:
			return g
	return ""
	# 普攻/技能/奥义 的统一入口

func _try_attack_input(slot: int):
	var group = _group_for_slot(slot)
	if group == "":
		return
	if not is_attacking:
		if current_animation in ["idle", "move"]:
			_start_group(group, slot)
		return
		# 攻击中: 同组推进走 1007 连段窗口; 跨组取消走 1008 取消窗口
	if group == _current_group:
		if not _is_in_advance_window():
			return
		_advance_chain(group)
	else:
		if not _is_in_cancel_window():
			return
		_start_group(group, slot)

func _start_group(group: String, slot: int):
	var start = _start_anim.get(group, "")
	if start == "" or not has_animation(start):
		return
	if group == "s3":
		if ultimate_point <= 0:
			return
		change_ultimate_point(-1)
		# 技能类(非普攻)施加冷却, 普攻连段不阻断
	if group != "a":
		if cool_down_time.size() > slot and cool_down_time[slot].get("time", 0.0) > 0.0:
			return
		set_cd(slot, slot, 8.0)
	_begin_attack(start, group)

func _advance_chain(group: String):
	var seq = _chains.get(group, [])
	if current_attack == "" or current_attack not in seq:
		return
	var idx = seq.find(current_attack)
	if idx < 0 or idx + 1 >= seq.size():
		return
	var nxt = seq[idx + 1]
	if not has_animation(nxt):
		return
	_begin_attack(nxt, group)

func _begin_attack(anim: String, group: String):
	if not attack_configs.has(anim):
		return
		# grounded 类招式不允许空中起手
	var cfg: Dictionary = attack_configs[anim]
	if cfg.get("z_movement", "grounded") == "grounded" and not is_grounded:
		return
		# 取消等待落地状态
	if waiting_for_land:
		waiting_for_land = false
		_waiting_for_land_anim = ""
		resume_animation()
	if is_sliding:
		stop_slide()
	current_attack = anim
	_current_group = group
	is_attacking = true
	_dbg_attack_phys_printed = false
	slide_locked_facing = facing_direction
	current_slide_index = -1
	velocity_3d.x = 0.0
	velocity_3d.y = 0.0
	velocity_smoothed = Vector2.ZERO
	play_animation(anim)
	# 窗口判定
	# 同组连段推进窗口: 优先 1007 步进窗口, 该动画无 1007 时回退 1008 取消窗口

func _is_in_advance_window() -> bool:
	if current_attack == "":
		return false
	var w = _chain_windows.get(current_attack, [])
	if w.size() < 2:
		return _is_in_cancel_window()
	var fr = get_current_frame()
	return fr >= int(w[0]) and fr <= int(w[1])
	# 取消窗口: cancel_window 为二元范围 [非空注册帧, 动画末帧-1], 区间内可取消转其它动作

func _is_in_cancel_window() -> bool:
	if current_attack == "":
		return false
	var cfg = attack_configs.get(current_attack, {})
	var w = cfg.get("cancel_window", [])
	if w.size() < 2:
		return false
	var fr = get_current_frame()
	return fr >= int(w[0]) and fr <= int(w[1])
	# 攻击期物理 (移植 彳亍 _handle_attack_physics, 含可转向区间)

func _handle_movement(delta):
	if is_attacking:
		_handle_attack_physics(delta)
	elif not is_sliding:
		super._handle_movement(delta)

func _handle_attack_physics(delta):
	if current_attack == "" or not attack_configs.has(current_attack):
		return
	var cfg: Dictionary = attack_configs[current_attack]
	var speed_mult: float = cfg.get("move_during_attack", 0.0)
	var base_x = entity_data.move_speed_x if entity_data else 300.0
	var base_y = entity_data.move_speed_y if entity_data else 300.0
	var input_x = _raw_input.x
	var input_y = _raw_input.y
	var frame = get_current_frame()
	var can_turn: Array = cfg.get("can_turn_frames", [0])
	# 排障: 每次攻击首帧打印一次 (确认攻击物理在跑/输入是否到达/窗口数据)

	if kihan_debug and not _dbg_attack_phys_printed:
		_dbg_attack_phys_printed = true
		print("[KihanDebug] 攻击物理首帧: %s frame=%d can_turn数=%d 首帧=%s 命中=%s raw_input=%s" % [
			current_attack, frame, can_turn.size(),
			str(can_turn[0]) if can_turn.size() > 0 else "-",
			str(frame in can_turn), str(_raw_input)])
			# 朝向: 仅 can_turn_frames 内允许转向, 其余帧锁定 (用户 2026-10-24 报障:
			# 普攻无法转向 —— 此前未实现 can_turn 区间)

	if frame in can_turn:
		if input_x != 0:
			var new_facing = 1 if input_x > 0 else -1
			if new_facing != facing_direction:
				facing_direction = new_facing
				slide_locked_facing = facing_direction
				if kihan_debug:
					print("[KihanDebug] %s f%d 转向 -> %d" % [current_attack, frame, facing_direction])
	else:
		facing_direction = slide_locked_facing
		# 背向输入不产生移动

	if input_x != 0:
		var input_facing = 1 if input_x > 0 else -1
		if input_facing != slide_locked_facing:
			input_x = 0
			# 滑动期间绝对不能清零 velocity_3d: 1010 位移由引擎 slide 物理驱动
			# (_process_slide_physics 每帧 velocity_3d = slide_velocity), 本函数在其
			# 之前执行, 若在此写 velocity_3d 会被下一帧循环前的读值/相位搞乱滑动。

	if is_sliding:
		return
		# 移动: KiHan 攻击位移由 1010 slide 驱动, 输入移动系数默认 0

	var z_move_type = cfg.get("z_movement", "grounded")
	var allow_xy_move = true
	match z_move_type:
		"grounded":
			if not is_grounded: allow_xy_move = false
		"airborne", "both":
			allow_xy_move = true

	if allow_xy_move:
		var target_vel = Vector2(
			input_x * base_x * speed_mult,
			input_y * base_y * speed_mult
		)
		velocity_3d.x = target_vel.x
		velocity_3d.y = target_vel.y
		velocity_smoothed = target_vel
	else:
		velocity_3d.x = lerp(velocity_3d.x, 0.0, 0.1)
		velocity_3d.y = lerp(velocity_3d.y, 0.0, 0.1)
		# 滑动 (KiHan 阻力设计: fRateActiveInAir 缺省 false -> 空中速度不衰减)
		# 触发观测: 基类帧同步会调本函数(动态分派到此处), 排障时打印触发信息

func _process_slide_sequence(anim_name: String, frame_idx: int):
	if kihan_debug and slide_sequences.has(anim_name):
		print("[KihanDebug] slide触发 %s f%d (序列=%s)" % [anim_name, frame_idx, str(slide_sequences.get(anim_name, []))])
	super._process_slide_sequence(anim_name, frame_idx)

func start_slide(slide_speed: float, direction: Vector2 = Vector2.ZERO, resistance: float = -1):
# 空中阻力 0: 位移脚本在空中不衰减, 全程位移照走 (用户 2026-10-24 提示)
	if not is_grounded and resistance > 0.0:
		resistance = 0.0
	if kihan_debug:
		print("[KihanDebug] start_slide v0=%.0f dir=%s r=%.2f grounded=%s" % [slide_speed, str(direction), resistance, str(is_grounded)])
	super.start_slide(slide_speed, direction, resistance)
	# 收招
	# 攻击动画自然播完(未被取消): 地面 -> 有 end_anim 先播后摇, 否则复位回 idle;
	# 空中 -> 暂停等落地

func _on_animation_finished():
	super._on_animation_finished()
	if current_animation == "" or not attack_configs.has(current_animation):
		return
	var cfg: Dictionary = attack_configs[current_animation]
	if is_grounded:
		var end_anim: String = cfg.get("end_anim", "")
		if end_anim != "" and current_animation != end_anim and has_animation(end_anim):
			current_attack = end_anim
			play_animation(end_anim)
			return
		_reset_attack_state()
		play_animation("idle")
	else:
		waiting_for_land = true
		var end_anim_air: String = cfg.get("end_anim", "")
		if end_anim_air != "":
			_waiting_for_land_anim = end_anim_air
		pause_animation()
		# 空中攻击播完后的落地处理

func _on_landed():
	if not is_attacking:
		return
	if waiting_for_land:
		waiting_for_land = false
		if _waiting_for_land_anim != "":
			var end_anim = _waiting_for_land_anim
			_waiting_for_land_anim = ""
			current_attack = end_anim
			play_animation(end_anim)
			return
		_reset_attack_state()
		play_animation("idle")

func _reset_attack_state():
	super._reset_attack_state()
	_current_group = ""
	_waiting_for_land_anim = ""
	# 命中反馈（真实数据驱动，每招不同）—— 绝不写通用默认值。
	# 数据源 <实体>/hit_data.json，由 ufe/build_hit_data.py 从 skillgroup.bytes 的 SkillConfig 导出；
	# animations[<动画名>] 已是换算后可直接用的字段：damage(负值) / hit_stun / hitstop / hurt_stop /
	# knockback / zv / hit_type / shake_amp。没有该招数据就什么都不做（不伪造通用反馈）。

var _hit_data: Dictionary = {} # anim -> 参数
var _hit_boxes: Dictionary = {} # box_name -> anim

func _load_hit_data():
	_hit_data.clear()
	_hit_boxes.clear()
	if res_path == "":
		return
	var p: String = res_path.get_base_dir() + "/hit_data.json"
	if not FileAccess.file_exists(p):
		return
	var f := FileAccess.open(p, FileAccess.READ)
	if f == null:
		return
	var j := JSON.new()
	if j.parse(f.get_as_text()) == OK and j.data is Dictionary:
		var d: Dictionary = j.data
		_hit_data = d.get("animations", {})
		_hit_boxes = d.get("boxes", {})
		# 脱手 Item 的命中参数：与 combat_data.item_spawns 同序（build_hit_data 按同序生成），
		# 每条已含该 item 自己 skillOffset 段的全套参数（伤害/硬直/击退/震屏/卡肉/OTG…）
		_item_hit_params = d.get("item_spawns", {})
	f.close()
	## item 几何/clip 链（parse_item_logic.py 生成）

func _load_item_data():
	_item_defs.clear()
	if res_path == "":
		return
	var p: String = res_path.get_base_dir() + "/ufe/items.json"
	if not FileAccess.file_exists(p):
		return
	var f := FileAccess.open(p, FileAccess.READ)
	if f == null:
		return
	var j := JSON.new()
	if j.parse(f.get_as_text()) == OK and j.data is Dictionary:
		_item_defs = j.data.get("items", {})
	f.close()
	if kihan_debug:
		print("[KihanCombat] items.json 已加载: %d 个 item" % _item_defs.size())
		# 相机脚本（10004 震屏 / 10016 缩放相机）—— 按帧触发真实运镜
		# 数据来源：Actor 逻辑里 HKS 脚本 scriptType=10004(ShakeCameraArg) /
		# 10016(ScaleCameraArg)，parser 已导出到 combat_data.json 的 camera_scripts。
		# 90059 实测：s2_2@f8 震屏(radiusZ .2/time .2)、skill_C_2@f11 震屏(radiusDist .15/time .7)、
		# 奥义 s3_1/s3_2/s3_3 各一处 scale_camera（目标缩放比 + 淡入/停留/淡出）。

const KIHAN_PTU := 100.0 # KiHan 单位 -> 像素

func _apply_frame_data():
	super._apply_frame_data()
	_fire_camera_scripts(_current_anim, _current_frame)
	_fire_item_spawns(_current_anim, _current_frame)

func _fire_camera_scripts(anim: String, frame: int):
	if anim == "":
		return
	if anim != _cam_last_anim:
		_cam_last_anim = anim
		_cam_fired.clear()
	if _camera_scripts.is_empty() or not _camera_scripts.has(anim):
		return
	if camera == null or not is_instance_valid(camera):
		return
	var list: Array = _camera_scripts[anim]
	for i in list.size():
		var e: Dictionary = list[i]
		if int(e.get("frame", -1)) != frame:
			continue
		var key: String = "%s|%d|%d" % [anim, frame, i]
		if _cam_fired.has(key):
			continue
		_cam_fired[key] = true
		_play_camera_script(e)

func _play_camera_script(e: Dictionary):
	var t: String = str(e.get("type", ""))
	if t == "shake":
	# ShakeCameraArg：radiusX/Z/radiusDistance = 振幅(KiHan 单位)，time 时长，
	# timeDamp 衰减，affectCameraSizeMode != 0 -> 连相机尺寸(缩放)一起抖
		var amp: float = maxf(maxf(float(e.get("radiusX", 0.0)), float(e.get("radiusZ", 0.0))),
				float(e.get("radiusDistance", 0.0))) * KIHAN_PTU
		var tm: float = maxf(float(e.get("time", 0.2)), 0.02)
		if amp <= 0.0:
			return
		if int(e.get("sizeMode", 0)) != 0:
			camera.zoom_shock(clampf(amp / 400.0, 0.01, 0.15), tm)
		else:
			camera.shake(amp, tm)
	elif t == "scale_camera":
	# ScaleCameraArg：targetRate = 目标相机缩放比（<1 拉近），淡入/停留/淡出(秒)
		var rate: float = float(e.get("targetRate", 1.0))
		if rate <= 0.0:
			return
		var inten: float = clampf(1.0 / rate - 1.0, 0.0, 0.5)
		if inten <= 0.0001:
			return
		var fin: float = maxf(float(e.get("fadeInTime", 0.0)), 0.0)
		var stay: float = maxf(float(e.get("stayTime", 0.0)), 0.0)
		var fout: float = maxf(float(e.get("fadeOutTime", 0.0)), 0.0)
		camera.zoom_shock_advanced(inten, fin + stay + fout, fin, fout)
		# 脱手攻击（Item/飞行物）—— 路线 B 世界坐标发射器
		# 生成事件来自 combat_data.item_spawns（10001 脚本），命中参数来自
		# hit_data.item_spawns（该 item 自己 skillOffset 段，与生成事件同序）。
		# 生成后由 kihan_item_projectile.gd 独立推进（世界坐标、自身位移、1005 状态链）。

func _fire_item_spawns(anim: String, frame: int):
	if anim == "" or _item_spawns.is_empty():
		return
	if anim != _item_last_anim:
		_item_last_anim = anim
		_item_fired.clear()
	var recs: Array = _item_spawns.get(anim, [])
	for i in recs.size():
		var sp: Dictionary = recs[i]
		if int(sp.get("frame", -1)) != frame:
			continue
		var key: String = "%s|%d|%d" % [anim, frame, i]
		if _item_fired.has(key):
			continue
		_item_fired[key] = true
		_spawn_item(anim, i, sp)

func _spawn_item(anim: String, index: int, sp: Dictionary):
	var item_id := str(sp.get("item", ""))
	if not _item_defs.has(item_id):
		push_warning("[KihanCombat] item %s 不在 items.json，跳过（不伪造）" % item_id)
		return
	var hp_list: Array = _item_hit_params.get(anim, [])
	if index >= hp_list.size():
		push_warning("[KihanCombat] item %s@%s 无命中参数，跳过（不伪造）" % [item_id, anim])
		return
		# duplicate：注入运行时字段（_facing/_item_ref），不污染共享数据源
	var hp: Dictionary = hp_list[index].duplicate()
	hp["_facing"] = facing_direction
	var item = KihanItemProjectile.new()
	item.kihan_debug = kihan_debug
	item.setup(self, attackbox_manager, item_id, _item_defs[item_id], hp, anim, index)
	hp["_item_ref"] = item
	_item_params_by_box[str(hp["_box_name"])] = hp
	var parent := get_parent()
	if parent:
		parent.add_child(item)
	else:
		add_child(item)
	if kihan_debug:
		print("[KihanCombat] %s 生成 item %s (%s) 生成帧=%d" % [anim, item_id, str(hp["_box_name"]), int(sp.get("frame", 0))])
		## 命中框名 -> 该招真实参数。四级解析：item 框直配 / 动画名直配 / hit_data.boxes / 去 "_ba" 后缀。

func _resolve_hit_params(box_name: String) -> Dictionary:
# 脱手 Item 的框：参数是它自己 skillOffset 段（生成时注册进 _item_params_by_box）
	if _item_params_by_box.has(box_name):
		return _item_params_by_box[box_name]
	if _hit_data.has(box_name):
		return _hit_data[box_name]
	var anim: String = str(_hit_boxes.get(box_name, ""))
	if anim != "" and _hit_data.has(anim):
		return _hit_data[anim]
	var cut: String = box_name
	var i := cut.rfind("_ba")
	if i > 0:
		cut = cut.substr(0, i)
		if _hit_data.has(cut):
			return _hit_data[cut]
	return {}

func _on_attack_hit(hit_result: AttackboxManager.HitResult):
	var hd := _resolve_hit_params(hit_result.attackbox_name)
	if hd.is_empty():
		return # 没有这一招的命中数据 -> 什么都不做（不伪造）
	var target: EntityBase = hit_result.target
	if target == null or not is_instance_valid(target):
		return
		# 触地保护：倒地（被打飞落地后躺地/起身前）的目标默认打不到。
		# 必须在最前面拦，否则会“打空气也掉血 + 震屏 + 卡肉”（用户 2026-10-25 报障 a4）。
		# hit 内部虽有"触地保护"分支，但那是拦位移，伤害/震屏早已在外面发生。
		# 追打类招式在 hit_data.json 里给 "otg": 1 放开。
	if int(hd.get("otg", 0)) != 1 and target.is_downed():
		return
	var eff_pos := Vector2.ZERO
	if hit_result.attack_config:
		eff_pos = calculate_intersection(hit_result, hit_result.attack_config.to_dict())
		# 受击状态：hurtType 3=击飞；2=带垂直分量也算击飞（原始 hurt_type 一并保留在 hd）
	var ht: int = HitStateType.LAUNCH if str(hd.get("hit_type", "push")) == "launch" else HitStateType.PUSH
	# is_heavy 来自 hurt_type（0/1 轻 -> stun3/4，2/3 重 -> stun1/2）
	var heavy: bool = int(hd.get("is_heavy", 0)) == 1
	# 击退方向：脱手 Item 命中时用生成瞬间的朝向（飞行物不随施法者转向），
	# 普通框无 _facing 字段 -> 回退当前朝向，行为不变。
	var hit_facing := int(hd.get("_facing", facing_direction))
	# kv_air/zv_air = KiHan 的 powerX2/powerY2（空中版力度，已按"空中无阻力"压低）。
	# ar = 空中阻力：KiHan 底层空中无阻力 -> 0（hit_data 里可逐招覆写）。
	# 引擎 hit 在目标已浮空时自动改用 kv_air/zv_air；地面被击飞则先吃地面版。
	var kv_air := Vector2(float(hd.get("kv_air", 0.0)) * hit_facing, 0.0)
	var zv_air := float(hd.get("zv_air", 0.0))
	var ar := float(hd.get("air_resistance", 0.0))
	# 击退通道（KiHan 模型）：
	# 击飞 -> 空中恒定速度（kv_air），一直滑到落地（空中无阻力不会自己停）
	# 平推 -> 地面定距缓出（地面有摩擦，走到 dist 停下）
	var is_launch := str(hd.get("hit_type", "push")) == "launch"
	# 击退通道（KiHan 模型）：
	# 目标是空中（含被平推打到空中的续击）-> 恒速滑到落地（空中无阻力，不会自己停）
	# 目标在地面且本招是平推 -> 定距缓出（地面有摩擦，走到 dist 停下）
	# 之前只按 is_launch 判断，导致“平推命中已在空中的目标”走了地面定距通道，
	# 滑到 dist 就停住 = 空中突然刹停（用户 2026-10-25 报障）。
	var airborne: bool = target.is_airborne_state()
	var const_speed: bool = is_launch or airborne
	var move_kv := float(hd.get("kv_air", 0.0)) if is_launch else float(hd.get("knockback", 0.0))
	var tdist := -1.0 if const_speed else float(hd.get("dist", -1.0))
	var tdur := float(hd.get("hit_stun", 0.0))
	# 伤害走 hit 自带的 hurt 形参（第 8 位，正数）：由基类统一走
	# change_hp_float（暴击/浮动/伤害数字/受击反馈），不再单独调 change_hp。
	# 导出器把 KiHan 的 dmg_ratex攻击力+dmg_value 算成负值，这里取绝对值。
	var dmg := absf(float(hd.get("damage", 0.0)))
	# 霸体/金刚体目标（body_state > NORMAL）时 hit 会在 if state < body_state: return
	# 直接返回、连伤害一起吞掉。霸体只该免硬直、不该免伤害 -> 这种目标补一次纯伤害结算。
	var armored: bool = target.body_state > EntityBase.BodyState.NORMAL
	target.hit(ht, Vector2(move_kv * hit_facing, 0.0),
		tdur, float(hd.get("zv", 0.0)), false, heavy,
		EntityBase.BodyState.NORMAL, dmg, 10.0, ar, kv_air, zv_air, false,
		tdist, tdist, const_speed)
	if armored and dmg > 0.0:
		target.change_hp(-int(round(dmg)), true)
		# 卡肉/减帧：攻方 attackFreezTimes、受方 hurtFreezTimes（KiHan 原始帧数 / fps）。
		# 两侧是独立维度：攻方冻住自己的动作+位移，受方冻住自己的受击动画+位移。
		# hurt_stop_delay > 0 时受方走引擎的“延迟减帧”（先出命中反馈再冻住）。
	var atk_stop := float(hd.get("hitstop", 0.0))
	if atk_stop > 0.0:
		set_hitstop(atk_stop)
	var hurt_stop := float(hd.get("hurt_stop", 0.0))
	if hurt_stop > 0.0 and target.has_method("set_hitstop"):
		target.set_hitstop(hurt_stop, true, true, float(hd.get("hurt_stop_delay", 0.0)))
	if kihan_debug and (atk_stop > 0.0 or hurt_stop > 0.0):
		print("[KihanDebug] 卡肉 %s | 攻方 %.3fs(%d帧) | 受方 %.3fs(%d帧) | 攻速=%.3f" % [
			hit_result.attackbox_name, atk_stop, int(hd.get("freez_atk", 0)),
			hurt_stop, int(hd.get("freez_hurt", 0)), get_animation_speed_scale()])
			# 相机：KiHan 的 hurt_shake 是【震屏预设 id】(表 config/shakecamera)，
			# 1xx=X轴位移 / 2xx=Y轴位移 / 4xx=Z轴推拉=缩放震动。90059 近战全在 4xx
			# (406/412/417/421 -> 振幅 .10/.15/.20/.25) -> 这个角色是缩放震动，不是位移抖动。
	if camera != null and is_instance_valid(camera):
		var axis := str(hd.get("shake_axis", ""))
		if axis == "z":
			var zi := float(hd.get("zoom_intensity", 0.0))
			var zd := float(hd.get("zoom_duration", 0.0))
			if zi > 0.0 and zd > 0.0:
			# Z 轴震屏 = 相机距离来回推拉（阻尼振荡），不是单向推近
				camera.zoom_oscillate(zi, float(hd.get("zoom_freq", 12.0)), zd,
					float(hd.get("zoom_damping", 12.0)))
		elif axis == "x" or axis == "y":
			var px := float(hd.get("shake_px", 0.0))
			var st := float(hd.get("shake_time", 0.0))
			if px > 0.0:
				camera.shake(px, st)
				# 特效：仅当显式配置了 effect(本工程特效名) 才放；KiHan 的 hurt_eid 是另一套 id 体系
	var eff: String = str(hd.get("effect", ""))
	if eff != "" and effects_container and is_instance_valid(effects_container) and effects_container.has_method("spawn_effect"):
		effects_container.spawn_effect(eff, Vector3(eff_pos.x, position_3d.y, eff_pos.y), hit_facing < 0, {}, self)
		# 全局顿帧：KiHan 的卡肉是整场停（角色 + 相机运镜），不只是两个角色定住。
		# 角色本体已由上面的 set_hitstop 冻结；这里把相机也按住同样的时长
		# （震动/运镜的计时在冻结期不推进，解冻后接着播）。

	var gdur := maxf(atk_stop, hurt_stop)
	if gdur > 0.0:
		GameFeel.freeze(gdur)
		# 脱手 Item 命中确认：通知 item 结束（默认不穿透；触地保护等早退路径
		# 不会走到这里，item 会继续飞 —— 与“倒地目标打不到”一致）。

	var item_ref = hd.get("_item_ref")
	if item_ref != null and is_instance_valid(item_ref):
		item_ref.notify_hit(target)
