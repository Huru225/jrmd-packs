extends AnimatedSprite2DEntity

func _ready():
	res_path = "res://plugins/huru_entity__dayun_zhongka/main.tres"
	enable_wall_collision = false
	scroll_summon_cd = 20
	super._ready()
	invincible = true
	position_3d.x = -2000
	update_visual_position()
	effects_container.register_effects({
		"blunt": preload("res://plugins/huru_entity__dayun_zhongka/blunt/effects_base.tscn"),
	})

func _post_init():
	position_3d.x = -1300 * facing_direction
	play_animation("attack")

	start_slide(3000, Vector2(facing_direction, 0), 0.0)

	await wait_time(3.0)
	die()

func _on_attack_hit(hit_result: AttackboxManager.HitResult):
	var target: EntityBase = hit_result.target
	var target_config = hit_result.hurtbox_data
	var box_id = hit_result.attackbox_id
	var box_name = hit_result.attackbox_name
	var box_config = hit_result.attack_config

	var hit_eff_pos = calculate_intersection(hit_result, box_config.to_dict())

	if box_name == "attack":
		target.hit(HitStateType.LAUNCH, Vector2(0, 0), 0.5, 350, true, true, BodyState.HARD)
		target.set_hitstop(0.2)

		effects_container.spawn_effect(
			"blunt",
			Vector3(hit_eff_pos.x, -hit_eff_pos.y, position_3d.z),
			facing_direction < 0,
			{},
			self
		)

		target.change_hp_by_rate(3.61445783, self)
