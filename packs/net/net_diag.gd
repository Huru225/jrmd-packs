extends RefCounted
## 联机路径诊断。查 EasyTier 的 PeerManageRpc：本机到对端是直连还是中继、中继走哪个节点；
## 两端各自到节点池里每个节点的往返，交换后给核心节点打分。
## 查询走桥接的 JSON-RPC、按查询号回取，不阻塞主线程，也不占数据面工作线程。
## 诊断失败一律静默降级（没有 rpc 符号、查超时、对端没回表），不影响联机本身。
## 字段名按 proto 原样：ffi 侧是 serde 直接序列化 prost 结构，返回 peer_infos / ipv4_addr 这种写法，不是驼峰。
## 返回的是 peer_infos / ipv4_addr / path_latency_latency_first 这种写法，不是 proto JSON 的驼峰。

const RPC_SERVICE: String = "api.instance.PeerManageRpcService"
const RPC_LIST_PEER: String = "list_peer"
const RPC_LIST_ROUTE: String = "list_route"
## 连上后多久查第一遍。路由收敛要时间，查太早只会拿到“还没连上”。

const REFRESH_FIRST_TICKS: int = 30
## 之后的刷新间隔，30Hz 下三秒。路径会自己从直连掉到中继，或反过来。
const REFRESH_TICKS: int = 90
const MAX_REFRESHES: int = 20
## 拿到本机节点表后隔多久发给对端。等路由都连上再发，表才全。
const EXCHANGE_TICKS: int = 45
const EXCHANGE_RESEND_TICKS: int = 15
const EXCHANGE_SENDS: int = 3
## 节点池在客户端这边只用来给打出来的地址配上名字，读不出来也不影响行文。
const NODE_POOL_PATH: String = "res://plugins/net/easytier_nodes.json"
const NODE_POOL_FALLBACK: String = "res://data/easytier_nodes.json"
## 核心节点打分：score = max(dA,dB) + SKEW*|dA-dB| + LOSS_MS*max(丢包)。
## 取较大值而不是平均，是因为两端同步等待，慢的那一端决定体感；
## 差距惩罚把“一边好一边差”的节点压下去；丢包按毫秒折算，省一条独立权重。

const SCORE_SKEW: float = 0.5
const SCORE_LOSS_MS: float = 500.0

var _transport = null
var _session = null
var _instance_name: String = ""
var _peer_ip: String = ""
var _pool: Array = []
## 查询号 -> 类型，两个请求一前一后回来。

var _pending: Dictionary = {}
var _peer_json: String = ""
var _route_json: String = ""
## 解析出来的本机视角。

var _my_peer_id: int = 0
var _peers: Dictionary = {}
var _routes: Dictionary = {}
## 对端虚拟 IP 对应的路由，本机视角的路径结论都从它来。
var _peer_route: Dictionary = {}
var _local_nodes: Dictionary = {}
var _summary: String = ""
var _path_logged: String = ""
## 对端交换过来的表。两份表都在才有得分。

var _peer_nodes: Dictionary = {}
var _peer_path: String = ""
## 同一张表会重发三次，只认第一份，免得日志与打分各刷三遍。
var _peer_sig: String = ""

var _ticks: int = 0
var _refreshes: int = 0
var _exchange_left: int = 0
var _exchange_started: bool = false
var _rpc_failed: bool = false
var _resolved: Dictionary = {}

func setup(transport, session, instance_name: String, peer_ip: String) -> void:
	_transport = transport
	_session = session
	_instance_name = instance_name
	_peer_ip = peer_ip
	_pool = _load_pool()
	## 每 tick 由会话调用。所有节奏都按逻辑帧数，不另起计时器。

func tick(session) -> void:
	if _transport == null or _session == null:
		return
	_ticks += 1
	_pump()
	if _transport.has_method("rpc_submit") and not _rpc_failed:
		var due: bool = _ticks == REFRESH_FIRST_TICKS
		if not due and _ticks > REFRESH_FIRST_TICKS and _refreshes < MAX_REFRESHES:
			due = _ticks % REFRESH_TICKS == 0
		if due:
			_request()
	if not _exchange_started and not _local_nodes.is_empty() and _ticks > EXCHANGE_TICKS:
		_exchange_started = true
		_exchange_left = EXCHANGE_SENDS - 1
		_send_table(session)
	elif _exchange_left > 0 and _ticks % EXCHANGE_RESEND_TICKS == 0:
		_exchange_left -= 1
		_send_table(session)
		## 给等待蒙层的一行短提示。空串表示还没有结论。

func summary() -> String:
	return _summary
	# 查询

func _request() -> void:
	var payload := JSON.stringify({
		"instance": {"instance_selector": {"name": _instance_name}},
	})
	var peer_id: int = _transport.rpc_submit(RPC_SERVICE, RPC_LIST_PEER, payload)
	if peer_id < 0:
		_rpc_failed = true
		print("[联机诊断] 桥接没有可用的 JSON-RPC，路径诊断关闭")
		return
	var route_id: int = _transport.rpc_submit(RPC_SERVICE, RPC_LIST_ROUTE, payload)
	if route_id < 0:
		_rpc_failed = true
		return
	_pending[peer_id] = "peer"
	_pending[route_id] = "route"
	_refreshes += 1

func _pump() -> void:
	if _pending.is_empty() or _transport == null:
		return
	for id in _pending.keys():
		var result: Dictionary = _transport.rpc_take(int(id))
		if not bool(result.get("done", false)):
			continue
		var kind: String = String(_pending[id])
		_pending.erase(id)
		if not bool(result.get("ok", false)):
			print("[联机诊断] %s 查询失败：%s" % [kind, String(result.get("text", ""))])
			continue
		if kind == "peer":
			_peer_json = String(result.get("text", ""))
		else:
			_route_json = String(result.get("text", ""))
	if _peer_json != "" and _route_json != "":
		_rebuild()
		_peer_json = ""
		_route_json = ""

func _rebuild() -> void:
	var peer_root = JSON.parse_string(_peer_json)
	var route_root = JSON.parse_string(_route_json)
	if not (peer_root is Dictionary) or not (route_root is Dictionary):
		return
	var my_info = peer_root.get("my_info", {})
	if my_info is Dictionary:
		_my_peer_id = int(my_info.get("peer_id", 0))
	_peers.clear()
	for info in peer_root.get("peer_infos", []):
		if info is Dictionary:
			_peers[int(info.get("peer_id", 0))] = info
	_routes.clear()
	for route in route_root.get("routes", []):
		if route is Dictionary:
			var pid: int = int(route.get("peer_id", 0))
			if pid != 0:
				_routes[pid] = route
	_peer_route = _route_for_ip(_peer_ip)
	_local_nodes = _measure_nodes()
	_update_summary()
	_log_path()
	## 对端的虚拟 IP 在路由表里对应的那一条。对不上说明路由还没收敛。

func _route_for_ip(ip: String) -> Dictionary:
	var want: int = _ip_to_int(ip)
	if want < 0:
		return {}
	for route in _routes.values():
		var inet = route.get("ipv4_addr", {})
		if not (inet is Dictionary):
			continue
		var addr = inet.get("address", {})
		if addr is Dictionary and int(addr.get("addr", 0)) == want:
			return route
	return {}
	## latency_first 开着时路由表里有两套值，生效的是带 latency_first 后缀的那一套。

func _route_cost(route: Dictionary) -> int:
	if route.has("cost_latency_first"):
		return int(route["cost_latency_first"])
	return int(route.get("cost", 0))

func _route_latency(route: Dictionary) -> int:
	if route.has("path_latency_latency_first"):
		return int(route["path_latency_latency_first"])
	return int(route.get("path_latency", 0))

func _next_hop(route: Dictionary) -> int:
	if route.has("next_hop_peer_id_latency_first"):
		return int(route["next_hop_peer_id_latency_first"])
	return int(route.get("next_hop_peer_id", 0))

func _update_summary() -> void:
	if _peer_route.is_empty():
		_summary = ""
		return
	var cost: int = _route_cost(_peer_route)
	if cost <= 1:
		_summary = "直连"
		return
	var hop: int = _next_hop(_peer_route)
	var name: String = _node_name(hop)
	_summary = "中继 %d 跳" % maxi(cost - 1, 1)
	if name != "":
		_summary += "·" + name

func _log_path() -> void:
	if _peer_route.is_empty():
		return
	var cost: int = _route_cost(_peer_route)
	var latency: int = _route_latency(_peer_route)
	var hop: int = _next_hop(_peer_route)
	var line := "路径=%s 代价=%d 延迟=%dms 下一跳=%d%s" % [
		_summary if _summary != "" else "未知",
		cost, latency, hop,
		("（" + _node_name(hop) + "）") if _node_name(hop) != "" else "",
	]
	if line == _path_logged:
		return
	_path_logged = line
	print("[联机诊断] " + line)
	# 节点测速
	## 本机直接连上的每个节点一条。延迟取该节点各条连接里最小的那一条，
	## 丢包取最大的那一条：一条路烂就说明这个节点对本机不稳。
	## 地址与延迟取自同一条连接：同一个节点可能同时有多条连接，各条的远端地址并不相同。

func _measure_nodes() -> Dictionary:
	var table: Dictionary = {}
	for pid in _peers.keys():
		if pid == _my_peer_id:
			continue
		var info: Dictionary = _peers[pid]
		var conns: Array = info.get("conns", [])
		var best_us: int = 0
		var best_addr: String = ""
		var loss: float = 0.0
		for conn in conns:
			if not (conn is Dictionary):
				continue
			var stats = conn.get("stats", {})
			var conn_us: int = int(stats.get("latency_us", 0)) if stats is Dictionary else 0
			var conn_addr: String = _conn_addr(conn)
			if conn_us > 0 and conn_addr != "" and (best_us == 0 or conn_us < best_us):
				best_us = conn_us
				best_addr = conn_addr
			loss = maxf(loss, float(conn.get("loss_rate", 0.0)))
		if best_us <= 0 or best_addr == "":
			continue
		var name: String = _pool_name(best_addr)
		table[best_addr] = {
			"rtt": int(round(float(best_us) / 1000.0)),
			"loss": loss,
			"name": name if name != "" else best_addr,
		}
	return table

func _conn_addr(conn: Dictionary) -> String:
	var tunnel = conn.get("tunnel", {})
	if not (tunnel is Dictionary):
		return ""
	var remote = tunnel.get("remote_addr", {})
	if not (remote is Dictionary):
		return ""
	var url := String(remote.get("url", ""))
	if url == "":
		return ""
	var host := url.get_slice("://", 1)
	host = host.get_slice("/", 0)
	return host

func _send_table(session) -> void:
	if session == null or _local_nodes.is_empty() or not session.has_method("send_diag_text"):
		return
	var nodes: Dictionary = {}
	for addr in _local_nodes.keys():
		var node: Dictionary = _local_nodes[addr]
		nodes[addr] = [int(node["rtt"]), float(node["loss"])]
	session.send_diag_text(JSON.stringify({
		"path": _summary,
		"nodes": nodes,
	}))
	## 对端发来的表。收到就对照本机表打分，打完只打一行日志。

func ingest_peer_text(text: String) -> void:
	var root = JSON.parse_string(text)
	if not (root is Dictionary):
		return
	if text == _peer_sig:
		return
	_peer_sig = text
	_peer_path = String(root.get("path", ""))
	_peer_nodes.clear()
	for addr in root.get("nodes", {}).keys():
		var item = root["nodes"][addr]
		if item is Array and item.size() >= 1:
			_peer_nodes[String(addr)] = {
				"rtt": int(item[0]),
				"loss": float(item[1]) if item.size() >= 2 else 0.0,
			}
	print("[联机诊断] 对方的路径：%s，节点 %d 个" % [
		_peer_path if _peer_path != "" else "未知", _peer_nodes.size()
	])
	_score_nodes()
	## 两端都连得上的节点才有分。只报能验证的，不拿单边数据猜。

func _score_nodes() -> void:
	var ranked: Array = []
	for addr in _local_nodes.keys():
		if not _peer_nodes.has(addr):
			continue
		var mine: Dictionary = _local_nodes[addr]
		var theirs: Dictionary = _peer_nodes[addr]
		var a: float = float(mine["rtt"])
		var b: float = float(theirs["rtt"])
		var loss: float = maxf(float(mine["loss"]), float(theirs["loss"]))
		var score: float = maxf(a, b) + SCORE_SKEW * absf(a - b) + SCORE_LOSS_MS * loss
		ranked.append({
			"name": String(mine.get("name", addr)),
			"addr": String(addr),
			"score": score,
			"a": a,
			"b": b,
			"loss": loss,
		})
	if ranked.is_empty():
		print("[联机诊断] 两端没有共同可达的节点，无法打分")
		return
	ranked.sort_custom(func(x, y): return float(x["score"]) < float(y["score"]))
	var parts: PackedStringArray = []
	for i in ranked.size():
		var item: Dictionary = ranked[i]
		parts.append("%d) %s 本机%d/对方%d 分%.0f%s" % [
			i + 1, item["name"], int(item["a"]), int(item["b"]), float(item["score"]),
			(" 丢%.1f%%" % (float(item["loss"]) * 100.0)) if float(item["loss"]) > 0.001 else "",
		])
	print("[联机诊断] 核心节点打分：" + " · ".join(parts))
	# 小工具

func _load_pool() -> Array:
	var out: Array = []
	var text := FileAccess.get_file_as_string(NODE_POOL_PATH)
	if text == "":
		text = FileAccess.get_file_as_string(NODE_POOL_FALLBACK)
	var parsed = JSON.parse_string(text) if text != "" else null
	if not (parsed is Dictionary):
		return out
	for node in parsed.get("nodes", []):
		if not (node is Dictionary):
			continue
		var addr := String(node.get("addr", ""))
		if addr != "":
			out.append({"addr": addr, "name": String(node.get("name", addr))})
	return out
	## 连接的远端地址是解析后的 ip:port，池里写的多是域名：两边都试一次。

func _pool_name(addr: String) -> String:
	var host := addr.get_slice(":", 0)
	for entry in _pool:
		var pool_addr: String = String(entry["addr"])
		var pool_host: String = pool_addr.get_slice("://", 1).get_slice("/", 0).get_slice(":", 0)
		if pool_host == host:
			return String(entry["name"])
		if _resolve(pool_host) == host:
			return String(entry["name"])
	return ""

func _resolve(host: String) -> String:
	if host == "" or host.is_valid_ip_address():
		return host
	if not _resolved.has(host):
		_resolved[host] = IP.resolve_hostname(host, IP.TYPE_IPV4)
	return String(_resolved[host])

func _node_name(pid: int) -> String:
	if pid == 0:
		return ""
	var route: Dictionary = _routes.get(pid, {})
	if route.is_empty():
		return ""
	var host := String(route.get("hostname", ""))
	return host
	## "10.144.3.2" -> 0x0A900302。路由表里是 uint32。

func _ip_to_int(ip: String) -> int:
	var parts := ip.split(".")
	if parts.size() != 4:
		return -1
	var value: int = 0
	for part in parts:
		value = (value << 8) | (int(part) & 0xFF)
	return value
