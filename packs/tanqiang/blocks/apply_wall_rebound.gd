extends "res://systems/vs/vs_block_impl.gd"
## 给目标挂一次碰墙反弹。前置条件沿用原作者版本：目标正被这一击击飞、
## 仍处于普通体，且最后一击来自施放者。条件不满足就静默跳过，不留组件。
## EntityBase.BodyState.NORMAL。积木里不静态引用实体类，避免类缓存未就绪时编译失败。

const BODY_NORMAL: int = 0

func run(ctx) -> Variant:
	var dft: Dictionary = ctx.defaults()
	var victim = ctx.to_entity(ctx.params.get("target", dft.get("target", "")))
	var attacker = ctx.entity
	if not _can_attach(attacker, victim):
		return false
	var duration: float = ctx.to_float(ctx.params.get("duration", dft.get("duration", 2.0)))
	if duration <= 0.0:
		return false
	ComponentRegistry.attach(victim, "yukariender:wall_rebound", {
		"ratio": ctx.to_float(ctx.params.get("ratio", dft.get("ratio", 0.7))),
		"lift": ctx.to_float(ctx.params.get("lift", dft.get("lift", 320.0))),
		"air_resistance": ctx.to_float(ctx.params.get("air_resistance", dft.get("air_resistance", 1.2))),
		"duration": duration,
		"launch_sequence": victim.launched_combo_cnt,
	}, attacker)
	return true

func _can_attach(attacker, victim) -> bool:
	if not is_instance_valid(attacker) or not is_instance_valid(victim):
		return false
	if attacker.is_queued_for_deletion() or victim.is_queued_for_deletion():
		return false
	if victim.hp <= 0 or victim.is_invincible() or victim.immobilize_active:
		return false
	if not victim.launch_active or victim.downed or victim.body_state != BODY_NORMAL:
		return false
	return victim.last_attacker == attacker
