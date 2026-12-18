extends Resource
class_name TalkPortrait
## Talk 立绘，存在 TalkCharacter.portraits 里（一个角色一个 .tres），也可换成外部 .tres 引用。
## 图片直接拖进 texture，别手写 res:// 路径：.tres 存的是资源引用，导出打包自己会带上。
## 名字不能叫 name，会撞 Resource.name，Inspector 里会显示两个“名字”。
## 名字里不能有 , | =（破坏对话脚本的参数解析），中文和 : XD 都可以。

@export var portrait_name: String = ""
## 立绘图。尺寸适配不做任何自动逻辑 —— 大小完全靠下面的 offset / scale 手填。

@export var texture: Texture2D
## 这张图相对角色基准位的微调（像素）。翻转时 x 会自动取反。

@export var offset: Vector2 = Vector2.ZERO
## 这张图单独的缩放，乘在角色 scale 与全局倍率之上。默认 1 即跟随角色。

@export var scale: float = 1.0
## 这张图本身要不要水平翻转（指原图朝向）。
## 约定：不翻转时立绘面朝右（即左侧角色朝画面中心看）。
## 原图本来面朝左的角色，勾上这个即整体取反。

@export var flip_h: bool = false
## 是否随所在场自动翻转：在右场时翻，让角色始终面朝画面中心。
## 最终翻转 = flip_h XOR (flip_by_spot AND spot == "right")

@export var flip_by_spot: bool = false
