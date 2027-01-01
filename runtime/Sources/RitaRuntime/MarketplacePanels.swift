import Foundation
import RitaProtocol

/// Ship identical, inspectable plugin sources in the single-file CLI and the app.
/// Each installation contains just one reader and runs via the normal plugin host.
enum MarketplacePanels {
    static let entries = [
        entry("workspace-metrics", "工作区指标", "统计项目文件和 Swift 源文件。", "效率", "chart.bar.doc.horizontal"),
        entry("lite-memory", "Lite Memory", "查看当前项目的记忆和候选条数。", "记忆与上下文", "brain"),
        entry("parallel-agents", "Parallel Agents", "查看 Git 工作树、租约和合并队列。", "多智能体", "arrow.triangle.branch", ["git", "fs.read"]),
        entry("adb-mobile-use", "ADB 设备", "查看本机 ADB 服务已连接的设备数量。", "设备与预览", "iphone.gen3", ["loopback.adb"]),
        entry("envoy-distill", "Envoy", "提取链接、视频与文件内容。优先使用 Agent 自带的 Envoy。", "知识处理", "doc.text.magnifyingglass", ["process.envoy"])
    ]

    private static func entry(_ id: String, _ name: String, _ summary: String, _ category: String,
                              _ symbol: String, _ permissions: [String] = ["fs.read"]) -> PluginRegistryEntry {
        PluginRegistryEntry(id: id, name: name, version: "0.1.0", summary: summary, category: category,
                            author: "regrevia", repoURL: "builtin://" + id, systemImage: symbol,
                            permissions: permissions, slots: ["inspector.pane", "composer.accessory"])
    }

    static func write(_ entry: PluginRegistryEntry, to directory: URL) throws {
        let manifest = PluginManifest(id: entry.id, name: entry.name, version: entry.version,
            description: entry.summary, category: entry.category, entrypoint: "run.py",
            inspectorPanels: [.init(id: entry.id + ".overview", title: entry.name, systemImage: entry.systemImage)],
            composerActions: [.init(id: entry.id + ".overview", title: entry.name, systemImage: entry.systemImage)],
            permissions: entry.permissions)
        let reader: String
        switch entry.id {
        case "workspace-metrics":
            reader = #"""
import os
total = swift = 0
for _, dirs, names in os.walk(project()):
    dirs[:] = [d for d in dirs if d not in ('.git', '.build', 'node_modules', 'DerivedData', '.swiftpm')]
    total += len(names)
    swift += sum(name.endswith('.swift') for name in names)
metric('项目文件', total)
metric('Swift 文件', swift)
"""#
        case "lite-memory":
            reader = #"""
import hashlib, re
root = project()
key = (re.sub(r'[^\w.-]+', '-', root.name, flags=re.ASCII)[:32] or 'root')
key += '-' + hashlib.sha1(str(root).encode()).hexdigest()[:8]
folder = Path.home() / '.dsh' / 'lite-memory'
file = folder / key / 'state.json'
if not file.exists():
    return '当前项目暂无 Lite Memory 记录'
if file.resolve().parent != folder.resolve() / key or not file.is_file():
    return '记忆目录不可用'
with file.open('rb') as stream:
    raw = stream.read(2097153)
if len(raw) > 2097152:
    return '记忆文件过大'
data = json.loads(raw)
state = data['payload']
body = json.dumps(state, separators=(',', ':'), ensure_ascii=False).encode()
if (data.get('format') != 'dsh-lite-memory/state@4' or state.get('schemaVersion') != 4
        or state.get('cwd') != str(root) or state.get('scopeKey') != key
        or data.get('checksum') != 'sha256:' + hashlib.sha256(body).hexdigest()):
    return '项目记忆格式或校验不匹配'
metric('项目记忆', sum(e.get('status') != 'archived' for e in state['entries']))
metric('候选', len(state['candidates']))
"""#
        case "parallel-agents":
            reader = #"""
import subprocess
def git(*args):
    return subprocess.check_output(['/usr/bin/git', '--no-optional-locks', *args], cwd=project(),
                                   stderr=subprocess.DEVNULL, timeout=2, text=True)
try:
    common = git('rev-parse', '--path-format=absolute', '--git-common-dir').strip()
    trees = git('worktree', 'list', '--porcelain')
except subprocess.CalledProcessError:
    return '当前项目未找到 Git 仓库'
par = Path(common) / 'par'
metric('工作树', sum(line.startswith('worktree ') for line in trees.splitlines()))
for folder, name in [('leases', '租约记录'), ('land.waiting', '等待合并')]:
    metric(name, sum(1 for f in (par / folder).glob('*.json') if f.is_file()))
"""#
        case "adb-mobile-use":
            reader = #"""
import socket
# Query an already running local server. Do not start adb or send device commands.
try:
    with socket.create_connection(('127.0.0.1', 5037), timeout=1) as sock:
        sock.sendall(b'000chost:devices')
        with sock.makefile('rb') as stream:
            if stream.read(4) != b'OKAY':
                return 'ADB 查询失败'
            length = int(stream.read(4), 16)
            body = stream.read(length)
            if len(body) != length:
                return 'ADB 响应不完整'
except ConnectionRefusedError:
    return '本机 ADB 服务未启动'
states = [line.split(b'\t')[-1] for line in body.splitlines()]
metric('已连接', states.count(b'device'))
metric('待授权', states.count(b'unauthorized'))
metric('离线', states.count(b'offline'))
"""#
        case "envoy-distill":
            reader = #"""
import shutil, subprocess
local = Path.home() / '.local/bin/envoy'
exe = str(local) if local.is_file() else shutil.which('envoy')
if not exe:
    return '未找到 Envoy CLI'
status = json.loads(subprocess.check_output([exe, 'cache', 'status', '--json'],
                    stderr=subprocess.DEVNULL, timeout=3))
metric('素材记录', int(status['categories']['materials']['count']))
metric('占用', '%.1f MiB' % (status['total_bytes'] / 1048576))
metric('可清理', '%.1f MiB' % (status['reclaimable_bytes'] / 1048576))
"""#
        default: throw PluginInstallerError.invalidSource(entry.id)
        }
        let script = """
        import json, sys
        from pathlib import Path

        req = json.loads(sys.stdin.readline())
        items = []
        def metric(name, value):
            items.append({'monospacedMetric': {'label': name, 'value': str(value)}})

        def project():
            path = (req.get('params') or {}).get('project_root')
            if not path or not Path(path).is_absolute() or not Path(path).is_dir():
                raise NotADirectoryError()
            return Path(path).resolve()

        def read():
            \(reader.replacingOccurrences(of: "\n", with: "\n    "))

        reply = {'jsonrpc': '2.0', 'id': req['id']}
        if req['method'] != 'ui/renderPanel':
            reply['error'] = {'code': -32601, 'message': 'Unknown method'}
        else:
            try:
                note = read()
            except NotADirectoryError:
                note = '请选择项目'
            except Exception:
                note = '暂时无法读取数据'
            reply['result'] = ({'label': {'text': note, 'tone': 'neutral'}} if note else
                               {'stack': {'axis': 'vertical', 'items': items}})
        print(json.dumps(reply, ensure_ascii=False))
        """
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try RitaJSON.makeEncoder(prettyPrinted: true).encode(manifest).write(to: directory.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: directory.appendingPathComponent("run.py"))
    }
}
