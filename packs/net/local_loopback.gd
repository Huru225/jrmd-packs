extends RefCounted
## 本机假网络：把某个端口的输入记录编码成线上输入包，延迟投递后解码写回 GlobalInputBuffer 的远端记录表，
## 用来在不接传输层的情况下验证编码、打包、冗余补包与输入延迟是否改变模拟结果。
## 真传输层接进来时只把 _wire 换成 socket 的收发包队列，编码与写入两端不动。
## 发送端每逻辑 tick 一包（带最近 NetWire.RECORDS_PER_PACKET 帧），接收端按到达帧号投递、重复帧直接覆盖，不依赖包序。
## 接收端按到达帧号投递，重复帧直接覆盖，不依赖包序。
## 走 preload 而非全局类名：class 缓存未更新时也能加载。

const NetWire := preload("res://plugins/net/net_protocol.gd")
## 被模拟成远端的端口。

var port: String = "p1"
## 输入延迟：第 t 帧采到的操作，记到第 t + delay_frames 帧上使用。
var delay_frames: int = 2
## 模拟网络延迟：第 t 帧发出的包，第 t + network_delay 帧才到。
var network_delay: int = 0
## 非零时每第 N 包丢弃一次，用来验证冗余补包。0 表示不丢。
var drop_every: int = 0

var packets_sent: int = 0
var packets_received: int = 0
var packets_dropped: int = 0
var frames_written: int = 0
## 最近若干条记录，打包时一起发出去。

var _recent: Array = []
## 在途包：[{ arrive: int, bytes: PackedByteArray }]
var _wire: Array = []

func _init(p_port: String = "p1", p_delay_frames: int = 2) -> void:
	port = p_port
	delay_frames = p_delay_frames

func assigned_frame(sim_frame: int) -> int:
	return sim_frame + delay_frames
	## 发送侧：在 sim_frame 采到一条记录，排进包里发出去。

func push_sample(sim_frame: int, source: Dictionary) -> void:
	var record: Dictionary = source.duplicate()
	record["frame"] = assigned_frame(sim_frame)
	_recent.append(record)
	while _recent.size() > NetWire.RECORDS_PER_PACKET:
		_recent.pop_front()
	packets_sent += 1
	if drop_every > 0 and packets_sent % drop_every == 0:
		packets_dropped += 1
		return
	_wire.append({
		"arrive": sim_frame + network_delay,
		"bytes": NetWire.encode_packet(
			NetWire.TYPE_INPUT, int(_recent[0]["frame"]), _recent
		),
	})
	## 接收侧：投递所有到达时间不晚于 sim_frame 的包。返回本次投递的包数。

func pump(sim_frame: int) -> int:
	var delivered := 0
	var pending: Array = []
	for packet in _wire:
		if int(packet["arrive"]) <= sim_frame:
			_deliver(packet["bytes"])
			delivered += 1
		else:
			pending.append(packet)
	_wire = pending
	return delivered

func _deliver(bytes: PackedByteArray) -> void:
	packets_received += 1
	var packet: Dictionary = NetWire.decode_packet(bytes)
	if not packet["ok"] or int(packet["type"]) != NetWire.TYPE_INPUT:
		return
	for record in packet["records"]:
		GlobalInputBuffer.feed_port_frame(
			port,
			int(record["frame"]),
			int(record["held"]),
			int(record["edges"]),
			int(record["touch"]),
			record["move"],
			record["analog"]
		)
		frames_written += 1
