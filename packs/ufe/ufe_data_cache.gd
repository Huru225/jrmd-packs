# ufe_data_cache.gd
# UFE (Unity Fighter Exporter) 数据缓存，本包内单例
# 核心不再把它注册成 autoload：composite_renderer_entity 通过 ufe_cache() 懒建一份。
# 按角色各存一份 sprites.json / animations.json 与纹理。
# 缓存必须按角色分槽：单槽时两个拼合渲染角色同时在场，后加载的那份会整份覆盖前一个，
# 3v3 两边都选这类角色就会把对手的部件与动画换掉。
extends Node

var _sets: Dictionary = {} # char_id -> {sprites, animations, textures}
## 加载或取回某个角色的 UFE 数据。同一个 key 只读一次盘。
## 返回 {sprites, animations, textures}；目录或 JSON 缺失时返回空字典。

func load_character_data(data_dir: String, char_id: String = "") -> Dictionary:
	var key := char_id if char_id != "" else data_dir
	if _sets.has(key):
		return _sets[key]

	var sprites_path = data_dir + "sprites.json"
	var anims_path = data_dir + "animations.json"
	if not FileAccess.file_exists(sprites_path):
		push_warning("UFEDataCache: sprites.json 不存在: " + sprites_path)
		return {}
	if not FileAccess.file_exists(anims_path):
		push_warning("UFEDataCache: animations.json 不存在: " + anims_path)
		return {}

	var spr_data = _read_json(sprites_path)
	var anim_data = _read_json(anims_path)
	if not (spr_data is Dictionary) or not spr_data.has("sprites"):
		push_warning("UFEDataCache: sprites.json 格式不对: " + sprites_path)
		return {}
	if not (anim_data is Dictionary) or not anim_data.has("animations"):
		push_warning("UFEDataCache: animations.json 格式不对: " + anims_path)
		return {}

	var sprites: Dictionary = spr_data["sprites"]
	var animations: Dictionary = anim_data["animations"]
	var textures: Dictionary = {}
	var tex_dir = data_dir + "sprites/"
	for spr_id in sprites:
		var file_name: String = sprites[spr_id].get("file", spr_id + ".png")
		var tex_path = tex_dir + file_name
		if ResourceLoader.exists(tex_path):
			textures[spr_id] = load(tex_path)
		else:
			push_warning("UFEDataCache: 纹理缺失 [%s] -> %s" % [spr_id, tex_path])

	var data := {"sprites": sprites, "animations": animations, "textures": textures}
	_sets[key] = data
	return data

func _read_json(path: String):
	var file = FileAccess.open(path, FileAccess.READ)
	if file == null:
		push_warning("UFEDataCache: 打不开: " + path)
		return {}
	var json = JSON.new()
	var ok = json.parse(file.get_as_text()) == OK
	file.close()
	if not ok:
		push_warning("UFEDataCache: JSON 解析失败: " + path)
		return {}
	return json.data
	## 切走某个角色时释放它的缓存；不传角色名则清空全部。

func clear_cache(char_id: String = "") -> void:
	if char_id == "":
		_sets.clear()
	else:
		_sets.erase(char_id)
