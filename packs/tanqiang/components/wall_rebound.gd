extends "res://systems/components/plugin_component.gd"
## 弹墙：跟着被击飞的目标，下一次撞墙时把横向速度按比例反弹，并保证一个最低向上速度。
## 只在击飞序列内有效；目标落地起身、再次被打、死亡或到期都会自动卸下。
## 计时按 tick 数，卡肉期间注册表默认跳过，对应原作者“减帧期间不计时”。
## EntityBase.BodyState.NORMAL。组件里不静态引用实体类，只用数值比较。

const BODY_NORMAL: int = 0

var _ticks: int = 0
var _duration_ticks: int = 1
var _launch_sequence: int = 0
var _caster = null
var _ratio: float = 0.7
var _lift: float = 320.0
var _air_resistance: float = 1.2
var _done: bool = false

func component_ready() -> void:
	_caster = source
	_launch_sequence = int(config.get("launch_sequence", entity.launched_combo_cnt if entity else 0))
	_ratio = float(config.get("ratio", 0.7))
	_lift = float(config.get("lift", 320.0))
	_air_resistance = float(config.get("air_resistance", 1.2))
	_duration_ticks = maxi(1, GlobalTimeManager.seconds_to_ticks(float(config.get("duration", 2.0))))
	if not _still_valid():
		_finish()

func component_tick(_tick: int) -> void:
	if _done:
		return
	if not _still_valid():
		_finish()
		return
	_ticks += 1
	if _ticks > _duration_ticks:
		_finish()
		return
	if not entity.enable_wall_collision or not is_instance_valid(entity.main):
		return
	var velocity: Vector2 = entity.get_knockback_velocity()
	if absf(velocity.x) < 5.0:
		return
	var dt: float = 1.0 / float(maxi(1, Engine.physics_ticks_per_second))
	var next_position := Vector2(entity.position_3d.x + velocity.x * dt, entity.position_3d.y)
	var boundary: Vector2 = entity.main.point_walls(next_position)
	if boundary == Vector2.ZERO or is_equal_approx(boundary.x, next_position.x):
		return

	entity.set_position_3d(Vector3(boundary.x, entity.position_3d.y, entity.position_3d.z))
	var speed: float = clampf(absf(velocity.x) * _ratio, 700.0, 1500.0)
	entity.set_knockback(Vector2(-signf(velocity.x) * speed, velocity.y), 0.6, 10.0,
		maxf(0.0, _air_resistance))
		# 只改速度，不再击飞、不扣血、不增加连击次数。
	entity.set_launch_velocity_z(maxf(entity.get_launch_velocity_z(), _lift))
	_finish()

func component_teardown() -> void:
	_done = true

func _still_valid() -> bool:
	if not is_instance_valid(entity) or not is_instance_valid(_caster):
		return false
	if entity.is_queued_for_deletion() or _caster.is_queued_for_deletion():
		return false
	return entity.launched_combo_cnt == _launch_sequence \
		and entity.last_attacker == _caster \
		and entity.launch_active \
		and not entity.downed \
		and entity.hp > 0 \
		and not entity.is_invincible() \
		and not entity.immobilize_active \
		and entity.body_state == BODY_NORMAL

func _finish() -> void:
	if _done:
		return
	_done = true
	ComponentRegistry.detach(entity, type_id)
