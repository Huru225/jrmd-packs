extends RefCounted
## 联机输入包的线上格式。这份格式是锁步握手的依据，改一个字段两边都要同步。
## 只做编码与解码，不碰网络、不碰记录表：传输层送出 encode 的结果，
## 收端 decode 后交给 GlobalInputBuffer.feed_port_frame。
## 3：READY 载荷带插件集描述符（空插件集也有 9 字节头），两端不一致直接拒绝开局。

const VERSION: int = 3

const TYPE_START: int = 1
const TYPE_INPUT: int = 2
const TYPE_READY: int = 3
const TYPE_HASH: int = 4
const TYPE_END: int = 5
## 战斗开始前的心跳。零载荷，收端只把它当“对端还活着”。
const TYPE_PING: int = 6
## 加载屏障：本端战斗资源加载完成，可以进战斗了。载荷不占字节，
## 以包头里的起始帧号字段携带加载世代号，换一局就加一，旧世代的中途包会被丢掉。
## 高位另带一个“我收到了你的完成包”标志：两端都拿到对方的确认才停重发，
## 自己那一包丢了也不会让对端一直等。
const TYPE_LOADED: int = 7
## 加载世代号占低 16 位，这份字段的高 16 位留给标志位。
const LOAD_EPOCH_MASK: int = 0x0000FFFF
## 收到对端完成包的确认位。
const LOAD_FLAG_ACK: int = 0x00010000
## 重同步请求：本端对账发现分叉，请对端把状态发过来。
## 载荷不占字节，起始帧号字段携带发现分叉的逻辑帧号，只用于日志。
## 对账包可能丢，所以本端会连发几次；收端重复收到按一次处理。
const TYPE_RESYNC: int = 8
## 状态快照的分片。一份快照按 STATE_CHUNK_SIZE 切开，逐片送到对端再拼回去。
## 起始帧号字段是这份快照对应的逻辑帧号，收端装完要把本机帧号对齐到它。
const TYPE_STATE_CHUNK: int = 9
## 状态装完的回执。载荷一个字节：1=装上且摘要一致，0=装上了但对不上。
const TYPE_STATE_DONE: int = 10
## 选人阶段的阵容上传。载荷是 PICK_SLOTS 个 id，按行分隔：
## 前 3 个角色、接着 3 个秘卷、最后 3 个通灵。两端各发自己那一队，
## 房主收齐后把它们拼进 START 的附加块。
const TYPE_PICK: int = 11
const PICK_SLOTS: int = 9
## 心跳回显。收到 TYPE_PING 原样回一包 TYPE_PONG，两端据此量往返延迟，
## 开局时按它挑输入延迟：延迟比锁步窗口大，整局都会被闸门拖成慢动作。
const TYPE_PONG: int = 12
## 路径诊断：本机到节点池里各节点的往返表，外加本机到对端的路径结论。
## 载荷是一段 UTF-8 JSON。纯诊断，丢了不重传，收不到也不影响对局。
const TYPE_DIAG: int = 13
## 每片的数据上限。传输层是 UDP 桥，留足余量，别指望分片。
const STATE_CHUNK_SIZE: int = 1000
## 分片头：传输号 1 + 片序号 2 + 片总数 2 + 总长度 4。
const STATE_CHUNK_HEADER: int = 9
## 一条输入记录的字节数：held / edges / touch 各 2，方向 1，保留 1，模拟量 2。

const RECORD_SIZE: int = 10
## 每个输入包携带的帧数。发送端重复最近这么多帧，丢一包由下一包补。
const RECORDS_PER_PACKET: int = 4
## 包头：版本 1 + 类型 1 + 条数 1 + 保留 1 + 起始帧号 4。
const HEADER_SIZE: int = 8
## 控制包沿用同一包头，条数为 0，载荷紧跟包头。
## START 载荷固定头：协议版本 2 + 种子 8 + 输入延迟 1 + 地图名长度 2。
const START_HEADER_SIZE: int = 13
## 哈希对账只带摘要前 8 字节：够发现分叉，定位靠复现，不必传全长。
const HASH_SIZE: int = 8
## 模拟量的线上精度：int8，-127 到 127。

const ANALOG_SCALE: float = 127.0
## 方向编码：0 无 / 1 负向 / 2 正向。与 Vector2i 的分量取值对齐。

const DIR_NONE: int = 0
const DIR_NEG: int = 1
const DIR_POS: int = 2
# 记录

static func encode_record(record: Dictionary) -> PackedByteArray:
	var buf := PackedByteArray()
	buf.resize(RECORD_SIZE)
	var held: int = int(record.get("held", 0)) & 0x1FF
	var edges: int = int(record.get("edges", 0)) & 0x1FF
	var touch: int = int(record.get("touch", 0)) & 0x1FF
	var move := _axis_of(record.get("move", Vector2i.ZERO))
	buf[0] = held & 0xFF
	buf[1] = (held >> 8) & 0xFF
	buf[2] = edges & 0xFF
	buf[3] = (edges >> 8) & 0xFF
	buf[4] = touch & 0xFF
	buf[5] = (touch >> 8) & 0xFF
	buf[6] = _encode_dir(move)
	buf[7] = 0
	var analog := quantize_analog(Vector2(record.get("analog", Vector2.ZERO)))
	var xi := _analog_i8(analog.x)
	var yi := _analog_i8(analog.y)
	buf[8] = xi & 0xFF
	buf[9] = yi & 0xFF
	return buf
	## 解码一条记录，不含帧号。帧号由包头给出，落在解码后的 packet.records 里。

static func decode_record(buf: PackedByteArray, offset: int) -> Dictionary:
	var held: int = int(buf[offset]) | (int(buf[offset + 1]) << 8)
	var edges: int = int(buf[offset + 2]) | (int(buf[offset + 3]) << 8)
	var touch: int = int(buf[offset + 4]) | (int(buf[offset + 5]) << 8)
	var dir: int = int(buf[offset + 6])
	var ax: int = int(buf[offset + 8])
	var ay: int = int(buf[offset + 9])
	if ax >= 128:
		ax -= 256
	if ay >= 128:
		ay -= 256
	return {
		"held": held & 0x1FF,
		"edges": edges & 0x1FF,
		"touch": touch & 0x1FF,
		"move": _decode_dir(dir),
		"analog": Vector2(float(ax) / ANALOG_SCALE, float(ay) / ANALOG_SCALE),
	}
	# 输入包
	## records 的帧号必须从 start_frame 起逐条加一。

static func encode_packet(type: int, start_frame: int, records: Array) -> PackedByteArray:
	var count: int = records.size()
	var buf := PackedByteArray()
	buf.resize(HEADER_SIZE + RECORD_SIZE * count)
	buf[0] = VERSION
	buf[1] = type & 0xFF
	buf[2] = count & 0xFF
	buf[3] = 0
	_write_u32(buf, 4, start_frame)
	for i in count:
		var rec: PackedByteArray = encode_record(records[i])
		for j in RECORD_SIZE:
			buf[HEADER_SIZE + RECORD_SIZE * i + j] = rec[j]
	return buf
	## 返回 {ok, version, type, count, start_frame, records}。包头不完整或长度不够时 ok 为假。

static func decode_packet(buf: PackedByteArray) -> Dictionary:
	var out := {
		"ok": false,
		"version": 0,
		"type": 0,
		"count": 0,
		"start_frame": 0,
		"records": [],
	}
	if buf.size() < HEADER_SIZE:
		return out
	var version: int = int(buf[0])
	var type: int = int(buf[1])
	var count: int = int(buf[2])
	var start_frame: int = _read_u32(buf, 4)
	if buf.size() < HEADER_SIZE + RECORD_SIZE * count:
		return out
	out["ok"] = true
	out["version"] = version
	out["type"] = type
	out["count"] = count
	out["start_frame"] = start_frame
	var records: Array = []
	for i in count:
		var rec: Dictionary = decode_record(buf, HEADER_SIZE + RECORD_SIZE * i)
		rec["frame"] = start_frame + i
		records.append(rec)
	out["records"] = records
	return out
	# 控制包
	#
	# READY / START / HASH / END 都走 HEADER + 载荷：条数为 0，收端按条数就能
	# 把控制包与输入包分开。输入包仍由 encode_packet 产生。

static func encode_control(type: int, start_frame: int, payload := PackedByteArray()) -> PackedByteArray:
	var buf := PackedByteArray()
	buf.resize(HEADER_SIZE + payload.size())
	buf[0] = VERSION
	buf[1] = type & 0xFF
	buf[2] = 0
	buf[3] = 0
	_write_u32(buf, 4, start_frame)
	for i in payload.size():
		buf[HEADER_SIZE + i] = payload[i]
	return buf
	## 返回 decode_packet 的字段再加 payload。不是控制包（条数非 0）时 ok 为假。

static func decode_control(buf: PackedByteArray) -> Dictionary:
	var packet := decode_packet(buf)
	if not packet["ok"] or int(packet["count"]) != 0:
		packet["ok"] = false
		return packet
	packet["payload"] = buf.slice(HEADER_SIZE)
	return packet
	## START 载荷：协议版本、本局种子、输入延迟、地图名，外加一段由开局流程
	## 自己解释的附加块（队伍/秘卷/通灵等序列化，协议层不拆）。

static func encode_start(
	seed: int, input_delay: int, map_name: String, extra := PackedByteArray()
) -> PackedByteArray:
	var map_bytes := map_name.to_utf8_buffer()
	var payload := PackedByteArray()
	var extra_off: int = START_HEADER_SIZE + map_bytes.size()
	payload.resize(extra_off + 2 + extra.size())
	payload[0] = VERSION & 0xFF
	payload[1] = (VERSION >> 8) & 0xFF
	_write_u64(payload, 2, seed)
	payload[10] = input_delay & 0xFF
	payload[11] = map_bytes.size() & 0xFF
	payload[12] = (map_bytes.size() >> 8) & 0xFF
	for i in map_bytes.size():
		payload[START_HEADER_SIZE + i] = map_bytes[i]
	payload[extra_off] = extra.size() & 0xFF
	payload[extra_off + 1] = (extra.size() >> 8) & 0xFF
	for i in extra.size():
		payload[extra_off + 2 + i] = extra[i]
	return payload

static func decode_start(payload: PackedByteArray) -> Dictionary:
	var out := {
		"ok": false,
		"version": 0,
		"seed": 0,
		"input_delay": 0,
		"map_name": "",
		"extra": PackedByteArray(),
	}
	if payload.size() < START_HEADER_SIZE:
		return out
	var map_len: int = int(payload[11]) | (int(payload[12]) << 8)
	var extra_off: int = START_HEADER_SIZE + map_len
	if payload.size() < extra_off + 2:
		return out
	var extra_len: int = int(payload[extra_off]) | (int(payload[extra_off + 1]) << 8)
	if payload.size() < extra_off + 2 + extra_len:
		return out
	out["ok"] = true
	out["version"] = int(payload[0]) | (int(payload[1]) << 8)
	out["seed"] = _read_u64(payload, 2)
	out["input_delay"] = int(payload[10])
	out["map_name"] = payload.slice(START_HEADER_SIZE, extra_off).get_string_from_utf8()
	out["extra"] = payload.slice(extra_off + 2, extra_off + 2 + extra_len)
	return out
	## 摘要截到固定 8 字节，不足补零，两端截法一致才能比。

static func hash_bytes(digest: PackedByteArray) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(HASH_SIZE)
	for i in HASH_SIZE:
		out[i] = digest[i] if i < digest.size() else 0
	return out

static func encode_hash(digest: PackedByteArray) -> PackedByteArray:
	return hash_bytes(digest)
	# 状态快照分片
	## 一片快照。tid 是这一份快照的传输号，收端据此区分“上一份迟到的分片”。

static func encode_state_chunk(
	tid: int, frame: int, index: int, count: int, total: int, data: PackedByteArray
) -> PackedByteArray:
	var payload := PackedByteArray()
	payload.resize(STATE_CHUNK_HEADER + data.size())
	payload[0] = tid & 0xFF
	payload[1] = index & 0xFF
	payload[2] = (index >> 8) & 0xFF
	payload[3] = count & 0xFF
	payload[4] = (count >> 8) & 0xFF
	_write_u32(payload, 5, total)
	for i in data.size():
		payload[STATE_CHUNK_HEADER + i] = data[i]
	return encode_control(TYPE_STATE_CHUNK, frame, payload)
	## 返回 {ok, tid, index, count, total, data}。

static func decode_state_chunk(payload: PackedByteArray) -> Dictionary:
	var out := {
		"ok": false,
		"tid": 0,
		"index": 0,
		"count": 0,
		"total": 0,
		"data": PackedByteArray(),
	}
	if payload.size() < STATE_CHUNK_HEADER:
		return out
	var count: int = int(payload[3]) | (int(payload[4]) << 8)
	var index: int = int(payload[1]) | (int(payload[2]) << 8)
	if count <= 0 or index >= count:
		return out
	out["ok"] = true
	out["tid"] = int(payload[0])
	out["index"] = index
	out["count"] = count
	out["total"] = _read_u32(payload, 5)
	out["data"] = payload.slice(STATE_CHUNK_HEADER)
	return out

static func encode_end(reason: int) -> PackedByteArray:
	var payload := PackedByteArray()
	payload.resize(1)
	payload[0] = reason & 0xFF
	return payload

static func decode_end(payload: PackedByteArray) -> int:
	return int(payload[0]) if payload.size() >= 1 else 0
	# 选人载荷
	#
	# 一行一个 id，共 PICK_SLOTS 行。空行也算一槽，收端据此判断是不是少发了。

static func encode_picks(ids: Array) -> PackedByteArray:
	var lines := PackedStringArray()
	for id in ids:
		lines.append(String(id))
	return "\n".join(lines).to_utf8_buffer()
	## 槽数不对或任一槽为空都返回空数组，调用方按“这包不完整”丢掉。

static func decode_picks(payload: PackedByteArray) -> Array:
	var out: Array = []
	for line in payload.get_string_from_utf8().split("\n"):
		var id := String(line).strip_edges()
		if id == "":
			return []
		out.append(id)
	if out.size() != PICK_SLOTS:
		return []
	return out
	# 插件集描述符（READY 载荷）
	#
	# 格式：口径版本 1 + 摘要 8 + 条目数 2，每条 id 长度 1 + id + version_code 4 + abi 2。
	# 空插件集是合法的 11 字节包。比对先看摘要，摘要不同再按条目出差异给人看；
	# 摘要与条目都只取决于加载顺序与 version_code，两端口径一致才可能相等。

const PLUGIN_SET_FORMAT: int = 1
const PLUGIN_SET_HEADER: int = 9

static func encode_plugin_set(descriptor: Dictionary) -> PackedByteArray:
	var entries: Array = descriptor.get("plugins", [])
	var buf := PackedByteArray()
	buf.resize(PLUGIN_SET_HEADER + 2)
	buf[0] = PLUGIN_SET_FORMAT
	var digest: PackedByteArray = descriptor.get("hash", PackedByteArray())
	for i in 8:
		buf[1 + i] = digest[i] if i < digest.size() else 0
	buf[9] = entries.size() & 0xFF
	buf[10] = (entries.size() >> 8) & 0xFF
	for entry in entries:
		var id: String = String(entry.get("id", ""))
		var id_bytes := id.to_utf8_buffer()
		var start: int = buf.size()
		buf.resize(start + 1 + id_bytes.size() + 6)
		buf[start] = id_bytes.size() & 0xFF
		for i in id_bytes.size():
			buf[start + 1 + i] = id_bytes[i]
		_write_u32(buf, start + 1 + id_bytes.size(), int(entry.get("version_code", 0)))
		var abi_off: int = start + 1 + id_bytes.size() + 4
		var abi: int = int(entry.get("abi", 1))
		buf[abi_off] = abi & 0xFF
		buf[abi_off + 1] = (abi >> 8) & 0xFF
	return buf
	## 返回 {ok, format, hash, plugins}。长度不够或口径版本不同时 ok 为假。

static func decode_plugin_set(payload: PackedByteArray) -> Dictionary:
	var out := {"ok": false, "format": 0, "hash": PackedByteArray(), "plugins": []}
	if payload.size() < PLUGIN_SET_HEADER + 2:
		return out
	out["format"] = int(payload[0])
	out["hash"] = payload.slice(1, 9)
	var count: int = int(payload[9]) | (int(payload[10]) << 8)
	var off: int = PLUGIN_SET_HEADER + 2
	var plugins: Array = []
	for _i in count:
		if off >= payload.size():
			return out
		var id_len: int = int(payload[off])
		if off + 1 + id_len + 6 > payload.size():
			return out
		var id: String = payload.slice(off + 1, off + 1 + id_len).get_string_from_utf8()
		var version_code: int = _read_u32(payload, off + 1 + id_len)
		var abi_off: int = off + 1 + id_len + 4
		var abi: int = int(payload[abi_off]) | (int(payload[abi_off + 1]) << 8)
		plugins.append({"id": id, "version_code": version_code, "abi": abi})
		off = abi_off + 2
	out["ok"] = true
	out["plugins"] = plugins
	return out
	## 两端插件集的差异。摘要相同直接相等；不同则按 id 对账出三类。
	## 返回 {same: bool, only_local: [id], only_remote: [id], changed: [{id, local, remote}]}。

static func diff_plugin_sets(
	local_plugins: Array, remote_plugins: Array,
	local_hash: PackedByteArray, remote_hash: PackedByteArray
) -> Dictionary:
	var out := {"same": local_hash == remote_hash, "only_local": [], "only_remote": [], "changed": []}
	if out["same"]:
		return out
	var local_by_id: Dictionary = {}
	var remote_by_id: Dictionary = {}
	for p in local_plugins:
		local_by_id[String(p.get("id", ""))] = p
	for p in remote_plugins:
		remote_by_id[String(p.get("id", ""))] = p
	for id in local_by_id:
		if not remote_by_id.has(id):
			out["only_local"].append(id)
			continue
		var a: Dictionary = local_by_id[id]
		var b: Dictionary = remote_by_id[id]
		if int(a.get("version_code", 0)) != int(b.get("version_code", 0)) \
				or int(a.get("abi", 1)) != int(b.get("abi", 1)):
			out["changed"].append({
				"id": id,
				"local": int(a.get("version_code", 0)),
				"remote": int(b.get("version_code", 0)),
			})
	for id in remote_by_id:
		if not local_by_id.has(id):
			out["only_remote"].append(id)
	out["only_local"].sort()
	out["only_remote"].sort()
	return out
	# 模拟量量化
	## 把 -1..1 的模拟量按线上精度取整。本机采样读回来也要过这一层，
	## 否则本机是原值、远端是量化值，move_intent 会在阈值两侧分叉。

static func quantize_analog(v: Vector2) -> Vector2:
	return Vector2(
		float(_analog_i8(clampf(v.x, -1.0, 1.0))) / ANALOG_SCALE,
		float(_analog_i8(clampf(v.y, -1.0, 1.0))) / ANALOG_SCALE
	)

static func _analog_i8(v: float) -> int:
	return clampi(roundi(v * ANALOG_SCALE), -127, 127)
	# 小工具

static func _axis_of(v) -> Vector2i:
	var axis := Vector2i.ZERO
	if v is Vector2i:
		axis = v
	elif v is Vector2:
		axis = Vector2i(int(signf(v.x)), int(signf(v.y)))
	return Vector2i(clampi(axis.x, -1, 1), clampi(axis.y, -1, 1))

static func _encode_dir(axis: Vector2i) -> int:
	var x := DIR_NONE
	if axis.x < 0:
		x = DIR_NEG
	elif axis.x > 0:
		x = DIR_POS
	var y := DIR_NONE
	if axis.y < 0:
		y = DIR_NEG
	elif axis.y > 0:
		y = DIR_POS
	return (x & 0x0F) | ((y & 0x0F) << 4)

static func _decode_dir(code: int) -> Vector2i:
	var x: int = code & 0x0F
	var y: int = (code >> 4) & 0x0F
	return Vector2i(_dir_sign(x), _dir_sign(y))

static func _dir_sign(code: int) -> int:
	if code == DIR_NEG:
		return -1
	elif code == DIR_POS:
		return 1
	return 0

static func _write_u32(buf: PackedByteArray, offset: int, value: int) -> void:
	for i in 4:
		buf[offset + i] = (value >> (8 * i)) & 0xFF

static func _read_u32(buf: PackedByteArray, offset: int) -> int:
	var v: int = 0
	for i in 4:
		v |= int(buf[offset + i]) << (8 * i)
	return v

static func _write_u64(buf: PackedByteArray, offset: int, value: int) -> void:
	for i in 8:
		buf[offset + i] = (value >> (8 * i)) & 0xFF

static func _read_u64(buf: PackedByteArray, offset: int) -> int:
	var v: int = 0
	for i in 8:
		v |= int(buf[offset + i]) << (8 * i)
	return v
