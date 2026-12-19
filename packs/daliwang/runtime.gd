extends RefCounted

## 包入口：登记角色，选人界面按 folder 拼 res://content/entities/<folder>/。
func setup(registry) -> void:
	var script: Script = get_script()
	var dir: String = script.resource_path.get_base_dir()
	if not dir.begins_with("res://content/entities/"):
		push_warning("[大力王] 应安装在 res://content/entities 下")
		return
	registry.register_character("huru_entity:daliwang", "大力王", dir.get_file(), "", 100)
