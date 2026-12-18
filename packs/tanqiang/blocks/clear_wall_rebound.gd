extends "res://systems/vs/vs_block_impl.gd"
## 提前移除目标身上的弹墙；没有挂过就什么都不做。

func run(ctx) -> Variant:
	var dft: Dictionary = ctx.defaults()
	var victim = ctx.to_entity(ctx.params.get("target", dft.get("target", "")))
	if is_instance_valid(victim):
		ComponentRegistry.detach(victim, "yukariender:wall_rebound")
	return null
