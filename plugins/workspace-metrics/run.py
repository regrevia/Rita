#!/usr/bin/env python3
"""Minimal DSH-style JSON-RPC 2.0 example plugin for Rita."""
import json
import os
import sys


def count_workspace_stats(root: str):
    if not root or not os.path.isdir(root):
        return 0, 0
    ignored = {".git", ".build", "node_modules", ".swiftpm", "DerivedData"}
    files = 0
    swift_files = 0
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in ignored]
        for f in filenames:
            files += 1
            if f.endswith(".swift"):
                swift_files += 1
    return files, swift_files


def handle(req: dict):
    method = req.get("method", "")
    params = req.get("params") or {}
    req_id = req.get("id", 1)

    if method == "ui/renderPanel":
        root = params.get("project_root") or ""
        total_files, swift_files = count_workspace_stats(root)
        # Declarative UIElementDescriptor rendered natively by Rita's SwiftUI host
        descriptor = {
            "stack": {
                "axis": "vertical",
                "items": [
                    {
                        "monospacedMetric": {
                            "label": "源码文件总数",
                            "value": str(total_files),
                            "hoverDetail": root or None,
                        }
                    },
                    {
                        "monospacedMetric": {
                            "label": "Swift 文件",
                            "value": str(swift_files),
                            "hoverDetail": "全栈 Swift 6.4 原生模块",
                        }
                    },
                    {
                        "label": {
                            "text": "由独立进程 JSON-RPC 2.0 插件渲染",
                            "tone": "neutral",
                        }
                    },
                ],
            }
        }
        return {"jsonrpc": "2.0", "id": req_id, "result": descriptor}

    if method.startswith("hook/"):
        return {"jsonrpc": "2.0", "id": req_id, "result": {"ok": True}}

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def main():
    line = sys.stdin.readline()
    if not line:
        return
    req = json.loads(line)
    resp = handle(req)
    sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
    sys.stdout.flush()


if __name__ == "__main__":
    main()
