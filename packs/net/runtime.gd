extends RefCounted
## 联机包入口。核心不引用本包任何符号：要用联机的一方问服务 net:api，
## 拿脚本、状态面板与大堂场景，自己只保留"有没有会话"这层空接口。
## 自动化开局（user://netplay.json）也归本包，主菜单只问一句 autostart。

const SESSION := preload("res://plugins/net/net_session.gd")
const TRANSPORT := preload("res://plugins/net/easytier_transport.gd")
const DIAG := preload("res://plugins/net/net_diag.gd")
const PROTOCOL := preload("res://plugins/net/net_protocol.gd")
const WORLD_STATE := preload("res://plugins/net/world_state.gd")
const STATUS_PANEL := preload("res://plugins/net/net_status_panel.tscn")
const LOBBY_SCENE := "res://plugins/net/net_lobby.tscn"
## 与 test_mode.json 同一套路：外部写一份 JSON 进来，主菜单启动时读走即删。
const CONFIG_PATH := "user://netplay.json"

func setup(registry) -> void:
	var api := {
		"session": SESSION,
		"transport": TRANSPORT,
		"diag": DIAG,
		"protocol": PROTOCOL,
		"world_state": WORLD_STATE,
		"status_panel": STATUS_PANEL,
		"lobby_scene": LOBBY_SCENE,
		"take_config": Callable(self, "take_config"),
		"start": Callable(self, "start_netplay"),
	}
	registry.provide("net:api", func() -> Dictionary: return api)
	registry.register_menu_entry("net:lobby", "联机对战", _open_lobby, 10)

func _open_lobby() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree != null:
		tree.change_scene_to_file(LOBBY_SCENE)

## 取走 user://netplay.json 并删掉；没有文件或读不出来都给空字典，调用方按普通启动继续。
func take_config() -> Dictionary:
	if not FileAccess.file_exists(CONFIG_PATH):
		return {}
	var file := FileAccess.open(CONFIG_PATH, FileAccess.READ)
	var content := file.get_as_text()
	file.close()
	DirAccess.remove_absolute(CONFIG_PATH)
	var json := JSON.new()
	if json.parse(content) != OK:
		push_error("[联机] netplay.json 解析失败: " + json.get_error_message())
		return {}
	if not (json.data is Dictionary):
		push_error("[联机] netplay.json 顶层必须是对象")
		return {}
	return json.data

## 自动跑法：没有界面，握手就放在这里，等多久都不进局面，时间轴不会先跑起来。
## 调用方不 await：握手过程自己挂在 physics_frame 上跑完。
func start_netplay(conf: Dictionary) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	var entity_id := String(conf.get("entity_id", ""))
	# 3v3 跑法给 p1_team / p2_team 两份角色 id；只给 entity_id 仍是单角色训练场。
	var p1_ids: Array = conf.get("p1_team", [])
	var p2_ids: Array = conf.get("p2_team", [])
	var teams_mode: bool = p1_ids.size() == 3 and p2_ids.size() == 3
	if entity_id == "" and not teams_mode:
		push_error("[联机] netplay.json 需要 entity_id（单角色）或 p1_team/p2_team（3v3）")
		return
	var role: int = SESSION.Role.HOST
	if String(conf.get("role", "host")).to_lower() == "guest":
		role = SESSION.Role.GUEST
	var et_cfg: Dictionary = conf.get("easytier", {})
	var transport = TRANSPORT.new()
	if not transport.start(et_cfg):
		push_error("[联机] 传输层启动失败: " + transport.last_error())
		return
	var session = SESSION.new()
	session.setup(transport, role, {
		"peer_ip": String(conf.get("peer_ip", "")),
		# 桥接层把 udp_port 绑成虚拟网内的本地套接字，发到别的端口会被虚拟栈丢掉。
		"peer_port": int(conf.get("peer_port", int(et_cfg.get("udp_port", 0)))),
		"local_port": String(conf.get("local_port", "p1" if role == SESSION.Role.HOST else "p2")),
		"remote_port": String(conf.get("remote_port", "p2" if role == SESSION.Role.HOST else "p1")),
		"input_delay": int(conf.get("input_delay", 2)),
		"seed": int(conf.get("seed", -1)),
		"map_name": String(conf.get("map", "normal")),
		"hash_interval": int(conf.get("hash_interval", 30)),
	})
	# 诊断要知道查哪个实例；配置里没给实例名就跳过，不影响联机本身。
	var instance_name := String(et_cfg.get("instance_name", ""))
	if instance_name != "":
		var diag = DIAG.new()
		diag.setup(transport, session, instance_name, String(conf.get("peer_ip", "")))
		session.diag = diag
	var p1_picks: Array = _picks_with_defaults(p1_ids if teams_mode else [entity_id, entity_id, entity_id])
	var p2_picks: Array = _picks_with_defaults(p2_ids if teams_mode else [entity_id, entity_id, entity_id])
	var extra := MatchConfig.encode_netplay_teams(p1_picks, p2_picks)
	# begin 会清空两端的阵容表，所以先握手再上传，顺序不能反。
	session.begin()
	session.set_local_picks(p1_picks if role == SESSION.Role.HOST else p2_picks)
	var waited := 0
	# 握手等多久由配置定，默认 30 秒。两端先后启动时（一端还在加载、另一端已进菜单）
	# 只靠默认值容易互相错过，自动化跑法给等候的一端配长一点。
	var limit: int = maxi(1, int(conf.get("handshake_seconds", 30))) * 30
	while not session.is_running() and waited < limit:
		await tree.physics_frame
		session.tick(0, false)
		waited += 1
		# 房主收齐两边的阵容才下发 START。
		if role == SESSION.Role.HOST \
			and session.state == SESSION.State.PICKING \
			and session.has_peer_picks():
			session.host_begin(extra)
	if not session.is_running():
		push_error("[联机] 握手超时: " + str(session.status()))
		transport.stop()
		return
	MatchConfig.netplay_session = session
	MatchConfig.netplay_active = true
	# 受控方跟着本机端口走，与坑位无关：联调配置里给 local_port 就能让客机打 P1。
	MatchConfig.netplay_local_port = session.local_port
	MatchConfig.netplay_started = true
	MatchConfig.netplay_stepping = false
	MatchConfig.netplay_frame_blocked = false
	MatchConfig.netplay_map = session.map_name
	# netplay.json 里没写的项回落到编辑器"设置"里的本机默认值
	MatchConfig.netplay_scripted_input = String(conf.get("scripted_input", MatchConfig.editor_setting("netplay_scripted_input", "")))
	MatchConfig.netplay_log_hash = bool(conf.get("log_hash", MatchConfig.editor_setting("netplay_log_hash", false)))
	MatchConfig.netplay_dump_state = bool(conf.get("dump_state", MatchConfig.editor_setting("netplay_dump_state", false)))
	MatchConfig.netplay_auto_quit_frames = int(conf.get("auto_quit_frames", 0))
	MatchConfig.netplay_round_seconds = float(conf.get("round_seconds", 0.0))
	MatchConfig.netplay_step_delay_ticks = int(conf.get("step_delay_ticks", 0))
	MatchConfig.set_match_seed(session.seed)
	var desc: String
	if teams_mode:
		# 客机按房主下发的附加块组队；读不出来说明两端版本不一致，退回配置里的名单。
		var decoded := MatchConfig.decode_netplay_teams(session.start_extra)
		if decoded.is_empty():
			MatchConfig.configure_netplay_teams(p1_ids, p2_ids)
		else:
			MatchConfig.configure_netplay_teams(
				decoded["p1"].slice(0, 3), decoded["p2"].slice(0, 3),
				decoded["p1"].slice(3, 6), decoded["p2"].slice(3, 6),
				decoded["p1"].slice(6, 9), decoded["p2"].slice(6, 9))
		desc = "%s vs %s" % [
			" / ".join(PackedStringArray(p1_ids)),
			" / ".join(PackedStringArray(p2_ids)),
		]
	else:
		MatchConfig.p1_current_char = entity_id
		MatchConfig.current_mode = MatchConfig.GameMode.TEST
		MatchConfig.current_round = 1
		desc = entity_id
	print("[联机] 握手完成：%s，种子 %d，输入延迟 %d，地图 %s" % [
		desc, session.seed, session.input_delay, session.map_name
	])
	await tree.create_timer(0.5).timeout
	MatchConfig.start_battle()

## 自动跑法的阵容补齐：3 角色 + 3 秘卷 + 3 通灵，与选人界面发出的是同一种 9 项格式。
func _picks_with_defaults(chars: Array) -> Array:
	var picks: Array = []
	for id in chars:
		picks.append(String(id))
	for i in range(3):
		picks.append(MatchConfig.DEFAULT_SCROLL_ID)
	for i in range(3):
		picks.append(String(MatchConfig.DEFAULT_SUMMON_IDS[i]))
	return picks
