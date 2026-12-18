# world_state.gd
extends RefCounted
## 战场状态快照：把整场战斗的可变逻辑状态抓成一段字节，另一端原样装回去。
## 走反射而不是逐字段手写：EntityBase 有二百多个变量，动画与合成子类还各自带状态，手写名单一定漏，
## 漏一个就在下一帧重新分叉。这里按脚本变量把整条继承链上的字段全抓下来。
## 抓不下来的只有三类，本来也不该跨进程搬：对象引用（节点/资源/Callable，另一端对不上号）、
## 从磁盘数据推导的缓存（slide_sequences / animation_frame_data，两端读同一份文件、重算相同）、纯表现层调试画布。
## 每个字段单独编码：一个字段编不出来只丢这一个，整份快照不报废；装回去还能逐字段比对并打出没装上的。

const MAGIC: int = 0x574C4453
const VERSION: int = 1
## 从磁盘推导的缓存：两端内容相同，不搬。

const SKIP_PROPS: Array[String] = [
	"slide_sequences",
	"animation_frame_data",
	"frame_data_path",
	"res_path",
	"entity_data",
	"current_frame_data",
	"attack_configs",
	"info_points_data",
	"_effect_bindings",
	"ultimate_img_scene",
	# 下面这批是 hit_data.json / combat_data.json 的解析结果，进战斗时读盘建好，
	# 两端内容一模一样。一段招式的参数表动辄几十 KB，搬过去纯属白占带宽。
	"_hit_data",
	"_hit_boxes",
	"_item_hit_params",
	"_item_spawns",
	"_item_defs",
	"_item_params_by_box",
	"_combat_data",
	"_chains",
	"_start_anim",
	"_attack_groups",
	"_cancel",
	"_chain_windows",
	"_camera_scripts",
	"_frame_keys_cache",
]
## 这些字段必须在动画面板摆好之后再装。装动画会走一次“把当前帧的数据套上去”，
## 那一步本身会往 processed_frames 里记一笔、把 _last_processed_frame 挪到当前帧。
## 先装后摆，这些游标就被摆动画的动作改写了，两端从此差一帧。
## 帧计时器同理：set_animation_frame 会把 _frame_timer 归零，把 tick 累计值按帧重算。
## 先装后摆等于把“这一帧还剩多少时间”抹掉，之后每帧都比对面晚一点。

const LATE_PROPS: Array[String] = [
	"processed_frames",
	"_last_processed_frame",
	"_last_processed_visual_frame",
	"_last_processed_animation",
	"_processed_effect_frames",
	"_cam_fired",
	"_item_fired",
	"_frame_timer",
	"_lock_frame_timer",
	"_tick_elapsed",
	"_tick_scale_acc",
	"_tick_finished",
	"_tick_active",
	"_tick_paused",
]
## 全局时间状态也要搬：缩放曲线与时停不属于任何实体，但它们乘进 delta，
## 两端哪怕差一点，位移就会越差越远。

const TIME_PROPS: Array[String] = [
	"_scale_ramp_active",
	"_scale_ramp_from",
	"_scale_ramp_to",
	"_scale_ramp_ticks",
	"_scale_ramp_elapsed",
	"_scale_ramp_phase",
	"_scale_ramp_hold_ticks",
	"_scale_ramp_restore_ticks",
	"_ramp_frame",
	"time_stop_active",
	"_time_stop_ticks_left",
]
## 把整场战斗抓成一段字节。digest 一并写入，装完可以直接对账。

static func capture(manager) -> PackedByteArray:
	if manager == null:
		return PackedByteArray()
	var entities: Array = []
	for e in _sorted_entities(manager):
		entities.append(_capture_entity(e))
	var body: Dictionary = {
		"v": VERSION,
		"frame": int(MatchConfig.logic_frame),
		"round": int(MatchConfig.current_round),
		"digest": manager.logic_state_digest(),
		"rng": int(MatchConfig.logic_rng.state),
		"time": _capture_time(),
		"entities": entities,
	}

	var out := PackedByteArray()
	out.append(MAGIC & 0xFF)
	out.append((MAGIC >> 8) & 0xFF)
	out.append((MAGIC >> 16) & 0xFF)
	out.append((MAGIC >> 24) & 0xFF)
	out.append_array(var_to_bytes(body))
	return out

static func _capture_time() -> Dictionary:
	var out: Dictionary = {}
	var tm = _time_manager()
	if tm == null:
		return out
	for prop_name in TIME_PROPS:
		var v = tm.get(prop_name)
		if v == null:
			continue
		out[prop_name] = var_to_bytes(v)
	return out

static func _apply_time(data: Dictionary) -> void:
	var tm = _time_manager()
	if tm == null or data.is_empty():
		return
	for prop_name in data:
		var raw: PackedByteArray = data[prop_name]
		if not raw.is_empty():
			tm.set(prop_name, bytes_to_var(raw))

static func _time_manager():
	var loop = Engine.get_main_loop()
	if loop is SceneTree:
		return (loop as SceneTree).root.get_node_or_null("GlobalTimeManager")
	return null
	## 快照里记的逻辑帧号。发送端必须按它发，不能按“打算抓的那一帧”发：
	## 打上冻结标记到真正抓取之间还隔着几个 tick，帧号可能已经往前挪了一两格，
	## 收端照着旧号对齐就会差一帧，下一帧立刻又分叉。

static func peek_frame(bytes: PackedByteArray) -> int:
	if bytes.size() <= 4:
		return 0
	var body = bytes_to_var(bytes.slice(4))
	if typeof(body) != TYPE_DICTIONARY:
		return 0
	return int(body.get("frame", 0))
	## 实体按名字排序后抓取，两端顺序一致，比对时才好逐条对。

static func _sorted_entities(manager) -> Array:
	var list: Array = []
	for e in manager.get_all_entities():
		if is_instance_valid(e):
			list.append(e)
	list.sort_custom(func(a, b): return String(a.name) < String(b.name))
	return list

static func _capture_entity(e) -> Dictionary:
	var props: Dictionary = {}
	var plist: Array = e.get_property_list()
	for p in plist:
		if (int(p.usage) & PROPERTY_USAGE_SCRIPT_VARIABLE) == 0:
			continue
		var prop_name: String = String(p.name)
		if prop_name in SKIP_PROPS or prop_name.begins_with("debug_"):
			continue
		var v = e.get(prop_name)
		if not _encodable(v):
			continue
		var raw := var_to_bytes(v)
		# var_to_bytes 失败会返回空数组：留空等于“这个字段没抓到”，
		# 装回去时会被跳过，比塞进一份坏数据安全。
		if raw.is_empty():
			continue
		props[prop_name] = raw
	return {
		"name": String(e.name),
		"team": int(e.get_team_id()),
		"type": int(e.entity_type),
		"res_path": String(e.res_path),
		"scene": _scene_path_of(e),
		"props": props,
		"anim": _capture_anim(e),
		"triggers": _capture_triggers(e),
		"hp_max": int(e.hp_max),
	}
	## 动画不在脚本变量里，动画子类的播放器状态（当前帧、暂停）得单独抓。

static func _capture_anim(e) -> Dictionary:
	var node = e.get_animator_node()
	var paused: bool = false
	if node != null:
		if node is AnimatedSprite2D:
			paused = not node.is_playing()
		else:
			var flag = node.get("paused")
			if flag != null:
				paused = bool(flag)
	return {
		"name": String(e.current_animation),
		"frame": int(e.get_current_frame()),
		"speed": float(e.get_animation_speed_scale()),
		"paused": paused,
	}
	## 攻击框的命中记录。键是“出框身份|目标实例号”，目标实例号每个进程都不同，
	## 抓的时候换成目标实体名，装的时候再换成本机的实例号。

static func _capture_triggers(e) -> Dictionary:
	var out: Dictionary = {}
	var mgr = e.attackbox_manager
	if mgr == null or not _has_prop(mgr, "attackboxes"):
		return out
	var names: Dictionary = {}
	for other in _all_entities_of(e):
		names[other.get_instance_id()] = String(other.name)
	for box_id in mgr.attackboxes:
		var box = mgr.attackboxes[box_id]
		if box == null or not _has_prop(box, "instance_triggers"):
			continue
		var table: Dictionary = box.instance_triggers
		if table.is_empty():
			continue
		var keys: Array = []
		for k in table:
			keys.append(_portable_key(String(k), names))
		out[String(box_id)] = keys
	return out

static func _portable_key(key: String, names: Dictionary) -> String:
	var cut: int = key.rfind("|")
	if cut < 0:
		return key
	var head: String = key.substr(0, cut)
	var tail: String = key.substr(cut + 1)
	if tail.is_valid_int():
		var id: int = int(tail)
		if names.has(id):
			return head + "|" + String(names[id])
	return key

static func _all_entities_of(e) -> Array:
	var mgr = e.entity_manager
	if mgr == null:
		return []
	return mgr.get_all_entities()

static func _scene_path_of(e) -> String:
	if e.scene_file_path != "":
		return String(e.scene_file_path)
	return ""
	# 装回
	## 把快照装进当前战场。返回 {ok, frame, digest, missing, extra, failed_props}。
	## ok 为假时并不代表什么都没装：能装的都装了，missing/extra 说明两端的实体集合
	## 对不上，failed_props 说明有字段没装上，这几项都要打日志。

static func apply(manager, bytes: PackedByteArray) -> Dictionary:
	var out: Dictionary = {
		"ok": false,
		"frame": 0,
		"digest": "",
		"missing": [],
		"extra": [],
		"failed_props": [],
	}
	if manager == null or bytes.size() <= 4:
		return out
	var body = bytes_to_var(bytes.slice(4))
	if typeof(body) != TYPE_DICTIONARY:
		push_error("NetWorldState: 快照解析失败")
		return out
	if int(body.get("v", -1)) != VERSION:
		push_error("NetWorldState: 快照版本不符")
		return out
	out["frame"] = int(body.get("frame", 0))
	out["digest"] = String(body.get("digest", ""))
	# 随机流必须一起搬：它不在实体上，但下一次吃随机的判定就靠它对齐。
	if body.has("rng"):
		MatchConfig.logic_rng.state = int(body["rng"])
	_apply_time(body.get("time", {}))

	var wanted: Dictionary = {}
	for item in body.get("entities", []):
		wanted[String(item.get("name", ""))] = item

	var failed: Array = []
	for e in _sorted_entities(manager):
		var id: String = String(e.name)
		if not wanted.has(id):
			out["extra"].append(id)
			continue
		failed.append_array(_apply_entity(e, wanted[id]))
		wanted.erase(id)

	for id in wanted:
	# 本机没有这一号实体：多半是分叉期间多生成了一份。这里不负责补建，
	# 记下来交给上层决定 —— 补建要走异步加载，装不进这一帧。
		out["missing"].append(String(id))

	out["failed_props"] = failed
	out["ok"] = failed.is_empty() and out["missing"].is_empty()
	return out

static func _apply_entity(e, item: Dictionary) -> Array:
	var failed: Array = []
	var props: Dictionary = item.get("props", {})
	var late: Dictionary = {}
	for prop_name in props:
		if prop_name in LATE_PROPS:
			late[prop_name] = props[prop_name]
			continue
		var raw: PackedByteArray = props[prop_name]
		if raw.is_empty():
			continue
		var value = bytes_to_var(raw)
		var current = e.get(prop_name)
		if current == null and not _has_prop(e, String(prop_name)):
			failed.append("%s:字段不存在" % prop_name)
			continue
		var fitted = _fit(current, value)
		e.set(prop_name, fitted)
		# 装完立刻读回来核对，装不上的字段记下来，别等下一帧对账才发现。
	for prop_name in props:
		if prop_name in late:
			continue
		var raw: PackedByteArray = props[prop_name]
		if raw.is_empty():
			continue
		var expect = bytes_to_var(raw)
		var actual = e.get(prop_name)
		if not _same_value(expect, actual):
			failed.append("%s:值不符" % prop_name)
	_apply_anim(e, item.get("anim", {}))
	_apply_triggers(e, item.get("triggers", {}))
	_apply_visuals(e)
	# 帧游标放在最后：摆动画那一步会写它们。
	for prop_name in late:
		var raw: PackedByteArray = late[prop_name]
		if not raw.is_empty():
			e.set(prop_name, _fit(e.get(prop_name), bytes_to_var(raw)))
	return failed
	## 类型化数组（Array[bool] 这类）装回去要按原类型重建，直接塞无类型 Array
	## 会被 set 拒掉，而且不报错，只是没装上。

static func _fit(current, incoming):
	if incoming is Array and current is Array:
		var builtin: int = current.get_typed_builtin()
		if builtin == TYPE_NIL:
			return incoming
		var script = current.get_typed_script()
		var class_name_str: String = current.get_typed_class_name()
		return Array(incoming, builtin, class_name_str, script)
	return incoming

static func _same_value(a, b) -> bool:
	if a is float and b is float:
		return is_equal_approx(a, b)
	if a is Array and b is Array:
		if a.size() != b.size():
			return false
		for i in a.size():
			if not _same_value(a[i], b[i]):
				return false
		return true
	if a is Dictionary and b is Dictionary:
		if a.size() != b.size():
			return false
		for k in a:
			if not b.has(k) or not _same_value(a[k], b[k]):
				return false
		return true
	return a == b

static func _has_prop(obj, prop_name: String) -> bool:
	for p in obj.get_property_list():
		if String(p.name) == prop_name:
			return true
	return false

static func _apply_anim(e, anim: Dictionary) -> void:
	var anim_name: String = String(anim.get("name", ""))
	if anim_name == "":
		return
	var node = e.get_animator_node()
	if node == null:
		return
	var want_frame: int = int(anim.get("frame", 0))
	var current_name: String = ""
	var cur = node.get("animation")
	if cur != null:
		current_name = String(cur)
	if current_name != anim_name:
	# 直接切动画名，不走 play_animation：那条路会重放第 0 帧的帧事件、
	# 重开攻击框、重置滑步序列，等于把搬过来的状态又洗一遍。
		if node is AnimatedSprite2D:
			node.animation = anim_name
		e.current_animation = anim_name
	e.set_animation_frame(want_frame)
	if node is AnimatedSprite2D:
		if bool(anim.get("paused", false)):
			node.pause()
		else:
			node.play()
			node.frame = want_frame
			## 命中记录装回去：键里的实体名换回本机实例号，对不上的保留原名（等于无效记录）。

static func _apply_triggers(e, triggers: Dictionary) -> void:
	var mgr = e.attackbox_manager
	if mgr == null or not _has_prop(mgr, "attackboxes"):
		return
	var ids: Dictionary = {}
	for other in _all_entities_of(e):
		ids[String(other.name)] = other.get_instance_id()
	for box_id in triggers:
		if not mgr.attackboxes.has(box_id):
			continue
		var box = mgr.attackboxes[box_id]
		if box == null or not _has_prop(box, "instance_triggers"):
			continue
		box.instance_triggers.clear()
		for key in triggers[box_id]:
			box.instance_triggers[_local_key(String(key), ids)] = true

static func _local_key(key: String, ids: Dictionary) -> String:
	var cut: int = key.rfind("|")
	if cut < 0:
		return key
	var head: String = key.substr(0, cut)
	var tail: String = key.substr(cut + 1)
	if ids.has(tail):
		return head + "|" + str(int(ids[tail]))
	return key
	## 状态搬完，界面上的血条、朝向、深度位置都得跟着重算一遍，
	## 否则逻辑对了、画面还停在旧位置，看起来仍然是“瞬移”。

static func _apply_visuals(e) -> void:
	e.position = Vector2(e.position_3d.x, e.position_3d.y - e.position_3d.z)
	if e.visuals_node:
		e.visuals_node.scale.x = absf(e.visuals_node.scale.x) * e.facing_direction
	if e.hp_red:
		e.hp_red.value = e.hp
	if e.hp_bar is Range:
		e.hp_bar.value = e.hp
	if e.get_animator_node():
		e.apply_frame_data_forced(e.current_animation, e.get_current_frame())
		# 编码能力判断
		## 只收纯数据类型。对象（节点、资源）与 Callable 一律不收：
		## var_to_bytes 编不动它们，硬塞会让整份快照报废。

static func _encodable(v, depth: int = 0) -> bool:
	if depth > 6:
		return false
	match typeof(v):
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING, TYPE_STRING_NAME, \
		TYPE_VECTOR2, TYPE_VECTOR2I, TYPE_VECTOR3, TYPE_VECTOR3I, TYPE_RECT2, \
		TYPE_RECT2I, TYPE_COLOR, TYPE_NODE_PATH, TYPE_TRANSFORM2D, TYPE_TRANSFORM3D, \
		TYPE_PACKED_BYTE_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, \
		TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY, TYPE_PACKED_STRING_ARRAY, \
		TYPE_PACKED_VECTOR2_ARRAY, TYPE_PACKED_VECTOR3_ARRAY, TYPE_PACKED_COLOR_ARRAY:
			return true
		TYPE_ARRAY:
			for item in v:
				if not _encodable(item, depth + 1):
					return false
			return true
		TYPE_DICTIONARY:
			for k in v:
				if not _encodable(k, depth + 1) or not _encodable(v[k], depth + 1):
					return false
			return true
	return false
