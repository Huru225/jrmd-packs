shader_type canvas_item;
render_mode blend_mix, unshaded;
// 每帧一张 mesh + 单元格表的 base shader。
// 顶点是帧坐标（像素，原点在帧中心，与整帧贴图口径一致）；片元先算
// frame_uv = (VERTEX + frame_origin) / canvas_size，再查单元格表取该格在图集页里的矩形来采样 ——
// 任意帧坐标都能取到像素，所以 flowmap / 内发光这类跨块采样不需要整帧贴图，也没有 64px 接缝。
// 单元格表 cellmap.bin（RGBA32F，每格 2 texel）：texel0 = 页内 x,y,w,h；
// texel1 = 帧内 dx,dy,页号,有效位；空格 texel1.w = 0 -> 透明。
// 遵守组合器契约：fragment 产出 vec4 result（straight），链尾一行预乘 + COLOR 由组合器替换。
uniform sampler2D cellmap : filter_nearest, repeat_disable;
uniform vec2 cellmap_size = vec2(1.0, 1.0);
uniform float cellmap_offset = 0.0;
uniform vec2 canvas_size = vec2(1.0, 1.0);
uniform vec2 content_origin = vec2(0.0, 0.0); // 内容 bbox 左上角（帧像素）
uniform vec2 frame_origin = vec2(0.0, 0.0); // canvas_size * 0.5
uniform float cell_grid = 64.0;
uniform float grid_cols = 1.0;
uniform float grid_rows = 1.0;
uniform vec2 page_size = vec2(2048.0, 2048.0);
// 所有图集页装成一张 Texture2DArray，页号就是 layer —— 只占一个采样器，
// 所以页数没有上限，打包器可以放心按“页面积最省”挑小页（显存最低）。
// 页是贴边打包的，块与块挨着，线性过滤会吸到邻块边像素 -> 一律 nearest。
uniform sampler2DArray pages : filter_nearest, repeat_disable;
uniform vec4 self_mod : source_color = vec4(1.0, 1.0, 1.0, 1.0);
// 取单元格表的第 raw 个 texel（2 个 texel 一格，按行连续排）
vec4 _cm(int raw) {
	float f = float(raw);
	float col = mod(f, cellmap_size.x);
	float row = floor(f / cellmap_size.x);
	return textureLod(cellmap, (vec2(col, row) + vec2(0.5)) / cellmap_size, 0.0);
	}
	vec4 _page(int pid, vec2 uv) {
		return texture(pages, vec3(uv, float(pid)));
		}
// 帧坐标 -> 图集像素（预乘，图集页烘焙时已是预乘）
		vec4 sampleFrame(vec2 fuv) {
			vec2 fp = fuv * canvas_size;
			vec2 rel = fp - content_origin;
			if (rel.x < 0.0 || rel.y < 0.0) {
			return vec4(0.0);
			}
			vec2 cell = floor(rel / cell_grid);
	// 负格号必须挡掉：内容原点左边/上边的那一圈 ring 格会算出负格号，
	// 直接拿去做下标会绕到上一行末尾、采到别的格子的像素（外圈出现一圈“花边”）。
			if (cell.x < 0.0 || cell.y < 0.0 || cell.x >= grid_cols || cell.y >= grid_rows) {
			return vec4(0.0);
			}
			int base = int(cellmap_offset) + int(cell.y) * int(grid_cols) + int(cell.x);
			vec4 t0 = _cm(base * 2);
			vec4 t1 = _cm(base * 2 + 1);
			if (t1.w < 0.5) {
			return vec4(0.0);
			}
			vec2 local = fp - t1.xy;
			if (local.x < 0.0 || local.y < 0.0 || local.x >= t0.z || local.y >= t0.w) {
			return vec4(0.0);
			}
	// fp 是像素中心（帧坐标 + 0.5），所以 local 天然落在像素中心的偏移上，
	// 采样坐标就是 t0.xy + local —— 再加 0.5 会整体偏半个像素，格子边界上出现
	// 取到邻块/邻格的一条 1px 亮线（踩过，别再加）。
			vec2 auv = (t0.xy + local) / page_size;
			return _page(int(t1.z), auv);
			}
// 帧坐标 -> straight 色（模块链用这个；图集是预乘存的，这里还原）
			vec4 sampleFrameStraight(vec2 fuv) {
				vec4 p = sampleFrame(fuv);
				if (p.a <= 0.0) {
				return vec4(0.0);
				}
				return vec4(p.rgb / p.a, p.a);
				}
// 双线性版本的 sampleFrame（预乘域插值，透明像素不会把颜色拉黑）。
// 为什么不用 sampler 的 filter_linear：图集页是贴边打包的，线性过滤会吸到
// 邻块的像素（M1 就是为这个才全用 nearest）。要“平滑”只能自己做 4 tap，
// 每个 tap 仍按像素中心 nearest 取，等价于逐像素双线性但不跨块。
				vec4 sampleFrameSmooth(vec2 fuv) {
					vec2 fp = fuv * canvas_size;
					vec2 ip = floor(fp);
					vec2 fr = fp - ip;
					vec2 c00 = (ip + vec2(0.5, 0.5)) / canvas_size;
					vec2 c10 = (ip + vec2(1.5, 0.5)) / canvas_size;
					vec2 c01 = (ip + vec2(0.5, 1.5)) / canvas_size;
					vec2 c11 = (ip + vec2(1.5, 1.5)) / canvas_size;
					vec4 s00 = sampleFrame(c00);
					vec4 s10 = sampleFrame(c10);
					vec4 s01 = sampleFrame(c01);
					vec4 s11 = sampleFrame(c11);
					return mix(mix(s00, s10, fr.x), mix(s01, s11, fr.x), fr.y);
					}
// 平滑版 straight（去预乘后返回；alpha~0 时返回全透明，避免 0/0）
					vec4 sampleFrameStraightSmooth(vec2 fuv) {
						vec4 p = sampleFrameSmooth(fuv);
						if (p.a <= 0.0001) {
						return vec4(0.0);
						}
						return vec4(p.rgb / p.a, p.a);
						}
// 世界坐标（像素）：flowmap 用它把纹理钉在关卡里（角色走动时纹理滑过身上）
// 世界坐标只能在 vertex 里算（canvas_item 的 fragment 没有 MODEL_MATRIX），用 varying 传下来
						varying vec2 v_model_xy;
						void vertex() {
							v_model_xy = (MODEL_MATRIX * vec4(VERTEX, 0.0, 1.0)).xy;
							}
							vec2 flowmap_world_uv() {
								return v_model_xy;
								}
								void fragment() {
	// 帧坐标来自顶点烘好的 UV（不是 VERTEX）：mesh 的 UV 就是帧像素坐标归一化值，
	// 缩放 / 翻转都走节点 transform，不会污染采样坐标。
									vec2 frame_uv = UV;
									vec4 result = sampleFrameStraight(frame_uv);
									result *= self_mod;
									result.rgb *= result.a;
									COLOR = result;
									}