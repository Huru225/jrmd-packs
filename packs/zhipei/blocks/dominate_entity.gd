extends "res://systems/vs/vs_block_impl.gd"
## 命中即结束本回合，并在下一回合改用对手当前角色。
## 只认场上的双方本体，不做任何按键/技能槽绑定；能不能发动由技能自己判定。

func run(ctx) -> Variant:
	var dft: Dictionary = ctx.defaults()
	var caster = ctx.entity
	var target = ctx.to_entity(ctx.params.get("target", dft.get("target", "")))
	if not is_instance_valid(caster) or not is_instance_valid(target) or caster == target:
		return false
	if not caster.is_inside_tree():
		return false
	if MatchConfig.current_mode == MatchConfig.GameMode.TEST:
		return false
	if caster.hp <= 0 or caster.is_dead or target.hp <= 0 or target.is_dead:
		return false

	var arena = caster.get_tree().current_scene
	if not is_instance_valid(arena):
		return false
	if not arena.has_method("get_player_number") or not arena.has_method("request_round_resolution"):
		return false
	var winner: int = arena.get_player_number(caster)
	if winner == 0 or arena.get_player_number(target) != 3 - winner:
		return false

	var dominated: String = MatchConfig.current_character_id(3 - winner)
	if dominated.is_empty():
		return false
		# 先按正常回合收尾把继承值算出来，再压栈换角色：
		# 压栈会把继承值清成“满血登场”，顺序反了支配来的角色就会继承发动者的残血。
	if not arena.request_round_resolution(winner, caster):
		return false
	if not MatchConfig.push_character_override(winner, dominated):
		push_warning("[支配] 回合已结算，但临时出战角色压栈失败：%s" % dominated)
		return false
	return true
