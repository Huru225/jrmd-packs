extends SceneTree

## 一次性工具：按 content/talk/<角色ID>/ 下的图片文件名生成 TalkCharacter 的 .tres。
## 运行：godot --headless --path . --script res://plugins/talk/tools/gen_talk_characters.gd
## 立绘名取文件名（不含扩展名）。生成后去 Inspector 检查 default_portrait_name（出场默认表情）、
## flip_h / flip_by_spot（正面一般不翻、侧脸才翻）、特殊形态（第一尾之类）的 scale。
## 重复运行会覆盖同名 .tres，手工改过先备份。

const TALK_DIR := "res://content/talk/"
const OUT_DIR := "res://plugins/talk/characters/"
const CHAR_SCRIPT := "res://plugins/talk/resources/talk_character.gd"
const PORTRAIT_SCRIPT := "res://plugins/talk/resources/talk_portrait.gd"

const DEFS := [
	{"id": "Young_UzumakiNaruto", "name": "漩涡鸣人", "default": "认真"},
	{"id": "Young_UchihaSasuke", "name": "宇智波佐助", "default": "普通"},
	{"id": "Young_HarunoSakura", "name": "春野樱", "default": "微笑"},
]


func _initialize() -> void:
	var char_script: Script = load(CHAR_SCRIPT)
	var port_script: Script = load(PORTRAIT_SCRIPT)
	if char_script == null or port_script == null:
		push_error("加载不到 TalkCharacter / TalkPortrait 脚本，先确认那两个 .gd 能正常解析")
		quit(1)
		return

	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(OUT_DIR))

	var total := 0
	for def in DEFS:
		var cid: String = def["id"]
		var files := _list_pngs(TALK_DIR + cid + "/")
		if files.is_empty():
			push_warning("%s 目录下没有 PNG，跳过" % cid)
			continue

		var chara: TalkCharacter = char_script.new()
		chara.id = cid
		chara.display_name = def["name"]
		chara.default_portrait_name = def["default"]

		var arr: Array[TalkPortrait] = []
		for f in files:
			var p: TalkPortrait = port_script.new()
			p.portrait_name = f.get_basename()
			p.texture = load(TALK_DIR + cid + "/" + f)
			if p.texture == null:
				push_warning("贴图还没导入成功，跳过：%s%s/%s" % [TALK_DIR, cid, f])
				continue
			arr.append(p)
		chara.portraits = arr

		var out := OUT_DIR + cid + ".tres"
		var err := ResourceSaver.save(chara, out)
		if err != OK:
			push_error("保存 %s 失败（错误码 %d）" % [out, err])
		else:
			total += arr.size()
			print("生成 %s   立绘 %d 张   出场默认「%s」" % [out, arr.size(), chara.default_portrait_name])

	print("完成，共写入 %d 张立绘。" % total)
	quit()


func _list_pngs(dir_path: String) -> Array:
	var out: Array = []
	var d := DirAccess.open(dir_path)
	if d == null:
		return out
	for f in d.get_files():
		var fn := String(f).trim_suffix(".remap")
		# .png.import 的扩展名是 import，会被这行过滤掉
		if fn.get_extension().to_lower() == "png":
			out.append(fn)
	out.sort()
	return out
