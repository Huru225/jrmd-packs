extends RefCounted
## 传输层契约：把一包字节交给某个对端，把收到的包交出来。
## 不认识字节内容，不排序、不重传、不做完整性校验；回调只入队，不碰逻辑。
## 线上格式与写入记录表都在上层（NetWire 组帧、GlobalInputBuffer.feed_port_frame）。
## 启动传输。cfg 至少含 network_name、network_secret、ipv4、udp_port 与 peers。

func start(_cfg: Dictionary) -> bool:
	return false
	## 发一包给一个对端。返回是否交给了下层。

func send_to(_peer_ip: String, _peer_port: int, _bytes: PackedByteArray) -> bool:
	return false
	## 发给全部对端，返回成功排队的条数。

func broadcast(_port: int, _bytes: PackedByteArray) -> int:
	return 0
	## 取走本帧收到的包，元素为 {"ip": String, "port": int, "bytes": PackedByteArray}。

func poll() -> Array:
	return []

func is_running() -> bool:
	return false

func last_error() -> String:
	return ""

func stop() -> void:
	pass
