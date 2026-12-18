shader_type canvas_item;
render_mode blend_mix, unshaded;
// 倒影用的“整帧离屏画布”基着色器：直接画本体那张 mesh。
// 不要退回“逐块画 Sprite2D 再合成”：块间过滤接缝、与本体 mesh 采样口径不一致、换帧时池子复用出错，倒影会错误化。
// 现在画布里就是本体 MeshInstance2D 的同一份 mesh，只把坐标系换到画布，采样走同一张单元格表 + 同一批图集页，
// 所以倒影 = 本体像素的逐点复制，不存在第二条组装路径。
// 遵守组合器契约：fragment 产 vec4 result（straight），链尾预乘 + COLOR 由 ShaderComposer 替换成模块链。
uniform sampler2D cellmap : filter_nearest, repeat_disable;
uniform vec2 cellmap_size = vec2(1.0, 1.0);
uniform float cellmap_offset = 0.0;
uniform vec2 canvas_size = vec2(1.0, 1.0); // 当前帧尺寸（像素）
uniform vec2 content_origin = vec2(0.0, 0.0); // 内容 bbox 左上角（帧像素）
uniform float cell_grid = 64.0;
uniform float grid_cols = 1.0;
uniform float grid_rows = 1.0;
uniform vec2 page_size = vec2(2048.0, 2048.0);
uniform vec2 world_off = vec2(0.0, 0.0); // 画布原点对应的世界像素（倒影也钉在世界里）
uniform vec2 vp_size = vec2(1.0, 1.0); // 离屏画布尺寸
// 页装成一张 Texture2DArray，页号 = layer（同一套图集，mesh 与倒影共用绑定方式）
uniform sampler2DArray pages : filter_nearest, repeat_disable;
vec4 _cm(int raw) {
	float f = float(raw);
	float col = mod(f, cellmap_size.x);
	float row = floor(f / cellmap_size.x);
	return textureLod(cellmap, (vec2(col, row) + vec2(0.5)) / cellmap_size, 0.0);
	}
	vec4 _page(int pid, vec2 uv) {
		return texture(pages, vec3(uv, float(pid)));
		}
// 与 chunk_frame.gdshader 的 sampleFrame 逐行同一口径（预乘域）
		vec4 sampleFrame(vec2 fuv) {
			vec2 fp = fuv * canvas_size;
			vec2 rel = fp - content_origin;
			if (rel.x < 0.0 || rel.y < 0.0) {
			return vec4(0.0);
			}
			vec2 cell = floor(rel / cell_grid);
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
			vec2 auv = (t0.xy + local) / page_size;
			return _page(int(t1.z), auv);
			}
			vec4 sampleFrameStraight(vec2 fuv) {
				vec4 p = sampleFrame(fuv);
				if (p.a <= 0.0) {
				return vec4(0.0);
				}
				return vec4(p.rgb / p.a, p.a);
				}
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
					vec4 sampleFrameStraightSmooth(vec2 fuv) {
						vec4 p = sampleFrameSmooth(fuv);
						if (p.a <= 0.0001) {
						return vec4(0.0);
						}
						return vec4(p.rgb / p.a, p.a);
						}
// 世界坐标只能在 vertex 里算（canvas_item 的 fragment 没有 MODEL_MATRIX），用 varying 传下来
						varying vec2 v_model_xy;
						void vertex() {
							v_model_xy = (MODEL_MATRIX * vec4(VERTEX, 0.0, 1.0)).xy;
							}
							vec2 flowmap_world_uv() {
								return world_off + v_model_xy;
								}
								void fragment() {
	// 画布坐标 -> 帧中心坐标 -> 帧 UV（与 chunk_frame 的 UV 口径一致）
									vec2 frame_uv = (v_model_xy - vp_size * 0.5 + canvas_size * 0.5) / canvas_size;
									vec4 result = sampleFrameStraight(frame_uv);
									result.rgb *= result.a;
									COLOR = result;
									}