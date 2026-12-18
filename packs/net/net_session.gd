extends RefCounted
## 一局联机的会话层：握手、输入延迟落帧、锁步闸门、哈希对账。
## 只管输入与开局参数，不碰场景与 MatchConfig：开局值通过 started 交出去，由 arena 写进
## MatchConfig 并调 begin_battle_tick。每 tick 顺序：GlobalInputBuffer 采样 ->
## session.tick(logic_frame, stepping)（收包 / 落帧 / 发包）-> session.gate(frame) 为真才推进逻辑帧与实体 tick。
## 第 t 帧采到的输入记到第 t + input_delay 帧使用，远端按同一条延迟落表，两边记录到齐才推进；
## 开局前 input_delay 帧没有更早的采样，用第 0 帧补满。开打前（stepping 假）不落帧、不发输入包，只发心跳：
## 两端入场时刻可能差几十秒，那段时间的采样不属于任何逻辑帧，写进按帧号索引的表会顶掉对方真正的第 0 帧。

const NetWire := preload("res://plugins/net/net_protocol.gd")

enum Role { HOST, GUEST }
## PICKING 是“连上了、各自选人”的中间态，排在末尾是为了不动已有的值。
enum State { IDLE, HANDSHAKE, RUNNING, STOPPED, PICKING }
enum EndReason { NONE = 0, LOCAL_QUIT = 1, PEER_QUIT = 2, PROTOCOL = 3, DESYNC = 4, TIMEOUT = 5, PLUGIN_MISMATCH = 6, PLUGIN_BLOCKED = 7 }
## 缺输入多少 tick 后提示“等待同步”。30Hz 下约三分之一秒。

const WAIT_HINT_TICKS: int = 10
## 多久收不到任何包就开始提示“正在等待对端”。30Hz 下五秒。
## 判据是“有没有包”，不是“有没有这一帧”：两端各自在自己的入场结束时把帧号归零，
## 慢的一方还在加载、发的是归零前编号的帧，快的一方在等它归零后的第一帧。
## 按“缺这一帧”计时会在慢机加载完之前就把活着的对端判死。
## 这一条现在只当提示用，真正判掉线是 LINK_GIVEUP_TICKS。
const LOST_TICKS: int = 150
## 有包但一直缺同一帧的上限。30Hz 下六十秒，用来兜真正对不上的情况。
## 换局时先到的一方会停在新一局的第 0 帧等另一方加载完，那段空等全算在这里；
## 慢机（模拟器）加载一次场景要十几秒，留两倍余量。真掉线仍由 LOST_TICKS 判。
const GATE_STALL_TICKS: int = 1800
## 本机记录缺这一帧时最多再等多少 tick。状态快照会把逻辑帧直接跳到快照那一帧，
## 跳过的几帧从来没落过记录，而落帧按 sim + input_delay 存，跳一格就在表里留一个洞。
## 洞在闸门前方时不会自己长出来，两端就会各等一个永远不会来的记录。
const HOLE_FILL_TICKS: int = 6
## 精确采样缺失时往回找多远取上一次采样。一次状态跳帧不会超过这个范围。
const SAMPLE_FALLBACK_FRAMES: int = 60
## 握手包重发间隔，单位 tick。UDP 丢包后靠它重来。
const HANDSHAKE_RESEND_TICKS: int = 15
## 开打前的心跳间隔，单位 tick。30Hz 下约半秒。
const PING_TICKS: int = 15
## 加载完成包的重发间隔，单位 tick。丢一包下一包补，收到对端的确认就停。
const LOADED_RESEND_TICKS: int = 15
## 重发上限，30Hz 下二十秒。确认包一直收不到时用它收尾，
## 免得黑屏都过去了还在每半秒发一包。
const LOADED_MAX_SENDS: int = 40
## 用多少个心跳样本取峰值挑输入延迟。单个样本会被一次卡顿带偏，全丢又跟不上网络变化。
const RTT_WINDOW: int = 8
## 输入延迟的上下限。下限就是原来的固定值；上限兜住“网很差”时别把延迟抬到没法玩。
const INPUT_DELAY_MIN: int = 2
const INPUT_DELAY_MAX: int = 10
## 加载屏障里多久收不到任何包判定对端已经没了。30Hz 下两分钟。
## 比 LOST_TICKS 宽得多：慢机加载大场景时主线程会被占住几十秒，连心跳都发不出来，
## 那不是掉线，只是它还在读盘。这里只兜“对端进程已经不在”这种情况。
const LOAD_WAIT_LOST_TICKS: int = 3600
## 连续多少次对账不一致才判定分叉。单次不一致可能只是一帧取错了位置，
## 真分叉会在下一次对账继续不一致；确认两次才不会为一次误判重开一整局。
const MISMATCH_CONFIRM: int = 2
## 对账包允许领先本机逻辑帧多少帧。换局与重同步都会把帧号归零，
## 上一局迟到的对账包带着大帧号，不挡住它就会在新一局跑到同一帧号时误报分叉。
const HASH_FRAME_LOOKAHEAD: int = 240
## 重同步请求发几次。UDP 丢包，连发三包（间隔 RESYNC_RESEND_TICKS）够用了。
const RESYNC_SENDS: int = 3
const RESYNC_RESEND_TICKS: int = 6
## 状态快照整份重发的间隔，单位 tick。一片丢了下一轮整份补，收端按片号去重。
const STATE_RESEND_TICKS: int = 12
## 每个 tick 送几片。一份快照几十片，一次全怼出去会在同一毫秒挤爆桥接队列，
## 丢的比慢慢送还多。四片一个 tick，三十片的快照两百多毫秒送完。
const STATE_CHUNKS_PER_TICK: int = 4
## 整份重发上限，30Hz 下约二十秒。回执一直收不到就用它收尾。
const STATE_MAX_ROUNDS: int = 50
## 对端沉默多久开始提示“正在等待对端”，而不是直接判掉线。
const LINK_STALL_HINT_TICKS: int = 90
## 对端沉默多久才真的判掉线。30Hz 下三十秒。
## 留这么长是因为断几秒必须能自己接上：只要进程还在，恢复发包后锁步接着走，
## 状态从来没分叉过，不需要任何补救。判死只兜“对面真的没了”。
const LINK_GIVEUP_TICKS: int = 900

signal started(info: Dictionary)
## 两端连上了，可以进选人界面。房主与客机各发一次。
signal connected()
## 收到对端上传的阵容，顺带带过来，省得调用方再查一次。
signal peer_picks_received(picks: Array)
signal hash_mismatch(frame: int, local_digest: PackedByteArray, remote_digest: PackedByteArray)
## 对端请求发状态。本端没自己发现分叉时也照做：对端已经确认分叉了，
## 继续各跑各的只会让差异更大。
signal resync_requested(frame: int)
## 收到一份完整的状态快照。arena 负责装进战场，装完调 confirm_state_applied 回执。
signal state_received(frame: int, bytes: PackedByteArray)
## 对端回执：它把状态装上了。matched 为假说明装完摘要仍然对不上。
signal state_done_received(ok: bool, matched: bool)
## 对端静默超过提示阈值（true）或重新有包（false）。
signal link_stalled(stalled: bool)
signal remote_lost(frame: int)
signal waiting_changed(waiting: bool)
signal stopped(reason: int)
## 两端插件集不一致：diff 是 NetWire.diff_plugin_sets 的结果，供界面列出差异。
signal plugin_mismatch(diff: Dictionary)

var role: int = Role.HOST
var state: int = State.IDLE

var local_port: String = "p1"
var remote_port: String = "p2"
var peer_ip: String = ""
var peer_port: int = 0

var input_delay: int = 2
## 本机到对端的往返延迟，-1 表示还没测到。心跳回显量出来后用于挑输入延迟：
## 锁步窗口比单程延迟大，游戏才能按 30 帧满速跑。
var rtt_ms: int = -1
var rtt_samples: int = 0
var seed: int = 0
var map_name: String = ""
var start_extra: PackedByteArray = PackedByteArray()
## 本机插件集描述符。begin 时从 PluginRegistry 取一次，注入过则用注入值（测试用）。
## 两端在握手阶段比对摘要，不一致直接拒绝开局。
var plugin_descriptor: Dictionary = {}
var _peer_plugin_descriptor: Dictionary = {}
var _plugin_checked: bool = false
## 选人阶段本机与对端上传的阵容，各 9 项：3 角色、3 秘卷、3 通灵。
var local_picks: Array = []
var peer_picks: Array = []
## 每隔多少逻辑帧做一次哈希对账。由开局流程决定何时调 submit_hash。
var hash_interval: int = 30

var packets_sent: int = 0
var packets_received: int = 0
var packets_ignored: int = 0
var frames_written: int = 0
var hash_checks: int = 0
var hash_mismatches: int = 0
## 输入记录表。默认取自动加载 GlobalInputBuffer，验证时可注入独立实例。

var buffer = null
## 路径诊断（NetDiag）。由大厅装配好传进来，只读不改对局；为 null 时整套诊断跳过。
var diag = null

var _transport = null
var _local_records: Dictionary = {}
var _local_hashes: Dictionary = {}
var _remote_hashes: Dictionary = {}
var _hash_checked: Dictionary = {}
var _start_sent: bool = false
var _got_remote_data: bool = false
## 是否收到过对端任何一条战斗帧记录。收到之前不许按 LOST_TICKS 判掉线：
## 慢机在大场面加载时主线程被占住，连心跳都发不出来，那不是掉线。
var _got_remote_frame: bool = false
var _seeded: bool = false
var _handshake_ticks: int = 0
var _ping_ticks: int = 0
var _wait_ticks: int = 0
var _idle_ticks: int = 0
var _waiting: bool = false
var _lost_announced: bool = false
var _remote_end: int = EndReason.NONE
## 上一次喂给 tick 的模拟帧号。状态同步把帧号往前跳时会跨过几帧，
## 那几帧要立刻补落记录，否则表里留下的洞永远补不上。
var _last_sim_frame: int = -1
## 累计补掉的记录洞数、确实没有采样只能按空输入落帧的次数。排查卡闸时看这两个。
var holes_filled: int = 0
var missing_samples: int = 0
## 对端已收到的帧号范围，卡闸诊断用。
var _remote_frame_min: int = -1
var _remote_frame_max: int = -1
## 这一轮卡闸是否已经打过诊断，过关时清掉，免得每次等待都刷一行。
var _gate_diag_done: bool = false
## 对账分叉的确认状态。_diverged 置真后就不再重复报，等重置（换局或重同步）清掉。

var _mismatch_streak: int = 0
var _diverged: bool = false
## 本机跑到过的最大逻辑帧号，用来挡上一局迟到的对账包。
var _max_sim_frame: int = 0
## 重同步请求的剩余发送次数与间隔计数。
var _resync_left: int = 0
var _resync_ticks: int = 0
## 心跳回显的往返测量。每次只留一个未回显的序号，回来的对不上就当过期丢掉，
## 免得一次迟到把延迟算大一截。
var _ping_nonce: int = 0
var _rtt_window: Array[int] = []
## 状态快照的发送侧。一份快照切成若干片，整份每 STATE_RESEND_TICKS 重发一轮，
## 直到对端回执。收端按传输号与片号自己拼，重复片直接丢掉。

var _tx_tid: int = 0
var _tx_frame: int = 0
var _tx_chunks: Array = []
var _tx_ticks: int = 0
var _tx_rounds: int = 0
var _tx_active: bool = false
## 这一轮已经送到第几片。轮内按 STATE_CHUNKS_PER_TICK 匀速推，不一次怼完。
var _tx_cursor: int = 0
## 收侧。_rx_tid 为 -1 表示还没开始收这一份。
var _rx_tid: int = -1
var _rx_frame: int = 0
var _rx_count: int = 0
var _rx_total: int = 0
var _rx_parts: Array = []
var _rx_got: int = 0
var _rx_applied_tid: int = -1
## 对端沉默计时，只用于提示与最终判死，与 gate 的缺帧计时无关。
var _stalled: bool = false
## 加载屏障。两端各自把战斗场景与角色资源加载完，交换一包 LOADED 再一起进战斗。
## 世代号每次进加载界面加一：上一局迟到的完成包世代更小，直接丢掉，
## 否则换局时先加载完的一边会被那个包骗过去，一个人先进战场。

var _load_epoch: int = 0
var _local_loaded: bool = false
var _peer_loaded: bool = false
## 对端已确认收到本端的完成包。只在对端的包里带确认位时置真。
var _peer_acked: bool = false
var _load_lost: bool = false
var _loaded_ticks: int = 0
var _loaded_sends: int = 0
# 配置与开局
## cfg：peer_ip / peer_port / local_port / remote_port / input_delay / seed /
## map_name / start_extra / hash_interval / buffer（仅测试用）。
## seed 为 -1 时由发起方自动取一颗，并随 START 下发。

func setup(p_transport, p_role: int, cfg: Dictionary = {}) -> void:
	_transport = p_transport
	role = p_role
	state = State.IDLE
	buffer = cfg.get("buffer")
	if buffer == null:
		var loop := Engine.get_main_loop()
		if loop is SceneTree:
			buffer = (loop as SceneTree).root.get_node_or_null("GlobalInputBuffer")
	local_port = String(cfg.get("local_port", "p1" if role == Role.HOST else "p2"))
	remote_port = String(cfg.get("remote_port", "p2" if role == Role.HOST else "p1"))
	peer_ip = String(cfg.get("peer_ip", ""))
	peer_port = int(cfg.get("peer_port", 0))
	input_delay = clampi(int(cfg.get("input_delay", 2)), 0, 30)
	seed = int(cfg.get("seed", -1))
	map_name = String(cfg.get("map_name", ""))
	var extra = cfg.get("start_extra", PackedByteArray())
	start_extra = extra if extra is PackedByteArray else PackedByteArray()
	var injected = cfg.get("plugin_descriptor")
	plugin_descriptor = injected if injected is Dictionary else {}
	_peer_plugin_descriptor = {}
	_plugin_checked = false
	hash_interval = maxi(1, int(cfg.get("hash_interval", 30)))
	_load_epoch = 0
	_local_loaded = false
	_peer_loaded = false
	_peer_acked = false
	_load_lost = false
	_loaded_ticks = 0
	_loaded_sends = 0
	## 改本机占哪一边。房主在自己那边决定，客机从 START 里拿到相反的一边：
	## 主客场是网络角色，P1/P2 是队伍坑位，两者不绑定。
	## 必须在开打前调：接管关系跟着改，之前的记录不受影响。

func set_local_side(side: String) -> void:
	if side != "p1" and side != "p2":
		return
	local_port = side
	remote_port = "p2" if side == "p1" else "p1"
	if buffer != null and state != State.STOPPED:
		buffer.set_remote_port(remote_port, true)
		buffer.set_remote_port(local_port, false)
		## 选人完成：记下本机阵容并发给对端。丢包由 tick 里的重发补上。

func set_local_picks(ids: Array) -> void:
	if ids.size() != NetWire.PICK_SLOTS:
		push_error("NetSession: 阵容必须是 %d 项（3 角色 + 3 秘卷 + 3 通灵）" % NetWire.PICK_SLOTS)
		return
	local_picks = ids.duplicate()
	_send_pick()

func has_peer_picks() -> bool:
	return peer_picks.size() == NetWire.PICK_SLOTS
	## 房主在双方阵容都到齐后开局。附加块由调用方拼（协议层不解释它），
	## seed 已经在 begin 里取好，随这一包下发。

func host_begin(extra: PackedByteArray) -> void:
	if role != Role.HOST or state != State.PICKING:
		return
		# 按实测往返延迟把锁步窗口抬到够用：窗口小于单程延迟时闸门每帧都要等，
		# 整局会被拖成慢动作。START 会把最终值带给客机，两端必须用同一个。
	var suggested: int = suggested_input_delay()
	if suggested > input_delay:
		input_delay = suggested
	start_extra = extra
	_start_sent = true
	state = State.RUNNING
	_got_remote_data = true
	_send_start_packet()
	started.emit(_start_info())
	## 开始握手。客机发 READY 报到，房主回 READY 表示连上，双方进 PICKING；
	## 各自上传阵容后，房主收齐再下发 START，两端进 RUNNING。

func begin() -> void:
	if _transport == null or buffer == null:
		push_error("NetSession: 缺少传输层或输入缓冲，无法开局")
		state = State.STOPPED
		return
		# 本机有 optional=false 的插件加载失败：两端插件集不可能一致，
		# 缺的那部分还可能正是判定所需，别让对面跟着开一局废的。
	if _local_plugin_boot_blocked():
		push_error("NetSession: 本机必需插件加载失败，拒绝开局")
		state = State.STOPPED
		stopped.emit(EndReason.PLUGIN_BLOCKED)
		if _transport != null:
			_transport.stop()
		return
	if peer_ip == "" or peer_port <= 0:
		push_error("NetSession: 缺少对端地址")
		state = State.STOPPED
		return
	state = State.HANDSHAKE
	_start_sent = false
	_got_remote_data = false
	local_picks.clear()
	peer_picks.clear()
	_got_remote_frame = false
	_seeded = false
	_handshake_ticks = 0
	_wait_ticks = 0
	_idle_ticks = 0
	_ping_ticks = 0
	_waiting = false
	_lost_announced = false
	_remote_end = EndReason.NONE
	_last_sim_frame = -1
	holes_filled = 0
	missing_samples = 0
	_remote_frame_min = -1
	_remote_frame_max = -1
	_gate_diag_done = false
	_local_loaded = false
	_peer_loaded = false
	_peer_acked = false
	_load_lost = false
	_loaded_ticks = 0
	_loaded_sends = 0
	_local_records.clear()
	_local_hashes.clear()
	_remote_hashes.clear()
	_hash_checked.clear()
	_max_sim_frame = 0
	_mismatch_streak = 0
	_diverged = false
	_resync_left = 0
	_resync_ticks = 0
	rtt_ms = -1
	rtt_samples = 0
	_rtt_window.clear()
	_tx_active = false
	_tx_chunks.clear()
	_tx_cursor = 0
	_rx_reset()
	_stalled = false
	if role == Role.HOST and seed < 0:
		seed = randi() % 2147483647
	if plugin_descriptor.is_empty():
		plugin_descriptor = _local_plugin_descriptor()
	_peer_plugin_descriptor = {}
	_plugin_checked = false
	buffer.set_remote_port(remote_port, true)
	buffer.set_remote_port(local_port, false)
	_send_ready()
	## 新一局归零输入表。与 MatchConfig.begin_battle_tick 成对调用：
	## 上一局第 0 帧的记录若留着，这一局开局就会被当成已到齐。

func reset_frames() -> void:
	_local_records.clear()
	_local_hashes.clear()
	_remote_hashes.clear()
	_hash_checked.clear()
	_seeded = false
	_wait_ticks = 0
	_idle_ticks = 0
	_ping_ticks = 0
	_lost_announced = false
	_last_sim_frame = -1
	holes_filled = 0
	missing_samples = 0
	_remote_frame_min = -1
	_remote_frame_max = -1
	_gate_diag_done = false
	# 帧号从这个点重新数：上一局迟到的对账包与重同步请求都不再属于这一局。
	_max_sim_frame = 0
	_mismatch_streak = 0
	_diverged = false
	_resync_left = 0
	_resync_ticks = 0
	# 换局不牵涉状态快照：上一局的片清掉，免得拼进新局的表里。
	_rx_reset()
	_stalled = false
	_set_waiting(false)
	# 加载屏障
	#
	# 场景切换与资源加载的耗时两端差得很远（手机一次十几秒，PC 一两秒）。先加载完的
	# 一方如果直接进战斗，会先播完入场动画再停在第 0 帧等对端，画面与两边的时间轴
	# 都是错开的。所以进入战斗之前交换一次 LOADED：两端都加载完，才一起切场景。
	## 开始一段加载时调，两端各自在自己进入加载界面的那一刻调一次。
	## 世代号加一，用来把上一局迟到的完成包挡掉。

func begin_load_sync() -> void:
	_load_epoch += 1
	_local_loaded = false
	_peer_loaded = false
	_peer_acked = false
	_load_lost = false
	_loaded_ticks = 0
	_loaded_sends = 0
	## 本端战斗资源加载完成。幂等，重复调只发一次；之后 tick 按间隔重发，
	## 直到对端确认收到。UDP 丢一包就靠重发补上。

func mark_loaded() -> void:
	if _local_loaded:
		return
	_local_loaded = true
	_loaded_sends = 1
	_send_loaded()
	## 对端是否已经加载完。

func is_peer_loaded() -> bool:
	return _peer_loaded
	## 加载屏障里等待超时：对端安静得太久，按已经掉线处理。

func load_wait_lost() -> bool:
	return _load_lost

func is_stopped() -> bool:
	return state == State.STOPPED
	# 每 tick
	## 每逻辑 tick 调一次。sim_frame 必须等于 MatchConfig.logic_frame，
	## 且要在本帧设备采样之后、实体 tick 之前。
	## stepping 为假表示还没进战斗（加载、入场），本帧采样不属于任何逻辑帧。

func tick(sim_frame: int, stepping: bool = true) -> void:
	if state == State.IDLE or state == State.STOPPED:
		return
	var before: int = packets_received
	_poll()
	if state == State.STOPPED:
		return
	if diag != null:
		diag.tick(self)
	if packets_received == before:
		_idle_ticks += 1
	else:
		_idle_ticks = 0
		# 断线不立刻判死：先提示，接得上就接着打。真正的判死放到 gate 里。
	if _idle_ticks >= LINK_STALL_HINT_TICKS and not _stalled:
		_stalled = true
		link_stalled.emit(true)
	elif _idle_ticks == 0 and _stalled:
		_stalled = false
		link_stalled.emit(false)
		# 状态快照：先按节奏把本轮剩下的片送完，再按间隔整份重发，直到收到对端回执。
	if _tx_active:
		if _tx_cursor < _tx_chunks.size():
			_pump_state()
		else:
			_tx_ticks += 1
			if _tx_ticks % STATE_RESEND_TICKS == 0:
				_tx_rounds += 1
				if _tx_rounds >= STATE_MAX_ROUNDS:
					_tx_active = false
					push_warning("[联机] 状态快照发了 %d 轮没收到回执，放弃" % _tx_rounds)
				else:
					_send_state_round()
	if state == State.HANDSHAKE or state == State.PICKING:
		_resend_handshake()
		if state == State.HANDSHAKE:
			return
	if stepping and sim_frame > _max_sim_frame:
		_max_sim_frame = sim_frame
		# 重同步请求连发几次：对端可能正卡在加载里，丢一包就只剩自己重开。
	if _resync_left > 0:
		_resync_ticks += 1
		if _resync_ticks % RESYNC_RESEND_TICKS == 0:
			_resync_left -= 1
			_send_resync()
			# START 可能丢包：对面还没回过任何包之前一直重发。
	if _start_sent and not _got_remote_data:
		_resend_handshake()
		# 加载屏障：完成包按间隔重发，直到对端确认收到；等太久没有任何包就按掉线处理。
		# 这段没有 gate 调用，掉线判据得单独补在这里，否则黑屏会一直等下去。
	if _local_loaded and not _peer_acked:
		_loaded_ticks += 1
		if _loaded_ticks % LOADED_RESEND_TICKS == 0 and _loaded_sends < LOADED_MAX_SENDS:
			_loaded_sends += 1
			_send_loaded()
		if _idle_ticks >= LOAD_WAIT_LOST_TICKS and not _load_lost:
			_load_lost = true
			remote_lost.emit(0)
	if not stepping:
	# 没进战斗就不落帧、不发输入包：这一整段采样没有对应的逻辑帧号，
	# 发出去会让对方拿错号的记录过闸；但不发包又会让先开打的一方把
	# LOST_TICKS 耗光，所以要发心跳。
		_send_ping()
		return
		# 状态同步会把逻辑帧直接跳到快照那一帧。跳过的几帧在本机没有落过记录，
		# 而落帧按 sim + input_delay 存：跳一格就在表里留一个洞（第 1320 帧冻住、
		# 回来直接走 1322，就缺了第 1324 帧）。闸门走到洞上时对端发不出这一帧，
		# 本机也永远等不到它，只能互相干等。这里在跳帧的当口把跳过的帧一次补齐。
	if _last_sim_frame >= 0 and sim_frame > _last_sim_frame + 1:
		for skipped in range(_last_sim_frame + 1, sim_frame):
			_capture_local(skipped)
	_last_sim_frame = sim_frame
	if not _local_records.has(sim_frame + input_delay):
		_capture_local(sim_frame)
	_send_input_window(sim_frame)
	## 这一帧能不能推进。本机记录与远端记录都在才算到齐；缺帧时按 tick 累计，
	## 过 WAIT_HINT_TICKS 提示等待。掉线按“还有没有包”判：连续 LOST_TICKS 没有任何包
	## 才报掉线，有包却一直缺同一帧则等满 GATE_STALL_TICKS 才报。
	## 收到过对端第一条战斗帧记录之前不按 LOST_TICKS 判：慢机在大场面加载时主线程
	## 被占住，连心跳都发不出来，那段沉默不是掉线。

func gate(frame: int) -> bool:
	if state != State.RUNNING or buffer == null:
		return false
	var local_ok: bool = _local_records.has(frame)
	var remote_ok: bool = buffer.has_port_frame(remote_port, frame)
	if local_ok and remote_ok:
		if _wait_ticks > 0:
			_wait_ticks = 0
			_lost_announced = false
			_gate_diag_done = false
			_set_waiting(false)
		return true
	_wait_ticks += 1
	# 本机缺这一帧，而且不是跳帧那一刻补得上的：落帧只会往后写，等下去也不会自己出现。
	# 过了几个 tick 还没补上就按最近一次采样补一条 —— 两端各自只补自己这一端，
	# 对端拿到的是本端发过去的记录，所以补完两端都能过闸。
	if not local_ok and _wait_ticks >= HOLE_FILL_TICKS:
		_capture_local(frame - input_delay)
		local_ok = _local_records.has(frame)
		if local_ok:
			holes_filled += 1
			if holes_filled == 1:
				push_warning("[联机] 第 %d 帧本机记录缺失，已按最近采样补上" % frame)
			if buffer.has_port_frame(remote_port, frame):
				_wait_ticks = 0
				_lost_announced = false
				_gate_diag_done = false
				_set_waiting(false)
				return true
				# 判死用的是“对端真的没了”这条线，不是几秒钟没包。断几秒能接上的，
				# 状态从来没分叉，恢复发包后接着走，不需要任何补救。
	var silent_lost: bool = _got_remote_frame and _idle_ticks >= LINK_GIVEUP_TICKS
	if silent_lost or _wait_ticks >= GATE_STALL_TICKS:
		if not _lost_announced:
			_lost_announced = true
			remote_lost.emit(frame)
	elif _wait_ticks >= WAIT_HINT_TICKS:
		if _wait_ticks == WAIT_HINT_TICKS and not _gate_diag_done:
			_gate_diag_done = true
			_gate_stall_report(frame, local_ok, remote_ok)
		_set_waiting(true)
	return false
	## 卡闸的第一现场：缺的是本机记录还是远端记录，两边表各自覆盖到哪一帧。
	## 缺本机是落帧问题，缺远端是丢包或对端没发 —— 两种情况处理完全不同。

func _gate_stall_report(frame: int, local_ok: bool, remote_ok: bool) -> void:
	var local_min: int = -1
	var local_max: int = -1
	if not _local_records.is_empty():
		var keys: Array = _local_records.keys()
		keys.sort()
		local_min = int(keys[0])
		local_max = int(keys[keys.size() - 1])
	push_warning("[联机] 第 %d 帧卡在闸门：本机记录%s / 远端记录%s | 本机 %d..%d 远端 %d..%d | 输入延迟 %d 补洞 %d 缺采样 %d" % [
		frame,
		"有" if local_ok else "缺",
		"有" if remote_ok else "缺",
		local_min, local_max,
		_remote_frame_min, _remote_frame_max,
		input_delay, holes_filled, missing_samples,
	])
	## 交本帧的逻辑哈希做对账。摘要只取前 8 字节，两端截法一致。

func submit_hash(frame: int, digest: PackedByteArray) -> void:
	if state != State.RUNNING:
		return
	if _hash_checked.has(frame):
		return
	_local_hashes[frame] = NetWire.hash_bytes(digest)
	_send(NetWire.encode_control(NetWire.TYPE_HASH, frame, NetWire.encode_hash(digest)))
	_compare_hash(frame)
	## 请两端一起重开这一局。幂等：已经发过就不再发，免得一帧一路重开。
	## 真正的重开动作由 arena 按同一个流程在两端各做一次，会话层只负责通知。

func request_resync(frame: int) -> void:
	if state != State.RUNNING or _resync_left > 0:
		return
	_resync_left = RESYNC_SENDS - 1
	_resync_ticks = 0
	_send_resync_at(frame)
	## 按实测往返延迟推荐的输入延迟，-1 表示样本还不够。
	## 锁步闸门要第 F+1 帧的远端记录，对端在第 F+1-D 拍才发得出来，
	## 所以单程延迟超过 D-1 帧就会一直等 —— 整局按网络速度慢放。
	##
	## 取窗口的 75 分位而不是峰值：中继排队抖一下就会在 8 个样本里冒一个尖峰，
	## 按峰值算会把这一个尖峰的余量摊到之后每一帧上，全程多出几个逻辑帧的延迟。
	## 留一帧余量给采样与发包的时刻差，落在分位之外的那几次抖动由四帧冗余补包兜住。

func suggested_input_delay() -> int:
	if rtt_samples < 3 or _rtt_window.is_empty():
		return -1
	var sorted: Array = _rtt_window.duplicate()
	sorted.sort()
	var idx: int = int(ceil(float(sorted.size()) * 0.75)) - 1
	var typical: int = maxi(int(sorted[clampi(idx, 0, sorted.size() - 1)]), 1)
	# 单程按往返的一半估，向上取整到逻辑帧。
	var one_way_ticks: int = ceili(float(typical) / 1000.0 * 30.0 * 0.5)
	return clampi(one_way_ticks + 1, INPUT_DELAY_MIN, INPUT_DELAY_MAX)
	## 开局日志用：往返延迟的中位数与峰值，配合实际选中的输入延迟看这一局的底线。

func rtt_report() -> Dictionary:
	var median: int = -1
	var peak: int = -1
	if not _rtt_window.is_empty():
		var sorted: Array = _rtt_window.duplicate()
		sorted.sort()
		median = int(sorted[sorted.size() / 2])
		peak = int(sorted[sorted.size() - 1])
	return {
		"median": median,
		"peak": peak,
		"samples": _rtt_window.size(),
	}
	## 对账是否已经确认分叉。

func is_diverged() -> bool:
	return _diverged
	## 状态同步完成后调：分叉标记与对账表清干净，下一帧开始重新比对。
	## 只清对账相关的，输入记录表一根不动 —— 那些记录下面还要接着用。

func clear_divergence() -> void:
	_mismatch_streak = 0
	_diverged = false
	_resync_left = 0
	_resync_ticks = 0
	# 对齐之前那几条对不上的摘要留着会让同一帧再报一次。
	_local_hashes.clear()
	_remote_hashes.clear()
	_hash_checked.clear()
	# 状态快照
	#
	# 分叉不再把这一局作废。发送端把整场状态抓成一段字节，切片送给对端；
	# 对端装回去、把逻辑帧号对齐，两边从这一帧接着打。血量、位置、连段、
	# 冷却、命中记录全部保留 —— 相当于把对面那一刻的战场原样搬过来。
	## 把一份快照送到对端。整份切片发送，之后每 STATE_RESEND_TICKS 重发一轮，
	## 收到对端回执才停。抓状态是调用方的事，会话层只管送。

func send_state(frame: int, bytes: PackedByteArray) -> void:
	if state != State.RUNNING or bytes.is_empty():
		return
	_tx_tid = (_tx_tid + 1) & 0xFF
	_tx_frame = frame
	_tx_chunks = _split_state(bytes)
	_tx_ticks = 0
	_tx_rounds = 0
	_tx_active = true
	_send_state_round()

func _split_state(bytes: PackedByteArray) -> Array:
	var chunks: Array = []
	var step: int = NetWire.STATE_CHUNK_SIZE
	var i: int = 0
	while i < bytes.size():
		var end: int = mini(i + step, bytes.size())
		chunks.append(bytes.slice(i, end))
		i = end
	if chunks.is_empty():
		chunks.append(PackedByteArray())
	return chunks
	## 开一轮：片号归零，先送一小批，剩下的由 tick 按 STATE_CHUNKS_PER_TICK 接着推。

func _send_state_round() -> void:
	_tx_cursor = 0
	_pump_state()
	## 按节奏送一批。片号不去重也不跳号：收端按片号落位，重复片自己丢。

func _pump_state() -> void:
	var total: int = 0
	for c in _tx_chunks:
		total += c.size()
	var sent: int = 0
	while _tx_cursor < _tx_chunks.size() and sent < STATE_CHUNKS_PER_TICK:
		var i: int = _tx_cursor
		_send(NetWire.encode_state_chunk(
			_tx_tid, _tx_frame, i, _tx_chunks.size(), total, _tx_chunks[i]
		))
		_tx_cursor += 1
		sent += 1
		## 还有一份快照在重发。arena 用它判断状态同步有没有收尾。

func is_state_sending() -> bool:
	return _tx_active
	## 收端装完快照的回执。matched 为假表示装上了但与发送端摘要仍不一致。

func confirm_state_applied(matched: bool) -> void:
	var payload := PackedByteArray()
	payload.resize(1)
	payload[0] = 1 if matched else 0
	_send(NetWire.encode_control(NetWire.TYPE_STATE_DONE, 0, payload))

func _rx_reset() -> void:
	_rx_tid = -1
	_rx_frame = 0
	_rx_count = 0
	_rx_total = 0
	_rx_parts.clear()
	_rx_got = 0

func _handle_state_chunk(frame: int, payload: PackedByteArray) -> void:
	var chunk := NetWire.decode_state_chunk(payload)
	if not chunk["ok"]:
		packets_ignored += 1
		return
	var tid: int = int(chunk["tid"])
	if _rx_tid != tid:
		_rx_reset()
		_rx_tid = tid
		_rx_frame = frame
		_rx_count = int(chunk["count"])
		_rx_total = int(chunk["total"])
		_rx_parts.resize(_rx_count)
	if _rx_count <= 0 or _rx_parts.size() != _rx_count:
		packets_ignored += 1
		return
	var index: int = int(chunk["index"])
	if _rx_parts[index] != null:
	# 重发轮次里的重复片，直接丢；但整份已经装过了要再回一次执，
	# 否则发送端会一直重发到上限。
		if tid == _rx_applied_tid:
			confirm_state_applied(true)
		return
	_rx_parts[index] = chunk["data"]
	_rx_got += 1
	if _rx_got < _rx_count:
		return
	var bytes := PackedByteArray()
	for part in _rx_parts:
		if part == null:
			return
		bytes.append_array(part)
	if bytes.size() != _rx_total:
		push_warning("[联机] 状态快照长度不符：%d / %d" % [bytes.size(), _rx_total])
		_rx_reset()
		return
	_rx_applied_tid = tid
	state_received.emit(_rx_frame, bytes)

func _handle_state_done(payload: PackedByteArray) -> void:
	var ok: bool = payload.size() >= 1 and int(payload[0]) == 1
	_tx_active = false
	_tx_chunks.clear()
	_tx_cursor = 0
	state_done_received.emit(ok, ok)
	if not ok:
		push_warning("[联机] 对端装完状态后摘要仍不一致")
		## 结束会话并收掉传输层。会话是传输层的唯一持有者：回菜单再开一局时，
		## 虚拟网卡、UDP 端口与桥接线程都要跟着放掉，否则第二次启动会撞端口。
		## END 先入队再停，桥接的工作线程按顺序处理，对端能收到这一包。

func stop(reason: int = EndReason.LOCAL_QUIT) -> void:
	if state != State.IDLE and state != State.STOPPED:
		_send(NetWire.encode_control(NetWire.TYPE_END, 0, NetWire.encode_end(reason)))
		state = State.STOPPED
		stopped.emit(reason)
	else:
		state = State.STOPPED
	if _transport != null:
		_transport.stop()

func is_running() -> bool:
	return state == State.RUNNING
	## 本机是否已经落下这一帧的记录。

func has_local_frame(frame: int) -> bool:
	return _local_records.has(frame)
	## 远端这一帧是否已经到齐。

func has_remote_frame(frame: int) -> bool:
	return buffer != null and buffer.has_port_frame(remote_port, frame)

func status() -> Dictionary:
	return {
		"state": state,
		"role": role,
		"seed": seed,
		"input_delay": input_delay,
		"map_name": map_name,
		"waiting": _waiting,
		"wait_ticks": _wait_ticks,
		"remote_lost": _lost_announced,
		"packets_sent": packets_sent,
		"packets_received": packets_received,
		"frames_written": frames_written,
		"hash_checks": hash_checks,
		"hash_mismatches": hash_mismatches,
		"mismatch_streak": _mismatch_streak,
		"diverged": _diverged,
		"rtt_ms": rtt_ms,
		"rtt_samples": rtt_samples,
		"holes_filled": holes_filled,
		"missing_samples": missing_samples,
		"diag": diag.summary() if diag != null else "",
	}
	# 本机记录落帧

func _capture_local(sim_frame: int) -> void:
	var src: Dictionary = buffer.sampled_port_frame(local_port, sim_frame)
	if src.is_empty():
	# 跳帧后补落的那几帧本来就没采样过。取最近一次更早的采样顶上：
	# 顶多让这一端晚一帧松手，比整局卡死强。两端各自只负责自己的端口，
	# 补出来的记录照样发给对端，不会一边补一边不补。
		src = _nearest_sample(sim_frame)
	if src.is_empty():
		missing_samples += 1
	if not _seeded:
		_seeded = true
		# 帧 0..D-1 没有更早的采样可用，用第 0 帧的采样补满，沿只留在第 0 帧。
		for offset in input_delay:
			_write_frame(offset, src, offset == 0)
	_write_frame(sim_frame + input_delay, src, true)
	## 取 frame 之前最近的一条本机采样。最多往回找 SAMPLE_FALLBACK_FRAMES 帧，
	## 再早的记录与当前输入无关，拿去补反而会按着旧方向多走几步。

func _nearest_sample(frame: int) -> Dictionary:
	for back in range(1, SAMPLE_FALLBACK_FRAMES + 1):
		var probe: int = frame - back
		if probe < 0:
			break
		var src: Dictionary = buffer.sampled_port_frame(local_port, probe)
		if not src.is_empty():
			return src
	return {}

func _write_frame(frame: int, src: Dictionary, with_edges: bool) -> void:
	if _local_records.has(frame):
		return
	var held := int(src.get("held", 0)) & 0x1FF
	var edges: int = (int(src.get("edges", 0)) & 0x1FF) if with_edges else 0
	var touch: int = (int(src.get("touch", 0)) & 0x1FF) if with_edges else 0
	var move_v := Vector2i(src.get("move", Vector2i.ZERO))
	var analog_v: Vector2 = src.get("analog", Vector2.ZERO)
	var record := {
		"frame": frame,
		"held": held,
		"edges": edges,
		"touch": touch,
		"move": move_v,
		"analog": analog_v,
	}
	_local_records[frame] = record
	buffer.feed_port_frame(local_port, frame, held, edges, touch, move_v, analog_v)
	## 开打前的心跳：零载荷控制包，只为让对端知道本端还活着。
	## 先开打的一方会在等对方加载时一直过不了闸，靠它把 _idle_ticks 压住。
	## 起始帧号字段顺带当往返测量的序号用，对端原样回显。

func _send_ping() -> void:
	_ping_ticks += 1
	if _ping_ticks % PING_TICKS != 0:
		return
	_ping_nonce = Time.get_ticks_msec() & 0xFFFFFFFF
	_send(NetWire.encode_control(NetWire.TYPE_PING, _ping_nonce))
	## 对端回显带来一个往返样本。只认最新那一包的序号：迟到的旧回显会把延迟算大。

func _note_rtt(nonce: int) -> void:
	if nonce != _ping_nonce:
		return
	var now: int = Time.get_ticks_msec() & 0xFFFFFFFF
	var rtt: int = now - nonce
	if rtt < 0:
		rtt += 0x100000000
	if rtt <= 0 or rtt > 5000:
		return
	rtt_ms = rtt if rtt_ms < 0 else int(round(float(rtt_ms) * 0.5 + float(rtt) * 0.5))
	rtt_samples += 1
	_rtt_window.append(rtt)
	while _rtt_window.size() > RTT_WINDOW:
		_rtt_window.pop_front()
		## 每 tick 重发最近 RECORDS_PER_PACKET 帧：丢一包下一包补，收端按帧号覆盖。
		##
		## 开局前 input_delay 个 tick 把窗口低端拉到第 0 帧。0..input_delay-1 是补帧，
		## 而常规窗口低端是 sim_frame + input_delay - 3：输入延迟大于 3 时，只带最近
		## 几帧会让这几帧永远进不了任何一包，对端永久缺第 1 帧，一直卡在“等待对端输入”。
		## 输入延迟按 RTT 抬到 10 就会撞上，所以这一段必须整段补发。

func _send_input_window(sim_frame: int) -> void:
	var base: int = sim_frame + input_delay
	var head: int = base
	if not _local_records.has(head):
	# 这一帧该有的记录还没落上（跳帧补洞的那几拍，或者采样确实缺了）。
	# 整包不发就等于静默：对端按“多久没有任何包”判掉线，其实本端还活着。
	# 往回找一个最近的记录当窗口头，把手上有的先送出去。
		head = -1
		for back in range(1, NetWire.RECORDS_PER_PACKET * 4 + 1):
			var probe: int = base - back
			if probe < 0:
				break
			if _local_records.has(probe):
				head = probe
				break
		if head < 0:
			return
	var low: int = head - (NetWire.RECORDS_PER_PACKET - 1)
	if sim_frame < input_delay:
		low = 0
	low = maxi(low, 0)
	# 记录偶有缺口（那一 tick 没采到本机输入）就只发到缺口之上。
	var start: int = head
	var records: Array = []
	while start >= low and _local_records.has(start):
		records.push_front(_local_records[start])
		start -= 1
	start += 1
	_send(NetWire.encode_packet(NetWire.TYPE_INPUT, start, records))
	# 收包

func _poll() -> void:
	if _transport == null:
		return
	var incoming: Array = _transport.poll()
	for item in incoming:
		packets_received += 1
		var bytes = item.get("bytes", PackedByteArray())
		if bytes is PackedByteArray and not bytes.is_empty():
			_handle_packet(bytes)

func _handle_packet(bytes: PackedByteArray) -> void:
	if bytes.size() < NetWire.HEADER_SIZE:
		packets_ignored += 1
		return
	if int(bytes[0]) != NetWire.VERSION:
		packets_ignored += 1
		return
	var type := int(bytes[1])
	if type == NetWire.TYPE_INPUT:
		var packet := NetWire.decode_packet(bytes)
		if not packet["ok"]:
			packets_ignored += 1
			return
		_apply_input(packet)
		_got_remote_data = true
		_got_remote_frame = true
	elif type == NetWire.TYPE_READY:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_handle_ready(control["payload"])
	elif type == NetWire.TYPE_PICK:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_handle_pick(control["payload"])
	elif type == NetWire.TYPE_START:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_handle_start(control["payload"])
	elif type == NetWire.TYPE_HASH:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_handle_hash(int(control["start_frame"]), control["payload"])
		_got_remote_data = true
		# 心跳只用来证明对端还在。packets_received 已计数，_idle_ticks 的复位靠它。
		# 收到就原样回显一包，供对端量往返延迟。
	elif type == NetWire.TYPE_PING:
		_got_remote_data = true
		var control := NetWire.decode_control(bytes)
		if control["ok"]:
			_send(NetWire.encode_control(NetWire.TYPE_PONG, int(control["start_frame"])))
	elif type == NetWire.TYPE_PONG:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_got_remote_data = true
		_note_rtt(int(control["start_frame"]))
	elif type == NetWire.TYPE_DIAG:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_got_remote_data = true
		if diag != null:
			diag.ingest_peer_text(control["payload"].get_string_from_utf8())
	elif type == NetWire.TYPE_LOADED:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_handle_loaded(int(control["start_frame"]))
		_got_remote_data = true
	elif type == NetWire.TYPE_RESYNC:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_got_remote_data = true
		resync_requested.emit(int(control["start_frame"]))
	elif type == NetWire.TYPE_STATE_CHUNK:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_got_remote_data = true
		_handle_state_chunk(int(control["start_frame"]), control["payload"])
	elif type == NetWire.TYPE_STATE_DONE:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_got_remote_data = true
		_handle_state_done(control["payload"])
	elif type == NetWire.TYPE_END:
		var control := NetWire.decode_control(bytes)
		if not control["ok"]:
			packets_ignored += 1
			return
		_remote_end = NetWire.decode_end(control["payload"])
		state = State.STOPPED
		stopped.emit(_remote_end if _remote_end != EndReason.NONE else EndReason.PEER_QUIT)
	else:
		packets_ignored += 1

func _apply_input(packet: Dictionary) -> void:
	for record in packet["records"]:
		var rec_frame: int = int(record["frame"])
		if _remote_frame_min < 0 or rec_frame < _remote_frame_min:
			_remote_frame_min = rec_frame
		if rec_frame > _remote_frame_max:
			_remote_frame_max = rec_frame
		var move_v := Vector2i(record.get("move", Vector2i.ZERO))
		buffer.feed_port_frame(
			remote_port,
			int(record["frame"]),
			int(record["held"]),
			int(record["edges"]),
			int(record["touch"]),
			move_v,
			record.get("analog", Vector2.ZERO)
		)
		frames_written += 1
		# 握手
		## READY 三个阶段复用：
		## 握手阶段 —— 客机报到，房主回一包表示连上，双方进 PICKING；
		## 选人阶段 —— 房主每收到一次都补回执，客机的 READY 丢了能重来；
		## 已开局 —— 只可能是 START 丢了，立刻补发。

func _handle_ready(payload: PackedByteArray) -> void:
	_got_remote_data = true
	# 插件集只在握手阶段判一次：选人/开局阶段的重发包不该反复触发差异提示。
	if not _plugin_checked and (state == State.HANDSHAKE or state == State.PICKING):
		_plugin_checked = true
		if not _check_plugin_set(payload):
			return
	if role == Role.HOST:
		if state == State.HANDSHAKE:
			state = State.PICKING
			_send_ready()
			connected.emit()
		elif state == State.PICKING:
			_send_ready()
		elif state == State.RUNNING and _start_sent:
			_send_start_packet()
		return
		# 客机：房主的 READY 就是“连上了”的回执。
	if state == State.HANDSHAKE:
		state = State.PICKING
		connected.emit()
	elif state == State.PICKING and local_picks.size() == NetWire.PICK_SLOTS:
		_send_pick()

func _handle_start(payload: PackedByteArray) -> void:
	if role != Role.GUEST or (state != State.HANDSHAKE and state != State.PICKING):
		return
	var info := NetWire.decode_start(payload)
	if not info["ok"] or int(info["version"]) != NetWire.VERSION:
		stop(EndReason.PROTOCOL)
		return
	input_delay = clampi(int(info["input_delay"]), 0, 30)
	seed = int(info["seed"])
	map_name = String(info["map_name"])
	start_extra = info["extra"]
	state = State.RUNNING
	_got_remote_data = true
	_send_ready()
	started.emit(_start_info())

func _resend_handshake() -> void:
	_handshake_ticks += 1
	if _handshake_ticks % HANDSHAKE_RESEND_TICKS != 0:
		return
	if role == Role.HOST:
		if state == State.PICKING:
			_send_ready()
		elif _start_sent:
			_send_start_packet()
		return
	if state == State.HANDSHAKE:
		_send_ready()
	elif state == State.PICKING and local_picks.size() == NetWire.PICK_SLOTS:
		_send_pick()
		## 选人载荷。丢一包下一包补，所以整包重发就够，不做分片。

func _send_pick() -> void:
	if local_picks.size() != NetWire.PICK_SLOTS:
		return
	_send(NetWire.encode_control(NetWire.TYPE_PICK, 0, NetWire.encode_picks(local_picks)))

func _handle_pick(payload: PackedByteArray) -> void:
	var ids := NetWire.decode_picks(payload)
	if ids.is_empty():
		packets_ignored += 1
		return
	_got_remote_data = true
	peer_picks = ids
	if role == Role.HOST and state == State.RUNNING:
	# 客机还在等 START，它发的每一包选人都是“我没收到”，补一包。
		_send_start_packet()
	peer_picks_received.emit(ids)
	# 加载屏障包
	## 世代号对不上的一律丢掉：上一局的重发包会晚到，认了它就会在对方还没加载完
	## 的时候自己先进战场。确认位也只认世代对得上的包。

func _handle_loaded(value: int) -> void:
	if (value & NetWire.LOAD_EPOCH_MASK) != (_load_epoch & NetWire.LOAD_EPOCH_MASK):
		packets_ignored += 1
		return
	_peer_loaded = true
	if (value & NetWire.LOAD_FLAG_ACK) != 0:
		_peer_acked = true
		## 已经收到对端完成包时带上确认位，对端据此停手。不带这一位的话，
		## 自己那一包一旦丢了，对端就无从知道，只能发到上限为止。

func _send_loaded() -> void:
	var value: int = _load_epoch & NetWire.LOAD_EPOCH_MASK
	if _peer_loaded:
		value |= NetWire.LOAD_FLAG_ACK
	_send(NetWire.encode_control(NetWire.TYPE_LOADED, value))

func _send_resync() -> void:
	_send_resync_at(_max_sim_frame)

func _send_resync_at(frame: int) -> void:
	_send(NetWire.encode_control(NetWire.TYPE_RESYNC, maxi(0, frame)))
	## 诊断表。纯附加包，老版本收到只会当未知类型丢掉，不影响锁步。

func send_diag_text(text: String) -> void:
	if state == State.IDLE or state == State.STOPPED or text == "":
		return
	_send(NetWire.encode_control(NetWire.TYPE_DIAG, 0, text.to_utf8_buffer()))
	# 哈希对账

func _handle_hash(frame: int, payload: PackedByteArray) -> void:
	if state != State.RUNNING:
		return
		# 换局与重同步都会把帧号归零。上一局迟到的对账包帧号比本机大出好几秒，
		# 认下来会在新一局跑到同一帧号时拿旧摘要比较，白白触发一次重同步。
	if frame > _max_sim_frame + HASH_FRAME_LOOKAHEAD:
		packets_ignored += 1
		return
	_remote_hashes[frame] = NetWire.hash_bytes(payload)
	_compare_hash(frame)

func _compare_hash(frame: int) -> void:
	if _hash_checked.has(frame):
		return
	if not _local_hashes.has(frame) or not _remote_hashes.has(frame):
		return
	_hash_checked[frame] = true
	hash_checks += 1
	var local: PackedByteArray = _local_hashes[frame]
	var remote: PackedByteArray = _remote_hashes[frame]
	if local == remote:
		_mismatch_streak = 0
		return
	hash_mismatches += 1
	_mismatch_streak += 1
	# 连续两次对不上才算分叉：一次不一致也可能是取状态的位置差了一帧。
	# 分叉报过一次就不再重复报，状态同步由上层安排，报第二次只会让它重复开始。
	if _mismatch_streak < MISMATCH_CONFIRM or _diverged:
		return
	_diverged = true
	hash_mismatch.emit(frame, local, remote)
	# 发包

func _send_ready() -> void:
	_send(NetWire.encode_control(
		NetWire.TYPE_READY, 0, NetWire.encode_plugin_set(plugin_descriptor)
	))
	## 比对对端 READY 里的插件集。返回 false 表示已终止会话，调用方不要再推进状态。

func _check_plugin_set(payload: PackedByteArray) -> bool:
	var remote := NetWire.decode_plugin_set(payload)
	if not remote["ok"] or int(remote["format"]) != NetWire.PLUGIN_SET_FORMAT:
		stop(EndReason.PROTOCOL)
		return false
	_peer_plugin_descriptor = remote
	var local_plugins: Array = plugin_descriptor.get("plugins", [])
	var diff := NetWire.diff_plugin_sets(
		local_plugins,
		remote["plugins"],
		plugin_descriptor.get("hash", PackedByteArray()),
		remote["hash"]
	)
	if diff["same"]:
		return true
	plugin_mismatch.emit(diff)
	stop(EndReason.PLUGIN_MISMATCH)
	return false
	## 运行期取全局插件注册表。用 get_node 而不是直接写 PluginRegistry，
	## 这样 --script 探针里没有 autoload 也能编译并加载本脚本。
	## 运行期取注册表的 boot_blocked。同样走 get_node，保持探针可编译。

func _local_plugin_boot_blocked() -> bool:
	var loop := Engine.get_main_loop()
	if loop is SceneTree:
		var reg = (loop as SceneTree).root.get_node_or_null("PluginRegistry")
		if reg != null:
			return bool(reg.get("boot_blocked"))
	return false

func _local_plugin_descriptor() -> Dictionary:
	var loop := Engine.get_main_loop()
	if loop is SceneTree:
		var reg = (loop as SceneTree).root.get_node_or_null("PluginRegistry")
		if reg != null and reg.has_method("descriptor"):
			return reg.descriptor()
	return {"hash": PackedByteArray(), "plugins": []}

func _send_start_packet() -> void:
	_send(NetWire.encode_control(
		NetWire.TYPE_START,
		0,
		NetWire.encode_start(seed, input_delay, map_name, start_extra)
	))

func _start_info() -> Dictionary:
	return {
		"role": role,
		"seed": seed,
		"input_delay": input_delay,
		"map_name": map_name,
		"extra": start_extra,
		"local_port": local_port,
		"remote_port": remote_port,
	}

func _send(bytes: PackedByteArray) -> void:
	if _transport == null or peer_ip == "" or peer_port <= 0:
		return
	if _transport.send_to(peer_ip, peer_port, bytes):
		packets_sent += 1

func _set_waiting(value: bool) -> void:
	if _waiting == value:
		return
	_waiting = value
	waiting_changed.emit(value)
