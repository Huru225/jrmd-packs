extends "res://systems/vs/vs_block_impl.gd"
## 本回合是否已经结算（含正常 KO 判定与任何插件强制结算）。
## 给“只结算一次”“结算后就别再出招”这类规则当守卫用，避免重复触发。

func run(_ctx) -> Variant:
	return bool(MatchConfig.round_settled)
