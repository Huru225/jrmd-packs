extends Control
class_name TalkPortraits
## Talk 立绘层，挂在 talk.tscn 的 PortraitLayer（排在 DialogBox 之前，让对话框盖住下半身）。
## 只管节点管理、自动布局让位、五个过渡、明暗、层级；角色数据与脚本解析在 talk.gd。
## 位置按当前在场集合算：成员变动全组重算并平滑让位，换发言人只改明暗不动位置；左右场独立计算。
## 明暗 = 固有 tint x 发言状态，脚本改 tint 不会破坏“谁说话谁亮”。
## 运行时状态只存 _slots，绝不写回 .tres：Resource 是共享单例，写回会污染编辑器资源。
# 过渡模式（五个独立枚举，互不共用）
## 入场方式。当前只有 slide（从屏幕外减速滑入）。

enum EnterMode { SLIDE }
## 退场方式。当前只有 slide（沿入场侧加速滑出，恰好是入场 slide 的时间反演）。
enum ExitMode { SLIDE }
## 让位方式。当前只有 slide（已在场的角色滑到新位置）。
enum RelayoutMode { SLIDE }
## 非发言 -> 发言。当前只有 fade（modulate 渐变到发言态）。
enum SpeakOnMode { FADE }
## 发言 -> 非发言。当前只有 fade（modulate 渐变到非发言态）。
enum SpeakOffMode { FADE }
## 立绘底边对齐到哪里。
##
## 本作立绘是半身/胸像，所以默认用 DIALOG_TOP —— 贴屏幕底会让对话框盖掉大半个
## 身子，只剩个脑袋露在外面。全身立绘才用 SCREEN_BOTTOM。

enum BottomAlign {
	SCREEN_BOTTOM, ## 贴屏幕底部。对话关闭后立绘常驻时不会悬空。
	DIALOG_TOP, ## 贴对话框上沿。对话框显隐时会自动重新对齐。
}

@export_group("布局")
## 左场基准中心（归一化坐标 -1…+1，即屏幕左右边缘）。
@export_range(-1.0, 0.0, 0.01) var left_center: float = -0.7
## 右场基准中心。与左场镜像对称。
@export_range(0.0, 1.0, 0.01) var right_center: float = 0.7
## 加入第 2 个角色时增加的跨度。
@export_range(0.0, 1.0, 0.005) var span_step_base: float = 0.20
## 之后每次加入的增量按此比例递减。收敛上限 = base / (1 - decay)。
## 想复现“n=2 跨度 0.20、n=3 跨度 0.24”这组数字，把 decay 调成 0.2。
@export_range(0.0, 0.95, 0.05) var span_step_decay: float = 0.35
## 立绘底边吸附到哪里。立绘是半身像就用 DIALOG_TOP。
@export var bottom_align: BottomAlign = BottomAlign.DIALOG_TOP
## 对话框节点路径（相对本节点）。DIALOG_TOP 模式靠它取上沿。
@export var dialog_box_path: NodePath = ^"../DialogBox"
## 底边的留白（像素）。SCREEN_BOTTOM 时是“离屏幕底多少”，
## DIALOG_TOP 时是“高出对话框上沿多少”（想藏一点在对话框后面就填负数）。
@export var bottom_margin: float = 0.0
## 最靠边的立绘距屏幕边缘的留白（像素）。组内摆好后如果最外侧出画，整组会平移回来。
## 0 = 允许贴边。想让立绘离边远一点就调大。
@export var edge_margin: float = 0.0
## 全局立绘缩放倍率，乘在角色 scale 与立绘 scale 之上。改一处所有角色一起变。
@export var global_scale: float = 1.0
## 入场起点在屏幕外再往外推多少（像素），保证立绘完全出画。
@export var offstage_margin: float = 40.0

@export_group("过渡模式")
@export var enter_mode: EnterMode = EnterMode.SLIDE
@export var exit_mode: ExitMode = ExitMode.SLIDE
@export var relayout_mode: RelayoutMode = RelayoutMode.SLIDE
@export var speak_on_mode: SpeakOnMode = SpeakOnMode.FADE
@export var speak_off_mode: SpeakOffMode = SpeakOffMode.FADE

@export_group("入场")
## 入场时长与曲线。默认纯减速（逐渐减速滑到目标位置）。
## 想要冲过头的回弹感，把 trans 换成 TRANS_BACK。
@export var enter_duration: float = 0.40
@export var enter_trans: Tween.TransitionType = Tween.TRANS_CUBIC
@export var enter_ease: Tween.EaseType = Tween.EASE_OUT

@export_group("退场")
## 退场时长与曲线。默认纯加速（由慢到快滑出屏幕外）。
## 注意：退场是它自己的实现，不引用入场模式 —— 改了入场默认模式，退场不会跟着变。
@export var exit_duration: float = 0.40
@export var exit_trans: Tween.TransitionType = Tween.TRANS_CUBIC
@export var exit_ease: Tween.EaseType = Tween.EASE_IN

@export_group("让位")
## 让位时长与曲线。单独立出来是为了能调得比入场更慢更柔和，避免画面跳动。
@export var relayout_duration: float = 0.45
@export var relayout_trans: Tween.TransitionType = Tween.TRANS_CUBIC
@export var relayout_ease: Tween.EaseType = Tween.EASE_IN_OUT

@export_group("发言态")
## 变亮（非发言 -> 发言）与变暗（发言 -> 非发言）各自独立，可以调出不对称手感
## —— 比如变暗慢一点留余韵、变亮干脆一点。
@export var speak_on_duration: float = 0.12
@export var speak_on_trans: Tween.TransitionType = Tween.TRANS_SINE
@export var speak_on_ease: Tween.EaseType = Tween.EASE_OUT

@export var speak_off_duration: float = 0.12
@export var speak_off_trans: Tween.TransitionType = Tween.TRANS_SINE
@export var speak_off_ease: Tween.EaseType = Tween.EASE_OUT

@export_group("明暗")
## 非发言态。默认变暗而不是半透明。
## 想改成半透明就把 alpha 拉低：Color(1, 1, 1, 0.5)。
@export var mod_dim: Color = Color(0.55, 0.55, 0.55, 1.0)
## 发言态。
@export var mod_speak: Color = Color(1, 1, 1, 1.0)
# 运行时状态（绝不写回 .tres）
## char_id -> slot Dictionary，见 _make_slot

var _slots: Dictionary = {}
## 入场顺序计数器，决定组内从左到右的排序
var _seq: int = 0

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	resized.connect(_snap_all)
	# 对话框显隐也要重新对齐 —— DIALOG_TOP 模式下底边跟着对话框上沿走
	var box := get_node_or_null(dialog_box_path) as Control
	if box != null and not box.visibility_changed.is_connected(_snap_all):
		box.visibility_changed.connect(_snap_all)
		## 窗口尺寸或对话框显隐变化时，把所有立绘直接摆到新位置（不做动画）

func _snap_all() -> void:
	if _slots.is_empty():
		return
	var targets := _compute_layout()
	for id in targets:
		var slot: Dictionary = _slots[id]
		slot.node.position = Vector2(targets[id], _bottom_y())
		# 对外接口（talk.gd 调用这些）
		## 角色入场。已在场的角色再次 enter 即“重新入场”（重播入场动画，可顺带换立绘/换边）。
		## 返回本次入场的位置 tween（没动画时返回 null），调用方按 wait 决定是否 await。

func enter(chara: TalkCharacter, pname: String, opts: Dictionary) -> Tween:
	if chara == null:
		push_error("Talk: enter() 收到空角色")
		return null
	var id := chara.resolved_id()
	var is_new := not _slots.has(id)
	var slot: Dictionary
	if is_new:
		slot = _make_slot(chara, _seq)
		_seq += 1
		_slots[id] = slot
	else:
		slot = _slots[id]
		slot.chara = chara

	if not _apply_portrait(slot, pname):
	# 找不到立绘：新节点直接撤掉，不要留个空壳
		if is_new:
			_slots.erase(id)
			slot.node.queue_free()
		return null
		# 场：不写 spot= 时，新角色默认左场；已在场的保留原场

	if opts.has("spot"):
		slot.spot = String(opts["spot"])
		# 入场不改明暗 —— 一开始就是非发言态的值（起点在屏幕外，本来也看不见）

	slot.speaking = false
	_apply_modulate(slot, true)
	# 重排：别人让位，自己从屏幕外进来

	var targets := _compute_layout()
	for other_id in targets:
		if other_id == id:
			continue
		_relayout_to(_slots[other_id], targets[other_id])

	var from := String(opts.get("from", "left" if targets[id] < size.x * 0.5 else "right"))
	slot.entered_from = from
	slot.node.position = Vector2(_offscreen_px(slot, from), _bottom_y())
	_to_front(slot)

	return _move_to(slot, targets[id], enter_duration, enter_trans, enter_ease)
	## 角色退场。默认沿入场侧原路退回。

func exit_char(chara: TalkCharacter, opts: Dictionary) -> Tween:
	if chara == null:
		return null
	var id := chara.resolved_id()
	if not _slots.has(id):
		push_error("Talk: 角色 %s 不在场上，无法退场" % id)
		return null
	var slot: Dictionary = _slots[id]
	var side := String(opts.get("from", slot.entered_from))
	# 先从在场集合摘掉，这样剩下的人按新集合重排

	_slots.erase(id)
	var targets := _compute_layout()
	for other_id in targets:
		_relayout_to(_slots[other_id], targets[other_id])

	var tw := _move_to(slot, _offscreen_px(slot, side), exit_duration, exit_trans, exit_ease)
	if tw != null:
		tw.finished.connect(func() -> void: slot.node.queue_free())
	else:
		slot.node.queue_free()
	return tw
	## 清空全部立绘（CX*）。返回所有退场 tween，调用方自行决定等不等。

func clear_all(opts: Dictionary = {}) -> Array:
	var tws: Array = []
	for id in _slots.keys():
		var tw := exit_char(_slots[id].chara, opts)
		if tw != null:
			tws.append(tw)
	return tws
	## 换立绘。直接换贴图、无过渡；位置、缩放、层级、发言状态全部不变。

func set_portrait(chara: TalkCharacter, pname: String) -> bool:
	if chara == null:
		return false
	var id := chara.resolved_id()
	if not _slots.has(id):
		push_error("Talk: 角色 %s 不在场上，无法换立绘" % id)
		return false
		# 换图后底边中心仍锚在原处，所以位置不用动；_apply_portrait 会按新图尺寸重算几何
	return _apply_portrait(_slots[id], pname)
	## 设固有色调（CM）。这是叠加层，不影响发言状态明暗。

func set_tint(chara: TalkCharacter, color: Color) -> void:
	if chara == null:
		return
	var id := chara.resolved_id()
	if not _slots.has(id):
		push_error("Talk: 角色 %s 不在场上，无法调色调" % id)
		return
	var slot: Dictionary = _slots[id]
	slot.tint = color
	_apply_modulate(slot, true)
	## 切换发言人：谁说话谁变亮、谁到最前。传空串 = 没有人发言（全部变暗）。
	## 位置完全不动 —— 说话不该让画面抖。

func set_speaker(id: String) -> void:
	for sid in _slots:
		var slot: Dictionary = _slots[sid]
		var is_speaker: bool = sid == id
		if is_speaker:
			_to_front(slot)
		if slot.speaking != is_speaker:
			slot.speaking = is_speaker
			_apply_modulate(slot, false)

func has_char(id: String) -> bool:
	return _slots.has(id)

func stage_ids() -> Array:
	return _slots.keys()
	# slot 管理

func _make_slot(chara: TalkCharacter, seq: int) -> Dictionary:
# 结构：holder(Control，位置 = 立绘底边中心) -> tex(TextureRect，底边中心贴 holder 原点)
	var holder := Control.new()
	holder.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var tex := TextureRect.new()
	tex.mouse_filter = Control.MOUSE_FILTER_IGNORE
	tex.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	tex.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	holder.add_child(tex)
	add_child(holder)
	return {
		"node": holder,
		"tex": tex,
		"chara": chara,
		"portrait": null,
		"spot": "left",
		"seq": seq,
		"tint": Color.WHITE,
		"entered_from": "left",
		"speaking": false,
		"move_tween": null,
		"mod_tween": null,
	}

func _apply_portrait(slot: Dictionary, pname: String) -> bool:
	var chara: TalkCharacter = slot.chara
	var p: TalkPortrait = chara.get_portrait(pname) if pname != "" else chara.get_default_portrait()
	if p == null:
		push_error("Talk: 角色 %s 找不到立绘“%s”" % [chara.resolved_id(), pname if pname != "" else "(默认)"])
		return false
	slot.portrait = p
	slot.tex.texture = p.texture
	_refresh_geometry(slot)
	return true
	## 按当前立绘尺寸与缩放，重算 tex 的大小/位置/pivot/翻转。
	## holder 的原点 = 立绘底边中心，所以 tex 相对它放在 (-w/2, -h)。

func _refresh_geometry(slot: Dictionary) -> void:
	var chara: TalkCharacter = slot.chara
	var p: TalkPortrait = slot.portrait
	var tex: TextureRect = slot.tex
	if p == null or p.texture == null:
		tex.size = Vector2.ZERO
		return
	var s := global_scale * chara.scale * p.scale
	var tex_size := p.texture.get_size()
	var w := tex_size.x * s
	var h := tex_size.y * s
	tex.size = Vector2(w, h)

	var turned := _is_flipped(slot)
	var off: Vector2 = chara.offset + p.offset
	if turned:
	# 翻转后左右互换，偏移的 x 分量要跟着取反，否则位置会偏
		off.x = -off.x
	tex.position = Vector2(-w * 0.5 + off.x, -h + off.y)
	# pivot 放在自身横向中心 -> scale.x = -1 是绕中心镜像，底边中心不动
	tex.pivot_offset = Vector2(w * 0.5, h * 0.5)
	# 注意：Talk 的 UI 全是 Control，没有 Sprite2D 的 flip_h 属性，只能靠负缩放
	tex.scale = Vector2(-1.0 if turned else 1.0, 1.0)

func _is_flipped(slot: Dictionary) -> bool:
	var p: TalkPortrait = slot.portrait
	if p == null:
		return false
		# XOR：原图朝向 与 “是否随场翻转且当前在右场”
	return p.flip_h != (p.flip_by_spot and String(slot.spot) == "right")
	# 布局
	## 算出每个在场角色的目标屏幕像素 X。左右两组独立计算，互不干扰。
	##
	## 组内摆好之后会整组平移，保证最靠边的立绘不出画 —— 宽度差异很大时
	## 光按中心点摆会把宽立绘推到屏幕外。

func _compute_layout() -> Dictionary:
	var groups := {"left": [], "right": []}
	for id in _slots:
		var side := String(_slots[id].spot)
		if not groups.has(side):
			side = "left"
		groups[side].append(id)

	var out := {}
	for side in ["left", "right"]:
		var ids: Array = groups[side]
		if ids.is_empty():
			continue
			# 组内按入场顺序从左到右
		ids.sort_custom(func(a, b): return int(_slots[a].seq) < int(_slots[b].seq))
		var n: int = ids.size()
		var center: float = left_center if side == "left" else right_center
		var span := _span(n)

		var xs := {}
		var lo := INF
		var hi := -INF
		for i in n:
			var norm: float
			if n == 1:
				norm = center
			else:
			# 首尾两个落在 中心 +/- span/2，中间等分
				norm = center - span * 0.5 + span * float(i) / float(n - 1)
			var px := _norm_to_px(norm)
			xs[ids[i]] = px
			var half: float = _slots[ids[i]].tex.size.x * 0.5
			lo = minf(lo, px - half)
			hi = maxf(hi, px + half)
			# 整组平移兜底：最靠边的立绘不出画

		var shift := 0.0
		if lo < edge_margin:
			shift = edge_margin - lo
		elif hi > size.x - edge_margin:
			shift = (size.x - edge_margin) - hi
		for id in ids:
			out[id] = xs[id] + shift
	return out
	## n 个角色时的总跨度：每次加入的增量递减，收敛到 base / (1 - decay)。

func _span(n: int) -> float:
	if n <= 1:
		return 0.0
	var total := 0.0
	var step := span_step_base
	for _i in range(2, n + 1):
		total += step
		step *= span_step_decay
	return total
	## 归一化 X（-1…+1）-> 屏幕像素 X

func _norm_to_px(norm: float) -> float:
	return (norm * 0.5 + 0.5) * size.x
	## 立绘底边的目标 Y

func _bottom_y() -> float:
	if bottom_align == BottomAlign.DIALOG_TOP:
		var box := get_node_or_null(dialog_box_path) as Control
		if box != null and box.visible:
			return box.position.y - bottom_margin
	return size.y - bottom_margin
	## 完全滑出屏幕外的目标 X

func _offscreen_px(slot: Dictionary, side: String) -> float:
	var half_w: float = slot.tex.size.x * 0.5
	if side == "left":
		return -half_w - offstage_margin
	return size.x + half_w + offstage_margin

func _relayout_to(slot: Dictionary, target_x: float) -> void:
	_move_to(slot, target_x, relayout_duration, relayout_trans, relayout_ease)
	# 动画
	## 位置用独立 tween 管理。入场/退场都不碰明暗，所以位置与明暗天然不会同时动画；
	## 分开只是让“该杀哪条”更明确。

func _move_to(slot: Dictionary, target_x: float, dur: float, trans: Tween.TransitionType, ease: Tween.EaseType) -> Tween:
	var prev: Tween = slot.move_tween
	if prev != null and prev.is_valid():
		prev.kill()
	var tw := create_tween()
	tw.set_trans(trans).set_ease(ease)
	tw.tween_property(slot.node, "position:x", target_x, dur)
	slot.move_tween = tw
	return tw
	## 明暗也走独立 tween。发言状态变化只重建这条，位置动画不受影响 ——
	## 于是立绘可以一边继续滑入、一边立刻变亮，不必等滑完。
	## instant = true 时直接落到目标值，不做渐变。

func _apply_modulate(slot: Dictionary, instant: bool) -> void:
	var prev: Tween = slot.mod_tween
	if prev != null and prev.is_valid():
		prev.kill()
		slot.mod_tween = null

	var speaking: bool = slot.speaking
	var state: Color = mod_speak if speaking else mod_dim
	var target: Color = slot.tint * state

	if instant:
		slot.node.modulate = target
		return

	var dur := speak_on_duration if speaking else speak_off_duration
	var trans := speak_on_trans if speaking else speak_off_trans
	var ease := speak_on_ease if speaking else speak_off_ease
	var tw := create_tween()
	tw.set_trans(trans).set_ease(ease)
	tw.tween_property(slot.node, "modulate", target, dur)
	slot.mod_tween = tw

func _to_front(slot: Dictionary) -> void:
	move_child(slot.node, -1)
