extends Control
## 点按钮从哪个段落开始

@export var start_section: String = "c"

func _ready():
	SaveManager.player_data["talkVal"] = {"name": "旅人"}

func _on_启动对话_pressed():
	var talk = $Talk
	# 重新读一次盘，这样改完 event/*.txt 不用重启游戏。
	# 路径跟着 Talk 节点的 Script Path，不要在这里写死 —— 写死会把那边的设置盖掉。
	talk.talks = talk.read_txt_file_arr(talk.script_path)
	talk.talk_start(start_section)
