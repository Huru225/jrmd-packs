extends AnimatedSprite2DEntity

func _ready():
	res_path = "res://plugins/huru_entity__jieshu_san/子实体/main.tres"
	enable_wall_collision = false
	scroll_summon_cd = 20
	super._ready()
	invincible = true
	effects_container.register_effects({
		"blunt": preload("res://plugins/huru_entity__jieshu_san/blunt/effects_base.tscn"),
	})

func _post_init():
	play_animation("attack")

	await wait_time(0.3)
	die()

func _on_attack_hit(hit_result: AttackboxManager.HitResult):
	var target: EntityBase = hit_result.target
	var target_config = hit_result.hurtbox_data
	var box_id = hit_result.attackbox_id
	var box_name = hit_result.attackbox_name
	var box_config = hit_result.attack_config

	var hit_eff_pos = calculate_intersection(hit_result, box_config.to_dict())

	if box_name == "attack":
		var dxv = 1000
		if target.position_3d.x < position_3d.x:
			dxv = -1000
		target.hit(HitStateType.PUSH, Vector2(dxv, 0), 0.5, 230, false, false, BodyState.HARD)

		effects_container.spawn_effect(
			"blunt",
			Vector3(hit_eff_pos.x, -hit_eff_pos.y, position_3d.z),
			facing_direction < 0,
			{},
			self
		)

		target.change_hp_by_rate(1.80722892, self)

		if target.have_modifiers("addBodyState"):
			parent_entity.set_modifiers("addBodyState", BodyState.NORMAL, 0)
