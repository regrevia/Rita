# 可选群聊记忆

需要 Node 和本地 [lite-memory](https://github.com/regrevia/lite-memory) 源码。假设两仓库同级，在 Rita 根目录执行

```sh
node adapters/lite-memory/test.mjs ../lite-memory
dir="$HOME/.config/rita/plugins/lite-memory"
mkdir -p "$dir"
cp adapters/lite-memory/{plugin.json,run.mjs} "$dir/"
(cd ../lite-memory && pwd -P) > "$dir/source.txt"
```

在 Mac 重新打开 Rita，启用插件，进入设置选择记忆范围。项目开关管理群和项目，全局开关单独控制。默认均关闭。输入「沉淀：内容」「沉淀项目：内容」「沉淀全局：内容」并确认保存。「忘掉：标题」归档本群条目。不会自动学习。询问之前的约定、部署等问题时，相关记录会作为参考发给本轮参与者。

替代插件可声明 category 为 room-memory，实现 JSON-RPC 方法 memory/room。只使用可信插件，它会收到项目路径、群 ID 和查询片段或确认后的内容。请求字段及隔离测试见 test.mjs。context 返回最多 1200 字节摘要，明确询问记忆时最多 12288 字节，包含匹配的短正文，save 和 archive 返回布尔值。
