extends "res://plugins/net/net_transport.gd"
## EasyTier 数据面当虚拟 UDP 管道用。桥接类是 GDExtension 注册的类，按类名取，缺扩展时给可读的错，不做静态引用。
## cfg：network_name / network_secret 即房间；ipv4 本机虚拟地址；udp_port 两端必须一致（桥接层把它绑成
## 虚拟网内的本地套接字，send_to 到别的端口时虚拟栈里没有对应套接字，包会被丢掉）；peers 对端虚拟 IPv4（广播用）；
## listen / mesh_peers / stun_servers 可选地址表；latency_first 默认 true（按延迟而非跳数路由）；
## disable_kcp_input / disable_relay_kcp / disable_quic_input 默认 true；instance_name 默认 jrmd_pvp；library_path 为动态库路径。
## disable_quic_input 默认 true；instance_name 默认 jrmd_pvp；library_path 为 easytier_ffi 动态库路径。

const BRIDGE_CLASS := "EasyTierBridge"

var _bridge: Object
var _error: String = ""
var _peers: PackedStringArray = PackedStringArray()

func start(cfg: Dictionary) -> bool:
	stop()
	if not ClassDB.class_exists(BRIDGE_CLASS):
		_error = "桥接类 %s 未注册，游戏里没有可用的 EasyTier 扩展" % BRIDGE_CLASS
		return false
	_bridge = ClassDB.instantiate(BRIDGE_CLASS)
	if _bridge == null:
		_error = "无法实例化桥接类 %s" % BRIDGE_CLASS
		return false
	_peers = PackedStringArray(cfg.get("peers", []))
	var bridge_cfg := {
		"network_name": String(cfg.get("network_name", "")),
		"network_secret": String(cfg.get("network_secret", "")),
		"ipv4": String(cfg.get("ipv4", "")),
		"udp_port": int(cfg.get("udp_port", 0)),
		"instance_name": String(cfg.get("instance_name", "jrmd_pvp")),
		"listen": "\n".join(PackedStringArray(cfg.get("listen", []))),
		"mesh_peers": "\n".join(PackedStringArray(cfg.get("mesh_peers", []))),
		"stun_servers": "\n".join(PackedStringArray(cfg.get("stun_servers", []))),
		"latency_first": bool(cfg.get("latency_first", true)),
		"disable_kcp_input": bool(cfg.get("disable_kcp_input", true)),
		"disable_relay_kcp": bool(cfg.get("disable_relay_kcp", true)),
		"disable_quic_input": bool(cfg.get("disable_quic_input", true)),
		"library_path": _resolve_library(String(cfg.get("library_path", ""))),
	}
	var rc: int = _bridge.start(bridge_cfg)
	if rc != 0:
		_error = _bridge.last_error()
		_bridge = null
		return false
	return true

func send_to(peer_ip: String, peer_port: int, bytes: PackedByteArray) -> bool:
	if _bridge == null:
		return false
	var rc: int = _bridge.send(peer_ip, peer_port, bytes)
	if rc != 0:
		_error = _bridge.last_error()
		return false
	return true
	## 发给 cfg 里列出的全部对端，返回成功排队的条数。

func broadcast(port: int, bytes: PackedByteArray) -> int:
	var sent := 0
	for peer_ip in _peers:
		if send_to(peer_ip, port, bytes):
			sent += 1
	return sent

func poll() -> Array:
	if _bridge == null:
		return []
	return _bridge.poll()

func is_running() -> bool:
	return _bridge != null and _bridge.is_running()
	## 提交一条 EasyTier 管理接口的 JSON-RPC，返回查询号；-1 表示不可用。
	## 结果用 rpc_take 回取，桥接在旁路线程上跑，不占主线程也不占数据面工作线程。

func rpc_submit(service: String, method: String, payload: String) -> int:
	if not is_running():
		return -1
	var rc: int = _bridge.rpc_submit(service, method, payload)
	if rc < 0:
		_error = _bridge.last_error()
		return -1
	return rc
	## 返回 {done, ok, text}。done 为假表示还在跑，下一帧再来。

func rpc_take(id: int) -> Dictionary:
	if _bridge == null:
		return {"done": false, "ok": false, "text": ""}
	return _bridge.rpc_take(id)

func last_error() -> String:
	if _bridge != null:
		var err: String = _bridge.last_error()
		if err != "":
			return err
	return _error

func stop() -> void:
	if _bridge != null:
		_bridge.stop()
	_bridge = null
	## 编辑器里库在 res://bin 下；导出后 res:// 在 pck 里，库只能放在 exe 同目录。
	## Android 的 .so 在 apk 的 nativeLibraryDir 里，只能靠 dlopen 的默认搜索路径按裸名取，
	## 给绝对路径反而打不开，故返回空串交给桥接层用默认名。

func _resolve_library(given: String) -> String:
	if given != "":
		return given
	if OS.get_name() == "Android":
		return ""
	var name := "easytier_ffi.dll"
	if OS.get_name() == "macOS":
		name = "libeasytier_ffi.dylib"
	elif OS.get_name() != "Windows":
		name = "libeasytier_ffi.so"
	var candidates := [
		ProjectSettings.globalize_path("res://bin/" + name),
		OS.get_executable_path().get_base_dir().path_join(name),
	]
	for path in candidates:
		if FileAccess.file_exists(path):
			return path
	return ""
