extends CanvasLayer
## 局内联机状态：等对端时蒙一层半透明黑、转圈加一行字，对账分叉或会话中断时弹面板。
## 只做表现，不决定逻辑推进；退出与否交回 arena，由它收会话、换场景。

signal exit_requested
## 蒙层要等这么久才盖满屏。缺一两帧推进就会“等待”一下，一蒙一撤闪一下比不提示更难看。

const WAIT_COVER_TICKS: int = 15

@onready var wait_panel: Control = %WaitPanel
@onready var wait_label: Label = %WaitLabel
@onready var wait_detail: Label = %WaitDetail
@onready var error_panel: PanelContainer = %ErrorPanel
@onready var error_title: Label = %ErrorTitle
@onready var error_detail: Label = %ErrorDetail
@onready var exit_button: Button = %ExitButton

var _session = null
var _ended: bool = false
var _exit_sent: bool = false
## 网络断着：此时提示要写“等待重连”，别被缺帧计时的文案覆盖掉。
var _link_stalled: bool = false
## 闸门这一 tick 是否在等对端，与已经等了多少 tick。
var _wait_wanted: bool = false
var _wait_ticks: int = 0
## 整场已结算：等待与重连提示都不该再盖在结算界面上。
var _finished: bool = false
## 状态同步中：蒙层归同步用，等待计时的文案不许把它覆盖掉。
var _syncing: bool = false

func _ready() -> void:
# 单独在编辑器里打开本场景时保持勾选的可见状态，方便调排版与预览转圈；
# 作为 arena 的子场景实例、以及运行起来之后，一律先收起。
	if not (Engine.is_editor_hint() and owner == null):
		wait_panel.visible = false
		error_panel.visible = false
		wait_detail.visible = false
	exit_button.pressed.connect(_on_exit_pressed)

func bind(session) -> void:
	if session == null or _session == session:
		return
	_session = session
	if not session.waiting_changed.is_connected(_on_waiting_changed):
		session.waiting_changed.connect(_on_waiting_changed)

func _physics_process(_delta: float) -> void:
# 中断与同步两种对话框盖着的时候不显示等待：那个提示只会被压在下面。
	if _syncing or _link_stalled or not _wait_wanted or error_panel.visible:
		return
	_wait_ticks += 1
	if _wait_ticks < WAIT_COVER_TICKS:
		return
	wait_panel.visible = true
	if _session != null:
		var st: Dictionary = _session.status()
		var seconds: float = float(int(st.get("wait_ticks", 0))) / 30.0
		# 把这一局的输入延迟与实测往返一起亮出来：觉得不跟手时先看这两个数，
		# 延迟是锁步故意拖出来的，往返是链路本身的。
		var rtt: int = int(st.get("rtt_ms", -1))
		var link: String = ""
		if rtt >= 0:
			link = " · 延迟 %d 帧 / 往返 %d 毫秒" % [int(st.get("input_delay", 0)), rtt]
		var path: String = String(st.get("diag", ""))
		if path != "":
			link += " · " + path
		wait_label.text = "等待对端输入… %.1f 秒%s" % [seconds, link]

func _on_waiting_changed(waiting: bool) -> void:
	if _ended or _finished or _link_stalled:
		return
	_wait_wanted = waiting
	if not waiting:
		_wait_ticks = 0
		wait_panel.visible = false
	elif _wait_ticks == 0:
		wait_label.text = "等待对端输入…"
		## 网络静默超过阈值：提示“在等对面”，但会话并没有判死，接通后自动继续。

func show_link_stalled(stalled: bool) -> void:
	if _ended or _finished:
		return
	_link_stalled = stalled
	if stalled:
		wait_detail.visible = false
		wait_panel.visible = true
		wait_label.text = "网络中断，等待重连…"
	else:
		wait_panel.visible = false
		## 对账不一致不再由本面板直接判死：arena 会先走状态同步把战场搬过来，
		## 同步期间用 show_state_sync 提示，成功了自己收起来。
		## 这个面板只保留“同步彻底失败”与自动化跑法用的终局文案。

func show_mismatch(frame: int, local_digest: PackedByteArray, remote_digest: PackedByteArray) -> void:
	_ended = true
	_syncing = false
	wait_panel.visible = false
	wait_detail.visible = false
	error_panel.visible = true
	exit_button.visible = true
	error_title.text = "逻辑状态不一致"
	error_detail.text = "第 %d 帧哈希不一致：\n本机 %s\n远端 %s\n\n已停止推进，请退出后重开。" % [
		frame,
		local_digest.hex_encode().substr(0, 16),
		remote_digest.hex_encode().substr(0, 16),
	]
	## 状态同步：两端冻在同一帧，房主把战场整份发过来。这不是终局提示，
	## 同步成功会自己收起来，所以不动 _ended，也不用错误面板 ——
	## 走和等对端输入同一套蒙层与转圈，只换文案。

func show_state_sync(frame: int, count: int) -> void:
	_syncing = true
	_wait_wanted = false
	_wait_ticks = 0
	error_panel.visible = false
	wait_panel.visible = true
	wait_label.text = "正在同步状态…"
	wait_detail.visible = true
	wait_detail.text = "第 %d 帧起不一致（本场第 %d 次），正在同步对方战场。" % [
		frame, count
	]

func hide_state_sync() -> void:
	_syncing = false
	wait_panel.visible = false
	wait_detail.visible = false
	if not _ended:
		error_panel.visible = false
		## 结算界面出来时收掉等待与重连提示：这一局不会再等对端输入了。
		## 不动 _ended —— 之后仍要走会话的中断与退出路径。

func hide_waiting() -> void:
	_finished = true
	_syncing = false
	_wait_wanted = false
	_wait_ticks = 0
	_link_stalled = false
	wait_panel.visible = false
	wait_detail.visible = false
	## 会话结束的告知面板。automatic 为真时不显示退出按钮：arena 已经安排返回。

func show_notice(title: String, detail: String, show_exit: bool = true) -> void:
	_ended = true
	_syncing = false
	wait_panel.visible = false
	wait_detail.visible = false
	error_panel.visible = true
	exit_button.visible = show_exit
	error_title.text = title
	error_detail.text = detail

func _on_exit_pressed() -> void:
	if _exit_sent:
		return
	_exit_sent = true
	exit_button.disabled = true
	exit_requested.emit()
