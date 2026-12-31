extends AnimatedSprite2DEntity

func _ready():
	res_path = "res://plugins/huru_entity__jieshu_san/main.tres"
	enable_wall_collision = false
	scroll_summon_cd = 25
	super._ready()
	invincible = true

func _post_init():
	var cfg = EntityManager.EntityConfig.new(
		name + "_子实体1",
		"res://plugins/huru_entity__jieshu_san/子实体/entity.tscn",
		get_2d_pos(),
		team_id,
		facing_direction
	)
	var ee = entity_manager.spawn_entity_runtime(cfg)
	ee.parent_entity = self

	await wait_time(0.1)

	var cfg2 = EntityManager.EntityConfig.new(
		name + "_子实体2",
		"res://plugins/huru_entity__jieshu_san/子实体/entity.tscn",
		get_2d_pos(),
		team_id,
		facing_direction
	)
	var ee2 = entity_manager.spawn_entity_runtime(cfg2)
	ee2.parent_entity = self

	die()
