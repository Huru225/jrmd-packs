extends EffectBase

@onready var anim_sprite = $AnimatedSprite2D
@onready var anim_sprite2 = $AnimatedSprite2D2
@onready var plus: Sprite2D = $Plus

func _ready():
	visible = true
	set_meta("sort_by_depth", true)
	# 将此特效置于顶层显示

	DepthManager.bring_to_top(self)

	play()

func play():
	anim_sprite.play()
	# 设置随机旋转角度（0度 到 360度）

	rotation = randf_range(0, TAU) # TAU = 2 * PI
	anim_sprite2.play()
	# 动画结束后自动销毁

	anim_sprite.animation_finished.connect(_on_animation_finished)
	# 0.1s内将plus宽度拉伸到0

	shrink_plus_width()

func shrink_plus_width():
	var tween = create_tween().set_trans(Tween.TRANS_SINE)
	tween.tween_property(plus, "scale:x", 0.0, 0.1)
