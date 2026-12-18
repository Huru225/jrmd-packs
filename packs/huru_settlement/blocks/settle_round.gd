extends "res://systems/vs/vs_block_impl.gd"
## 直接结算本回合：跳过 KO 减速、收招等待与死亡动画，立刻按既定流程收尾。
##
## 走的是 arena.gd#request_round_resolution——与“时间到”和内建的插件强制结算同一条路径，
## 所以胜方继承血量、奥义点、换人顺序、结算演出都与正常判定一致；不伪造伤害、不改 hp 结算逻辑。
##
## 条件不满足（已经结算 / 不在战斗中 / 联机中 / 落败方已经死了）时静默返回 false，
## 要不要提示、要不要重试由调用方决定。

const WINNER_SELF: String = "施放者"
const WINNER_TARGET: String = "目标"
const WINNER_P1: String = "玩家1"
const WINNER_P2: String = "玩家2"
const WINNER_HIGH_HP: String = "血量更高者"

const KILLER_SELF: String = "施放者"
const KILLER_TARGET: String = "目标"
const KILLER_NONE: String = "不记录"

func run(ctx) -> Variant:
	var dft: Dictionary = ctx.defaults()
	var caster: EntityBase = ctx.entity
	if not is_instance_valid(caster) or not caster.is_inside_tree():
		return false
	if caster.is_quitting:
		return false
		# 已经定局就别再插一脚：request_round_resolution 自己也会拒，这里先短路省一次查找。
	if MatchConfig.round_settled:
		return false
		# 联机不走这条：它绕开锁步的回合收尾路径，本地强行推进会让两端分叉。
	if MatchConfig.netplay_active:
		return false

	var arena: Node = _find_arena(caster)
	if arena == null:
		return false
	if not arena.has_method("get_player_number") or not arena.has_method("request_round_resolution"):
		return false

	var winner_mode: String = String(ctx.params.get("winner", dft.get("winner", WINNER_SELF)))
	var killer_mode: String = String(ctx.params.get("killer", dft.get("killer", KILLER_SELF)))
	var target: EntityBase = null
	if winner_mode == WINNER_TARGET or killer_mode == KILLER_TARGET:
		target = ctx.to_entity(ctx.params.get("target", dft.get("target", "")))
		if not is_instance_valid(target) or target == caster:
			return false

	var winner: int = _resolve_winner(arena, caster, target, winner_mode)
	if winner not in [1, 2]:
		return false
	var killer = _resolve_killer(caster, target, killer_mode)
	return bool(arena.request_round_resolution(winner, killer))
	## 胜方换算成 1 / 2；算不出来（或两边血量一样）返回 0。

func _resolve_winner(arena: Node, caster: EntityBase, target: EntityBase, mode: String) -> int:
	match mode:
		WINNER_SELF:
			return int(arena.get_player_number(caster))
		WINNER_TARGET:
			return int(arena.get_player_number(target)) if is_instance_valid(target) else 0
		WINNER_P1:
			return 1
		WINNER_P2:
			return 2
		WINNER_HIGH_HP:
			var p1 = arena.get("player1")
			var p2 = arena.get("player2")
			if not is_instance_valid(p1) or not is_instance_valid(p2):
				return 0
			if p1.hp == p2.hp:
				return 0
			return 1 if p1.hp > p2.hp else 2
	return 0
	## 记录到 last_attacker 上的人：影响结算语音与“这回合是谁打的”。

func _resolve_killer(caster: EntityBase, target: EntityBase, mode: String) -> EntityBase:
	match mode:
		KILLER_SELF:
			return caster
		KILLER_TARGET:
			return target if is_instance_valid(target) else null
		KILLER_NONE:
			return null
	return caster
	## 战斗场景根自带 request_round_resolution。先用 current_scene，找不到再按方法向上找，
	## 免得插件被挂在子场景/预览里时静默失效。

func _find_arena(entity: EntityBase) -> Node:
	var tree := entity.get_tree()
	if tree == null:
		return null
	var scene := tree.current_scene
	if is_instance_valid(scene) and scene.has_method("request_round_resolution"):
		return scene
	var node: Node = entity
	while node != null:
		if node.has_method("request_round_resolution"):
			return node
		node = node.get_parent()
	return null
