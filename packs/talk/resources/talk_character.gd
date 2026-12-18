extends Resource
class_name TalkCharacter
## Talk 系统的一个角色。一个角色 = 一个 .tres，立绘作为内嵌子资源放在 portraits 数组，用 Inspector 拖入。
## 放 plugins/talk/characters/<角色ID>.tres：这样对话脚本里的 CL 走快速通道（CLYoung_UzumakiNaruto），
## 不必写完整 res:// 路径，也不必退回“扫目录比对 id”的慢路径。
## 立绘图片放哪都行（.tres 里是资源引用），项目约定放 content/talk/<角色ID>/。
## 角色没有“默认场”字段：场是每次入场的事，不写 spot= 默认左场，站右边要在 CE 里显式写 spot=right。
## 角色 ID，脚本里 @ / CL / CE 都用它。
## 留空则用文件名（推荐留空 —— 避免文件名和 ID 两份维护、迟早漂移）。

@export var id: String = ""
## 默认显示名，支持 BBCode。@角色 命中时名字框用这个。
## 初登场伪装靠对话脚本里的 @角色|??? 覆盖，不要为此另建角色。

@export var display_name: String = ""
## 立绘列表。展开数组逐个加元素、拖图、填 portrait_name 即可。

@export var portraits: Array[TalkPortrait] = []
## CE 不写立绘名时用哪张。留空 = 用 portraits[0]。
## 存名字而不是直接引用 TalkPortrait —— Inspector 里从子资源挑元素很别扭。

@export var default_portrait_name: String = ""
## 角色基准缩放。一个角色的所有立绘共用，用来统一放大/缩小。
## 最终缩放 = 全局倍率 x 这个 x 立绘自己的 scale

@export var scale: float = 1.0
## 角色基准偏移（像素），在自动布局算出的位置之上叠加。
## 用来统一贴地微调；单张图的微调写在该立绘的 offset 上。

@export var offset: Vector2 = Vector2.ZERO
## 实际用于寻址的 ID：id 为空时退回文件名。

func resolved_id() -> String:
	if id != "":
		return id
	if resource_path != "":
		return resource_path.get_file().get_basename()
	return ""
	## 按立绘名查。查不到返回 null。

func get_portrait(pname: String) -> TalkPortrait:
	for p in portraits:
		if p != null and p.portrait_name == pname:
			return p
	return null
	## 取默认立绘：default_portrait_name 优先，留空则用第一个。都没有返回 null。

func get_default_portrait() -> TalkPortrait:
	if default_portrait_name != "":
		var p := get_portrait(default_portrait_name)
		if p != null:
			return p
	for p in portraits:
		if p != null:
			return p
	return null
