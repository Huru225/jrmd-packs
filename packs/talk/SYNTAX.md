# 对话脚本语法

对话脚本以标签 `<name>` 划分段落，使用 `</name>` 结束。通过 `talkStart("name")` 跳转到指定段落。

## 基础指令

### `@` — 设置发言人

```
@角色名
```

当前段落后续所有对话均使用此发言人，直到遇到下一个 `@`。

发言人也支持 BBCode：

```
@[color=red]Boss[/color]
```

### `A` — 对话文本

```
A文本内容
```

逐字显示的打字机效果。支持可选参数，放在 `[cmd:key=val,...]` 中：

```
A[cmd:speed=0.5]慢速文本
A前一半[cmd:wait=0.5]停顿半秒后一半
A前半慢[cmd:speed=2]后半快[speed=0.5]又变慢
```

| 参数 | 说明 | 默认值 |
|------|------|--------|
| `speed` | 语速，越小越快 | 1.5 |
| `wait` | 停顿时长（秒） | — |

`[cmd:]` 可出现在文本任意位置（句首/句中/多次），`speed` 和 `wait` 可组合在同一个标记中：

```
A[cmd:wait=0.3,speed=2]先停顿再加速
```

文本中支持 `${}` 嵌入 Godot 表达式，以及 BBCode 标签（见下方独立章节）：

```
A你当前有 ${gold} 金币。
A[color=yellow]注意！[/color] 前方高能。
```

### `B` — 分支选项

```
B(选项文字,事件)(选项文字,事件)
```

每对 `()` 为一个选项。支持的事件类型：

| 事件 | 说明 |
|------|------|
| `talk;段落名` | 跳转到指定对话段落 |
| `back` | 返回上一级 |

示例：

```
B(接受任务,task;清理狼群)(拒绝,talk;拒绝对话)
```

选项文字也支持 BBCode：

```
B([color=yellow]金色选项[/color],talk;event1)([b]重要[/b],talk;event2)
```

### `S` — 设置变量

```
S变量名=值
```

存入 `SaveManager.playerData.talkVal`，值也会经过 Godot 表达式求值。

### `?` — 条件分支

```
?${表达式}#事件
```

用 Godot 表达式求值，结果为真时触发事件。

```
?${W == 1}#talk;x
?${K > 3 && W < 10}#task;boss
```

### `#` — 跳转事件

```
#事件
```

等价于 B 指令中的事件行。

## BBCode 支持

对话文本（`A`）、发言人（`@`）、选项文字（`B`）均使用 `RichTextLabel`，支持标准 BBCode 标签。常用标签：

| 标签 | 效果 |
|------|------|
| `[b]文字[/b]` | **粗体** |
| `[i]文字[/i]` | *斜体* |
| `[color=red]文字[/color]` | 彩色文字 |
| `[font_size=30]文字[/font_size]` | 字号放大 |
| `[url=xxx]文字[/url]` | 超链接 |

BBCode 可以与 `[cmd:...]` 和 `${}` 混用：

```
A[cmd:speed=2][font_size=28]大字快读[/font_size]
A[cmd:wait=0.3][color=red]停顿后红色登场[/color]
A你获得了 [color=yellow]${gold}[/color] 金币！
```

完整文档：[Godot RichTextLabel BBCode](https://docs.godotengine.org/en/stable/tutorials/ui/rich_text_label.html)

## 完整示例

```
<c>
@村长
A欢迎来到红叶村！
A[cmd:speed=2]最近村外不太平啊...
B(接受任务,task;清理狼群)(拒绝,talk;拒绝对话)
</c>

<拒绝对话>
@村长
A唉...那算了。
</拒绝对话>

<w>
?${W != 1}#talk;x
A现在 W=1
SW=1
</w>
```
