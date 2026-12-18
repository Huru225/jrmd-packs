extends Control

var text_arr = []
var speed_arr = []
var name_arr = []
var opt_arr = []
var dialog_index
var talks: Array
var back_cycle: bool
var is_new_talk: bool
var new_talk: String
var is_talk_over: bool
var is_opt_p: bool

@onready var _dialog_box = $DialogBox
@onready var _text_label = $DialogBox/ContentContainer/Text
@onready var _name_label = $DialogBox/ContentContainer/Name
@onready var _opt_container = $DialogBox/ContentContainer/Option/Button
@onready var _background = $DialogBox/Background
@onready var _content_container = $DialogBox/ContentContainer
@onready var _opt_background = $DialogBox/ContentContainer/Option/Background
# 角色系统尚未实现：立绘要等 Live2D / Spine 接入，别用图片缩放位移硬凑。
## 要加载的对话脚本。换文件在 Inspector 里点一下就行，不用改代码。

@export_file("*.txt") var script_path: String = "res://plugins/talk/event/naruto_test.txt"
## 角色 .tres 的默认目录。CL 的快速通道走这里。

const CHAR_DIR := "res://plugins/talk/characters/"
## 立绘层（talk.tscn 的 PortraitLayer，排在 DialogBox 之前，好被对话框盖住下半身）

@onready var _portraits: TalkPortraits = $PortraitLayer
## 已加载的角色：resolved_id -> TalkCharacter。跨 talk_start 保留，重复 CL 直接命中。

var _character_cache: Dictionary = {}
## 每行的发言人角色 id，与 text_arr / name_arr 同下标对齐。空串 = 无身份，只是显示名。

var _speaker_arr: Array = []
## 开发期诊断用：已经警告过的“忘了写 CE”，避免每句话都刷一遍

var _warned_missing_ce: Dictionary = {}

func _ready() -> void:
	talks  = read_txt_file_arr(script_path)
	_dialog_box.visible = false

func talk_start(name: String):
	_load_header()
	solve_dialog(name)
	# 开场动画：Background 纵向拉伸 0->1，再显示内容
	_dialog_box.visible = true
	_background.scale.y = 0.0
	_content_container.visible = false
	var tween = create_tween()
	tween.tween_property(_background, "scale:y", 1.0, 0.25)
	await tween.finished
	_content_container.visible = true
	talk_cycle()

func _open_dialog_box() -> void:
	talk_start("c")

func talk_cycle():
	is_talk_over = false
	while not is_talk_over:
		await do_talk()
		if not is_new_talk:
			is_talk_over = true
			dialog_index = 0
			# 关闭动画：先隐内容，再收回 Background
			_content_container.visible = false
			var tween = create_tween()
			tween.tween_property(_background, "scale:y", 0.0, 0.15)
			await tween.finished
			_dialog_box.visible = false

func do_talk():
	for i in text_arr.size():
		dialog_index = i

		back_cycle = false
		is_new_talk = false

		await show_text()
		if back_cycle:
			if is_new_talk:
				solve_dialog(new_talk)
			break

func talk_event(event: String):
	var event_s = event.split(";")
	if event_s[0] == "talk":
		back_cycle = true
		is_new_talk = true
		new_talk = event_s[1]
	elif event_s[0] == "back":
		back_cycle = true

func makebutton(style: String):
	var i: int = 0
	var button_index: int = 0
	var in_kuohao: bool = false
	var button_data: String
	var button_data_s: Array
	opt_arr = []
	while i < style.length():
		if style[i] == "(":
			in_kuohao = true
			button_data = ""
			button_index += 1
		elif style[i] == ")":
			in_kuohao = false
			button_data_s = button_data.split(",")
			var btn = RichTextLabel.new()
			btn.name = str(opt_arr.size())
			btn.bbcode_enabled = true
			btn.text = "[center]" + button_data_s[0] + "[/center]"
			btn.mouse_filter = Control.MOUSE_FILTER_PASS
			var parent = _opt_container
			var btn_h = 36
			var gap = 0
			var bottom_margin = -80
			var count = opt_arr.size()
			btn.size = Vector2(parent.size.x - 8, btn_h)
			btn.position = Vector2(4, _dialog_box.size.y - bottom_margin - count * (btn_h + gap))
			btn.add_theme_font_size_override("normal_font_size", 20)
			var idx = opt_arr.size()
			btn.gui_input.connect(func(event):
				if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and not event.pressed:
					_on_opt_pressed(idx))
			btn.mouse_entered.connect(func(): btn.modulate = Color(0.8, 0.8, 0.8))
			btn.mouse_exited.connect(func(): btn.modulate = Color.WHITE)
			parent.add_child(btn)
			opt_arr.append(button_data_s[1])
		else:
			button_data += style[i]
		i += 1
		# 选项区域展开动画：高度与按钮数量成正比
	_opt_background.visible = true
	var btn_h = 36
	var gap = 0
	var count = opt_arr.size()
	var needed_h = count * btn_h + max(0, count - 1) * gap + 16 # 16px 上下留白
	var full_h = _opt_background.size.y
	var target_scale = clampf(needed_h / max(full_h, 1.0), 0.0, 1.0)
	_opt_background.pivot_offset.y = full_h # 底部 pivot，向上展开
	_opt_background.scale.y = 0.0
	var ot = create_tween()
	ot.tween_property(_opt_background, "scale:y", target_scale, 0.15)
	await ot.finished
	_opt_container.visible = true
	is_opt_p = false
	while not is_opt_p:
		await get_tree().process_frame
		# 选项区域收起动画

	_opt_container.visible = false
	_opt_background.pivot_offset.y = _opt_background.size.y
	var ct = create_tween()
	ct.tween_property(_opt_background, "scale:y", 0.0, 0.1)
	await ct.finished
	_opt_background.visible = false

func set_value(key: String, val: String):
	SaveManager.player_data_talk_data_set(key, val)

func compare(exp: String):
	var parts := exp.split("#", false, 1)
	if parts.size() != 2:
		return
	var event_key := parts[1].strip_edges()
	var raw = parts[0].strip_edges()
	var expr_str = raw.trim_prefix("${").trim_suffix("}")
	var flag = SaveManager.eval_godot_expr(expr_str)
	if flag:
		talk_event(event_key)

func solve_dialog(name: String):
	var talk = extract_nested_tags(talks, "<"+name+">", "</"+name+">")
	var now_name = "???"
	var now_speaker = ""

	text_arr = []
	speed_arr = []
	name_arr = []
	_speaker_arr = []

	for i in talk.size():
		var raw: String = talk[i]
		# 空行直接跳过 —— 否则下面取 raw[0] 会越界崩掉
		if raw.strip_edges() == "":
			continue
		if raw[0] == "@":
			var who := _parse_speaker_line(raw.substr(1))
			now_name = who["name"]
			now_speaker = who["id"]
		else:
			var line = raw
			var base_speed = 0.1
			var speed = base_speed
			if line.length() > 2 and line[1] == "[":
				var end = line.find("]", 2)
				if end > -1:
					var inner = line.substr(2, end - 2)
					# 方括号内首个 = 之前含 : 则视为指令参数，否则是 BBCode
					var eq_pos = inner.find("=")
					if eq_pos > -1 and inner.substr(0, eq_pos).contains(":"):
						var params = inner.split(",")
						for p in params:
							var kv = p.strip_edges().split("=", false, 1)
							if kv.size() == 2:
								match kv[0].strip_edges().split(":")[1].strip_edges():
									"speed": speed = base_speed / float(kv[1].strip_edges())
						line = line[0] + line.substr(end + 1)
			text_arr.push_back(line)
			speed_arr.push_back(speed)
			name_arr.push_back(now_name)
			_speaker_arr.push_back(now_speaker)
	text_arr.push_back("6")

func read_txt_file(path: String) -> String:
# 检查文件是否存在
	if FileAccess.file_exists(path):
	# 打开文件（自动关闭）
		var file = FileAccess.open(path, FileAccess.READ)
		# 读取全部内容
		var content = file.get_as_text()
		return content
	else:
		push_error("文件不存在: " + path)
		return ""
func read_txt_file_arr(path: String) -> Array:
	var text_content = read_txt_file(path)
	var lines_array = text_content.split("\n")
	return lines_array
func extract_nested_tags(array: Array, start_tag: String, end_tag: String) -> Array:
	var result = []
	var depth = 0
	var recording = false

	for item in array:
		if item == start_tag:
			depth += 1
			recording = true
			continue
		elif item == end_tag:
			depth -= 1
			if depth == 0:
				recording = false
				break

		if recording && depth == 1:
			result.append(item)

	return result
func close_opt():
	for btn in _opt_container.get_children():
		btn.queue_free()

func show_text():
	var text: String = text_arr[dialog_index]
	if text[text.length()-1] == "\r":
		text[text.length()-1] = ""
	if text[0] == "A":
		text = SaveManager.replace_talk(text.substr(1))
		var speed: float = speed_arr[dialog_index]
		# 扫描句中 [cmd:...] 变速标记

		var speed_markers = [] # [{pos: int, multiplier: float}]
		var scan_i = 0
		var removed = 0
		while true:
			var ms = text.find("[cmd:", scan_i)
			if ms == -1: break
			var me = text.find("]", ms)
			if me == -1: break

			var param_str = text.substr(ms + 5, me - ms - 5)
			var adj_pos = ms - removed
			var marker_len = me - ms + 1
			removed += marker_len

			var kv_parts = param_str.split(",")
			for kv in kv_parts:
				var pair = kv.strip_edges().split("=", false, 1)
				if pair.size() == 2 and pair[0].strip_edges() == "speed":
					speed_markers.append({"pos": adj_pos, "multiplier": float(pair[1].strip_edges())})

			text = text.erase(ms, marker_len)
			scan_i = ms

		for m in speed_markers:
			m.used = false

		_name_label.text = name_arr[dialog_index]
		# 谁说话谁变亮、谁到最前；位置完全不动
		var spk := _speaker_at(dialog_index)
		if spk != "" and not _portraits.has_char(spk) and not _warned_missing_ce.has(spk):
			_warned_missing_ce[spk] = true
			push_warning("Talk: “%s”正在说话但不在场上 —— 可能忘了写 CE%s" % [spk, spk])
		_portraits.set_speaker(spk)

		close_opt()
		# 先设文本再重置比例

		_text_label.text = text
		_text_label.visible_ratio = 0.0

		var cur_speed = speed
		# 等待一帧，确保首帧 delta 从干净的 process 帧开始
		await get_tree().process_frame
		# 按字符数推进，保证同一 speed 下不同长度的文字字出现频率一致
		var text_len = text.length()
		var revealed_chars = 0.0
		while revealed_chars < text_len:
		# 检查是否需要变速（[cmd:speed=X] 表示加速 X 倍）
			for m in speed_markers:
				if not m.used and revealed_chars >= m.pos:
					cur_speed /= m.multiplier
					m.used = true
			revealed_chars += get_process_delta_time() / cur_speed
			_text_label.visible_ratio = minf(revealed_chars / text_len, 1.0)
			if Input.is_action_just_pressed("skip"):
				_text_label.visible_ratio = 1.0
				break
			await get_tree().process_frame

		if not text_arr[dialog_index + 1][0] == "B":
			await wait_for_not_key_pressed("skip")
			await wait_for_key_pressed("skip")
			await wait_for_not_key_pressed("skip")
	elif text[0] == "C":
		await run_char_command(text)
	elif text[0] == "#":
		await talk_event(text.substr(1))
	elif text[0] == "B":
		await makebutton(text.substr(1))
		close_opt()
	elif text[0] == "S":
		text = text.substr(1)
		var parts = text.split("=", false, 1)
		# 检查分割后的结果是否合法
		if parts.size() == 2:
		# 提取键和值，并去除首尾空格
			var key = parts[0].strip_edges()
			var value = parts[1].strip_edges()

			await set_value(key, value)

			print("字段名:", key) # 输出: 字段名:ABC
			print("值:", value) # 输出: 值:mm
		else:
			print("格式错误：字符串缺少等号分隔符")
	elif text[0] == "?":
		compare(text.substr(1))

func wait_for_key_pressed(action: String):
	while not Input.is_action_just_pressed(action):
		await get_tree().process_frame # 等待下一帧
func wait_for_not_key_pressed(action: String):
	while Input.is_action_just_pressed(action):
		await get_tree().process_frame # 等待下一帧

func _on_opt_pressed(idx: int) -> void:
	talk_event(opt_arr[idx])
	is_opt_p = true
	# 角色系统
	# 立绘与角色系统未实现，本处只解析文本与分支。
	# 加载
	## 执行对话文件头部的全局声明（第一个 <段落> 之前的 CL 行）。
	## 这些行不在 solve_dialog 的解析范围内，所以必须单独先跑一遍。

func _load_header() -> void:
	for line in talks:
		var l := String(line).strip_edges()
		if l == "":
			continue
		if l.begins_with("<"):
			break
		if l.begins_with("CL"):
			_cmd_cl(l.substr(2))
			## CL 的角色引用解析，三级回退：
			## (1) 显式路径 -> (2) characters/<名>.tres -> (3) 扫目录逐个 load 比对 id -> (4) 失败返回 null
			##
			## (2) 的快速通道必须保留：load 一个 .tres 会连带加载它引用的所有立绘贴图，
			## 纯靠 (3) 扫目录等于每次把目录里全部角色的图都读一遍。

func _load_character(ref: String) -> TalkCharacter:
# (1) 显式路径（角色文件不在 characters/ 目录时的逃生口）
	if ref.contains("/") or ref.ends_with(".tres"):
		var direct := _try_load(ref)
		if direct != null:
			return direct
			# (2) characters/<名>.tres

	var fast := _try_load(CHAR_DIR + ref + ".tres")
	if fast != null:
		return fast
		# (3) 扫目录，按 .tres 里的 id 匹配

	var dir := DirAccess.open(CHAR_DIR)
	if dir != null:
		for f in dir.get_files():
		# 导出版列出的是 xxx.tres.remap，必须剥掉后缀
			var fn := String(f).trim_suffix(".remap")
			if not fn.ends_with(".tres"):
				continue
			var res := _try_load(CHAR_DIR + fn)
			if res != null and res.id == ref:
				return res
	return null

func _try_load(path: String) -> TalkCharacter:
	if path == "" or not ResourceLoader.exists(path):
		return null
	var res: Resource = load(path)
	if res is TalkCharacter:
		return res as TalkCharacter
	return null
	## 在角色表里找角色。cache 键（resolved_id）和 .tres 里的 id 都能命中。

func _find_character(ref: String) -> TalkCharacter:
	var r := ref.strip_edges()
	if r == "":
		return null
	if _character_cache.has(r):
		return _character_cache[r]
	for k in _character_cache:
		var c: TalkCharacter = _character_cache[k]
		if c != null and c.id == r:
			return c
	return null

func _cache_character(c: TalkCharacter) -> void:
	if c == null:
		return
	var rid := c.resolved_id()
	if rid == "":
		push_error("Talk: 角色 .tres 既没有 id 也没有文件名，无法寻址")
		return
	_character_cache[rid] = c
	if c.id != "":
		_character_cache[c.id] = c

func _cmd_cl(arg: String) -> void:
	for part in arg.split(","):
		var ref := String(part).strip_edges()
		if ref == "":
			continue
		var c := _load_character(ref)
		if c == null:
		# CL 是作者的显式声明，加载失败必须报错，不能静默
			push_error("Talk: CL 加载角色失败 ——“%s”（找过该路径、%s%s.tres、以及目录内按 id 匹配）" % [ref, CHAR_DIR, ref])
			continue
		_cache_character(c)
		# @ 一词多态
		## @村长 -> 命中角色表，身份 = 村长，显示名取 .tres 的 display_name；
		## @村长|??? 或 @村长,??? -> 命中角色表，显示名覆盖为 ???；
		## @系统 / @[color=gray]无良的旁白[/color] 查不中 -> 整行原文当纯显示名，不动身份。
		## 分隔符只能用 | 或 ,：# 与 [color=#ff0000] 冲突，: 与 [url=] 冲突。
		## 逗号只在左边那截能解析成角色时才当分隔符，所以 @[color=red]甲, 乙[/color] 不会被误拆。
		## 显示名原样交给 bbcode_enabled 的 RichTextLabel，BBCode 全程可用。

func _parse_speaker_line(s: String) -> Dictionary:
	var raw := s
	var cut := raw.find("|")
	if cut < 0:
		var comma := raw.find(",")
		if comma >= 0 and _find_character(raw.substr(0, comma)) != null:
			cut = comma

	var ref := raw if cut < 0 else raw.substr(0, cut)
	var override := "" if cut < 0 else raw.substr(cut + 1)

	var chara := _find_character(ref)
	if chara != null:
		return {
			"id": chara.resolved_id(),
			"name": override if override != "" else chara.display_name,
			"chara": chara,
		}
		# 查不中 —— 这是正常路径（@系统、@???、BBCode 旁白都走这里），不报错。
		# 但如果 characters/ 里文件确实存在，多半是忘了在头部写 CL，给个明确提示。

	var trimmed := ref.strip_edges()
	if trimmed != "" and ResourceLoader.exists(CHAR_DIR + trimmed + ".tres"):
		push_warning("Talk: @%s 没命中角色表，但 %s%s.tres 存在 —— 可能忘了在对话文件头部写 CL%s" % [trimmed, CHAR_DIR, trimmed, trimmed])
	return {"id": "", "name": raw, "chara": null}

func _speaker_at(i: int) -> String:
	if i >= 0 and i < _speaker_arr.size():
		return String(_speaker_arr[i])
	return ""
	# C 指令族
	## L = Load CL角色[,角色...] 加载角色（写在对话文件头部）
	## E = Enter CE角色[,立绘名][,k=v...] 入场
	## X = eXit CX角色 | CX* 退场 / 清空全部
	## P = Pose CP角色[,立绘名] 换立绘（直接换图，无过渡）
	## M = Modulate CM角色[,颜色] 设固有色调

func run_char_command(line: String) -> void:
	var op := line.substr(1, 1)
	var arg := line.substr(2)
	match op:
		"L":
			_cmd_cl(arg)
		"E":
			await _cmd_enter(arg)
		"X":
			await _cmd_exit(arg)
		"P":
			_cmd_pose(arg)
		"M":
			_cmd_modulate(arg)
		_:
			push_error("Talk: 未知角色指令“C%s”（%s）" % [op, line])
			## 参数规则：第一段是角色；第二段不含 = 则是立绘名（可省略）；之后全是 key=value。
			## 这样“省略立绘名”和“指定参数”永不相撞 —— 位置必须写 spot=left 而不是裸词。

func parse_char_args(s: String) -> Dictionary:
	var segs := s.split(",")
	var d := {"ref": "", "portrait": "", "opts": {}}
	if segs.is_empty():
		return d
	d["ref"] = String(segs[0]).strip_edges()
	var i := 1
	if i < segs.size():
		var seg := String(segs[i]).strip_edges()
		if seg != "" and not seg.contains("="):
			d["portrait"] = seg
			i += 1
	var opts: Dictionary = d["opts"]
	while i < segs.size():
		var kv := String(segs[i]).split("=", true, 1)
		if kv.size() == 2:
			opts[kv[0].strip_edges()] = kv[1].strip_edges()
		i += 1
	return d
	## 多个角色用 | 分隔 = 同时入场（等全部 tween）；分多行写则是串行等待。
	## wait=false 时不等动画播完 —— 立绘还在滑入，下一句就已经开始说。

func _cmd_enter(arg: String) -> void:
	var tws: Array = []
	var need_wait := false
	for spec in arg.split("|"):
		if String(spec).strip_edges() == "":
			continue
		var p := parse_char_args(String(spec))
		var chara := _find_character(p["ref"])
		if chara == null:
		# CE 是显式声明，找不到角色必须报错（静默失败会让整场戏没立绘还查不出原因）
			push_error("Talk: CE 找不到角色“%s”" % p["ref"])
			continue
		var opts: Dictionary = p["opts"]
		var tw := _portraits.enter(chara, p["portrait"], opts)
		if tw != null:
			tws.append(tw)
		if _opt_bool(opts, "wait", true):
			need_wait = true
	if need_wait:
		await _await_tweens(tws)

func _cmd_exit(arg: String) -> void:
	var a := arg.strip_edges()
	var tws: Array = []
	var need_wait := false
	if a == "" or a == "*":
		tws = _portraits.clear_all({}) # CX* = 清空全部立绘
		need_wait = true
	else:
		for spec in a.split("|"):
			if String(spec).strip_edges() == "":
				continue
			var p := parse_char_args(String(spec))
			var chara := _find_character(p["ref"])
			if chara == null:
				push_error("Talk: CX 找不到角色“%s”" % p["ref"])
				continue
			var opts: Dictionary = p["opts"]
			var tw := _portraits.exit_char(chara, opts)
			if tw != null:
				tws.append(tw)
			if _opt_bool(opts, "wait", true):
				need_wait = true
	if need_wait:
		await _await_tweens(tws)

func _cmd_pose(arg: String) -> void:
	var p := parse_char_args(arg)
	var chara := _find_character(p["ref"])
	if chara == null:
		push_error("Talk: CP 找不到角色“%s”" % p["ref"])
		return
	if p["portrait"] == "":
		push_error("Talk: CP 必须指定立绘名 —— CP角色,立绘名")
		return
	_portraits.set_portrait(chara, p["portrait"])
	## CM角色 -> 恢复默认白
	## CM角色,#ff0000 -> 十六进制
	## CM角色,0.7,0.8,1.0 -> RGB 分量
	##
	## 这是固有色调，与发言状态的明暗相乘，所以调了色调也不会破坏“谁说话谁变亮”。

func _cmd_modulate(arg: String) -> void:
	var segs := arg.split(",")
	if segs.is_empty():
		return
	var chara := _find_character(String(segs[0]))
	if chara == null:
		push_error("Talk: CM 找不到角色“%s”" % segs[0])
		return
	if segs.size() == 1:
		_portraits.set_tint(chara, Color.WHITE)
	elif segs.size() == 2:
		_portraits.set_tint(chara, Color(String(segs[1]).strip_edges()))
	elif segs.size() >= 4:
		_portraits.set_tint(chara, Color(float(segs[1]), float(segs[2]), float(segs[3])))
	else:
		push_error("Talk: CM 参数无法解析 ——“%s”" % arg)
		## 读 opts 里的布尔值（脚本里写的是字符串）

func _opt_bool(opts: Dictionary, key: String, fallback: bool) -> bool:
	if not opts.has(key):
		return fallback
	var v = opts[key]
	if v is bool:
		return v
	var s := String(v).strip_edges().to_lower()
	if s in ["false", "0", "no", "off"]:
		return false
	if s in ["true", "1", "yes", "on"]:
		return true
	return fallback
	## 依次等一批 tween 播完。
	## 必须先判断 is_running 再 await —— 已经跑完的 tween 不会再发 finished，直接 await 会永久挂住。

func _await_tweens(tws: Array) -> void:
	for t in tws:
		var tw: Tween = t
		if tw != null and tw.is_valid() and tw.is_running():
			await tw.finished
