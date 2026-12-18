extends RefCounted
## Talk 包入口。核心不引用本包任何符号，要开对话的一方问 talk:api 取。
## 对话依赖宿主 SaveManager 的存档变量（talkVal），这是本包对宿主的唯一依赖。

const SCENE_PATH := "res://plugins/talk/talk.tscn"
const TEST_SCENE_PATH := "res://plugins/talk/talk_test.tscn"

func setup(registry) -> void:
	var api := {
		"scene": SCENE_PATH,
		"start": Callable(self, "start"),
	}
	registry.provide("talk:api", func() -> Dictionary: return api)
	# 编辑器里留一个入口，导出后没有：立绘与角色系统没接进实机流程，正式菜单不加按钮。
	if OS.has_feature("editor"):
		registry.register_menu_entry("talk:test", "对话测试", _open_test, 500)

## 在 parent 下开一段对话，返回 Talk 节点；section 与 event/*.txt 里的 <段> 同名。
## 每次现读盘：改完 txt 不用重启游戏。
func start(parent: Node, section: String = "c", script_path: String = "") -> Node:
	if parent == null:
		return null
	var scene: PackedScene = load(SCENE_PATH)
	if scene == null:
		return null
	var node: Node = scene.instantiate()
	if script_path != "":
		node.script_path = script_path
	parent.add_child(node)
	node.talks = node.read_txt_file_arr(node.script_path)
	node.talk_start(section)
	return node

func _open_test() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree != null:
		tree.change_scene_to_file(TEST_SCENE_PATH)
