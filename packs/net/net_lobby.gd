extends Control
## 联机大厅：只有一个口令输入框和一个开始按钮。
## 输入框留空点开始 = 建房，生成一串口令并复制到剪贴板；填了口令点开始 = 加入。
## 网络细节全部内置成常量：两端地址、端口、中继、输入延迟都不再让玩家填。
## 连上之后把角色选择界面当弹层拉起来，两边各自选人，选完由房主下发开局参数。

const NetSessionScript := preload("res://plugins/net/net_session.gd")
const EasyTierTransportScript := preload("res://plugins/net/easytier_transport.gd")
const NetDiagScript := preload("res://plugins/net/net_diag.gd")

const HOST_IP: String = "10.144.3.1"
const GUEST_IP: String = "10.144.3.2"
const DEFAULT_RELAY: String = "wss://api.udbbs.top/relay/"
const UDP_PORT: int = 31112
## 直连监听端口。房主与客机各用一个：同一台机器起两个进程联调时不会抢同一个端口。
## 打洞靠的是本机对外暴露的 UDP 口，两端不同号不影响对端发现实际地址。
const LISTEN_PORT_HOST: int = 31110
const LISTEN_PORT_GUEST: int = 31111
## 节点池先读包内这份：分享或上架时包里必须自足；包内没有再读工程的 data/。
const NODE_POOL_PATH: String = "res://plugins/net/easytier_nodes.json"
const NODE_POOL_FALLBACK: String = "res://data/easytier_nodes.json"
## 输入延迟的下限。房主开局时会按心跳实测的往返延迟把它抬到够用，
## 窗口比网络延迟小的话整局都会被锁步闸门拖成慢动作。
const INPUT_DELAY: int = 2
## 等对方连上的上限，30Hz 下六十秒。
const CONNECT_TICKS: int = 30 * 60
## Crockford base32：去掉 I、L、O、U，手抄也不容易认错。

const TOKEN_ALPHABET: String = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
const TOKEN_LENGTH: int = 12
const TOKEN_MIN_LENGTH: int = 8

const COLOR_NORMAL := Color(0.588235, 0.639216, 0.74902, 1.0)
const COLOR_ERROR := Color(1.0, 0.45, 0.45, 1.0)
const COLOR_OK := Color(0.55, 0.9, 0.6, 1.0)

@onready var token_edit: LineEdit = %TokenEdit
@onready var start_button: Button = %StartButton
@onready var status_label: Label = %StatusLabel
## 角色选择是挂在大厅上的弹层，与主菜单那套一样从侧面滑入，不再换场景。
@onready var char_picker: Control = $CharSelect/CharSelect/Main
@onready var animation_player: AnimationPlayer = $AnimationPlayer

var _session = null
var _transport = null
var _diag = null
var _starting: bool = false
var _handed_off: bool = false
var _canceled: bool = false
var _char_select_open: bool = false

func _ready() -> void:
# 上一局没收拾干净就再进大厅：先收掉，免得多占一份虚拟网卡与端口。
	if MatchConfig.netplay_active:
		MatchConfig.stop_netplay()
	animation_player.play("RESET")
	start_button.pressed.connect(_on_start_pressed)
	token_edit.text_submitted.connect(_on_token_submitted)
	$CharSelect/XControl/X.pressed.connect(_on_char_x_pressed)
	char_picker.netplay_cancelled.connect(_on_char_x_pressed)
	_set_status("留空建房，填入口令加入。", COLOR_NORMAL)
	_warm_up_battle_resources()
	## 进大厅就在后台把战场资源读进缓存。两台机器的读盘速度差得远，先加载完的一方
	## 只能在屏障上干等；大厅停留加选人的时间足够把这批大头读完。
	## 正式加载一进加载界面就会抢回来，预热没读完也不影响正确性。

func _warm_up_battle_resources() -> void:
	var paths: Array = [
		"res://src/battle/arena.tscn",
		"res://src/battle/ultimate_kill_image.tscn",
		"res://content/entities/base/effects/scroll/effects_base.tscn",
		"res://content/entities/base/effects/summon/effects_base.tscn",
		"res://content/entities/base/effects/afterimage/effects_base.tscn",
		"res://content/entities/base/effects/cancel_white/effects_base.tscn",
		"res://content/entities/base/effects/hurt/own/w.tscn",
		"res://content/entities/base/effects/hurt/own/g.tscn",
		"res://content/entities/base/effects/hurt/ene/w.tscn",
		"res://content/entities/base/effects/hurt/ene/g.tscn",
	]
	for map_name in MatchConfig.stage_ids():
		paths.append(MatchConfig.stage_scene(map_name))
	LoadingManager.warm_up(paths)

func _exit_tree() -> void:
	if _handed_off:
		return
	_teardown()

func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel"):
	# 选人弹层开着时 Esc 只收弹层，不退出大厅：会话还热着，退出就没法就地重开。
		if _char_select_open:
			_cancel_pick()
		else:
			_on_back_pressed()
		get_viewport().set_input_as_handled()

func _on_token_submitted(_text: String) -> void:
	_on_start_pressed()

func _on_back_pressed() -> void:
# 连接中被 Esc 打断也要能走：换场景后 _run_connect 的等待循环会看到
# 自己不在树上而退出，传输层在这里先关掉，不留虚拟网卡。
	_canceled = true
	_teardown()
	if not is_inside_tree():
		return
	get_tree().change_scene_to_file("res://src/boot/main_menu.tscn")
	# 开始

func _on_start_pressed() -> void:
	if _starting:
		return
	var token := _normalize_token(token_edit.text)
	var host: bool = token == ""
	if host:
		token = _generate_token()
		token_edit.text = token
		DisplayServer.clipboard_set(token)
		_set_status("口令已复制，发给对方。", COLOR_OK)
	else:
		if token.length() < TOKEN_MIN_LENGTH:
			_fail("口令不完整。")
			return
		token_edit.text = token
		_set_status("正在连接…", COLOR_NORMAL)
	_starting = true
	_set_form_enabled(false)
	MatchConfig.stop_netplay()
	await _run_connect(token, host)

func _run_connect(token: String, host: bool) -> void:
	var role: int = NetSessionScript.Role.HOST if host else NetSessionScript.Role.GUEST
	var my_ip: String = HOST_IP if host else GUEST_IP
	var peer_ip: String = GUEST_IP if host else HOST_IP
	var pool := _load_node_pool()
	var instance_name := "jrmd_pvp_%s_%d" % [
		"host" if host else "guest",
		int(Time.get_ticks_msec() % 1000000),
	]
	_transport = EasyTierTransportScript.new()
	if not _transport.start({
		"network_name": "jrmd-pvp-" + token.to_lower(),
		"network_secret": token,
		"ipv4": my_ip,
		"udp_port": UDP_PORT,
		"instance_name": instance_name,
		"peers": PackedStringArray([peer_ip]),
		"listen": _listen_uris(host),
		"stun_servers": pool["stun"],
		"mesh_peers": pool["peers"],
	}):
		_fail("传输层启动失败：" + _transport.last_error())
		return

	_session = NetSessionScript.new()
	var session = _session
	session.setup(_transport, role, {
		"peer_ip": peer_ip,
		"peer_port": UDP_PORT,
		"input_delay": INPUT_DELAY,
		"seed": -1,
		# 地图由房主在开局时选，随 START 下发。
		"map_name": "",
	})
	_diag = NetDiagScript.new()
	_diag.setup(_transport, session, instance_name, peer_ip)
	session.diag = _diag
	session.begin()
	# 只等“连上”，不等开局：选人要花时间，那一段交给角色选择界面。
	# 进了那边 MatchConfig 会接管每帧 tick，这里手动推。

	var ticks := 0
	while session.state != NetSessionScript.State.PICKING:
		if _canceled or not is_inside_tree():
			return
		if session.state == NetSessionScript.State.STOPPED:
			_fail("连接已结束，检查两端口令与版本")
			return
		if ticks >= CONNECT_TICKS:
			_fail("等待超时，确认对方已点开始")
			return
		await get_tree().physics_frame
		if _canceled or not is_inside_tree():
			return
		session.tick(0, false)
		ticks += 1
		if ticks % 30 == 0:
			_update_connect_status(host, ticks)

	if _canceled or not is_inside_tree():
		return
	_enter_pick()
	## 把会话交给 MatchConfig，再把角色选择当弹层拉起来。
	## netplay_started 先置假：弹层开着时帧号停住，场上实体也不动。

func _enter_pick() -> void:
	MatchConfig.reset_match()
	MatchConfig.netplay_session = _session
	MatchConfig.netplay_active = true
	MatchConfig.netplay_local_port = _session.local_port
	MatchConfig.netplay_started = false
	MatchConfig.netplay_stepping = false
	MatchConfig.netplay_frame_blocked = false
	MatchConfig.netplay_aborted = false
	MatchConfig.netplay_map = ""
	# 从大厅进联机没有 netplay.json，诊断项取编辑器“设置”里的本机默认值
	MatchConfig.netplay_scripted_input = String(MatchConfig.editor_setting("netplay_scripted_input", ""))
	MatchConfig.netplay_log_hash = bool(MatchConfig.editor_setting("netplay_log_hash", false))
	MatchConfig.netplay_dump_state = bool(MatchConfig.editor_setting("netplay_dump_state", false))
	MatchConfig.netplay_auto_quit_frames = 0
	_handed_off = true
	_open_char_select()

func _open_char_select() -> void:
	_char_select_open = true
	token_edit.release_focus()
	char_picker.begin_netplay(_session)
	animation_player.play("CharSelect")
	## 收掉弹层与这一局的会话，回到“可以重新建房/加入”的大厅。
	## 对端还没来得及开局就退回，也算正常收场：会话停掉，两边各自重来。

func _cancel_pick() -> void:
	if not _char_select_open:
		return
	_char_select_open = false
	char_picker.abort_netplay()
	MatchConfig.stop_netplay()
	_session = null
	_transport = null
	_diag = null
	_handed_off = false
	_starting = false
	_set_form_enabled(true)
	_set_status("已结束联机。", COLOR_NORMAL)
	animation_player.play_backwards("CharSelect")
	await get_tree().create_timer(1.2).timeout
	# 等动画的这段时间里可能已经重新打开了，别再把它收回去。
	if not is_inside_tree() or _char_select_open:
		return
	animation_player.play("RESET")

func _on_char_x_pressed() -> void:
	_cancel_pick()

func _update_connect_status(host: bool, ticks: int) -> void:
	var seconds: int = ticks / 30
	if host:
		_set_status("等待对方加入…（%d 秒）" % seconds, COLOR_NORMAL)
	else:
		_set_status("正在连接…（%d 秒）" % seconds, COLOR_NORMAL)
		# 小工具
		## 本机直连要用的监听地址。没有监听地址时 EasyTier 只能从中继绕，
		## 关掉中继就完全连不上；udp 那一条同时用来向 STUN 取自己的公网映射。

func _listen_uris(host: bool) -> PackedStringArray:
	var port: int = LISTEN_PORT_HOST if host else LISTEN_PORT_GUEST
	return PackedStringArray([
		"tcp://0.0.0.0:%d" % port,
		"udp://0.0.0.0:%d" % port,
	])
	## 读内置节点池。两端必须拿到同一批会合点，打洞才有碰面的机会。
	## 文件缺失或全被禁用时退回只连自建中继，联机不至于整条起不来。

func _load_node_pool() -> Dictionary:
	var stun := PackedStringArray()
	var peers := PackedStringArray()
	var text := FileAccess.get_file_as_string(NODE_POOL_PATH)
	if text == "":
		text = FileAccess.get_file_as_string(NODE_POOL_FALLBACK)
	var parsed = JSON.parse_string(text) if text != "" else null
	if parsed is Dictionary:
		for server in parsed.get("stun_servers", []):
			stun.append(String(server))
		for node in parsed.get("nodes", []):
			if not (node is Dictionary) or not bool(node.get("enabled", false)):
				continue
			var addr := String(node.get("addr", ""))
			if addr != "":
				peers.append(addr)
	else:
		push_warning("[联机] 节点池读不出来，退回只连自建中继：" + NODE_POOL_PATH)
	if peers.is_empty():
		peers.append(DEFAULT_RELAY)
	return {"stun": stun, "peers": peers}
	## 手抄口令容易带空格、小写或连字符，统一成大写纯字母数字。

func _normalize_token(text: String) -> String:
	var out := ""
	for ch in text.to_upper():
		if ch == " " or ch == "\t" or ch == "\n" or ch == "\r" or ch == "-":
			continue
		out += ch
	return out

func _generate_token() -> String:
	var token := ""
	for i in TOKEN_LENGTH:
		token += TOKEN_ALPHABET[randi() % TOKEN_ALPHABET.length()]
	return token

func _set_form_enabled(enabled: bool) -> void:
	token_edit.editable = enabled
	start_button.disabled = not enabled

func _set_status(text: String, color: Color) -> void:
	status_label.text = text
	status_label.add_theme_color_override("font_color", color)

func _teardown() -> void:
	if _session != null:
		_session.stop()
		_session = null
	if _transport != null:
		_transport.stop()
		_transport = null
	_diag = null

func _fail(message: String) -> void:
	push_error("[联机] " + message)
	_set_status(message, COLOR_ERROR)
	_teardown()
	_starting = false
	if is_inside_tree():
		_set_form_enabled(true)
