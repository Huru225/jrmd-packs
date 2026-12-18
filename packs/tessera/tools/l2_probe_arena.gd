extends Node

## 探针用最小 arena 替身：实体在空场景里没有 arena，_handle_input 会空引用。
## 这里只提供实体读到的字段，让它的 _physics_process 安静跑起来。

var battle_started := true
