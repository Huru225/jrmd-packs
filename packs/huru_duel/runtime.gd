extends RefCounted
## 舞台包入口：把本包里的决斗场场景登记到 PluginRegistry。
## 路径按脚本自身目录拼，安装时用户改了目录名也指得对。

func setup(registry) -> void:
	var dir: String = (get_script() as Script).resource_path.get_base_dir()
	registry.register_stage("huru_stage:duel", "决斗场", dir + "/duel.tscn", 60)