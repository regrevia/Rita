"""Offline CLI integration: two engine fixtures, real JSON-RPC verifier, disposable Git repo."""
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve(strict=True)
sample = Path(__file__).resolve().parents[1] / "plugins" / "artifact-check"

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    repo = root / "project"
    plugin = repo / "plugins" / sample.name
    shutil.copytree(sample, plugin)
    writer = root / "dsh"
    writer.write_text('''#!/bin/sh
set -e
echo write >> "$0.calls"
echo '{}' > result.json
git add result.json
git commit -qm draft
echo review-this
''')
    reviewer = root / "claude"
    reviewer.write_text('''#!/bin/sh
case "$2" in *review-this*) echo review >> "$0.calls";; *) exit 2;; esac
echo '{"type":"result","result":"reviewed"}'
''')
    writer.chmod(0o700)
    reviewer.chmod(0o700)
    env = dict(HOME=tmp, PATH="/usr/bin:/bin", RITA_DATA_DIR=str(root / "data"),
               RITA_SOCKET_PATH="", RITA_CLI_DSH_PATH=str(writer), RITA_CLI_CLAUDE_PATH=str(reviewer))

    def git(*args, cwd=repo):
        subprocess.run(["git", *args], cwd=cwd, env=env, check=True, timeout=15)

    def run(*args, reject=False):
        p = subprocess.run([binary, *args], cwd=repo, env=env, text=True, capture_output=True, timeout=30)
        if reject:
            assert p.returncode > 0, p
        elif p.returncode != 0:
            raise AssertionError((args, p.stdout, p.stderr))
        return p.stdout

    git("init", "-q")
    git("config", "core.hooksPath", "/dev/null")
    git("config", "user.email", "fixture@example.com")
    git("config", "user.name", "Fixture")
    spec = {"workingDirectory": str(repo), "steps": [
        {"engine": "dsh", "permission": "edit", "prompt": "write"},
        {"engine": "claude", "prompt": "review ${previous}"}],
        "verify": {"plugin": sample.name, "tool": "json_object", "artifact": "result.json"}}
    (repo / "pipeline.json").write_text(json.dumps(spec))
    git("add", ".")
    git("commit", "-qm", "initial")
    config = ["--config", "pipeline.json", "--json"]
    run("run", *config, reject=True)
    assert not writer.with_suffix(".calls").exists()
    run("plugins", "enable", sample.name)
    run("run", "validate", *config)
    manifest = plugin / "plugin.json"
    raw = manifest.read_text()
    manifest.write_text(raw.replace('"allow"', '"ask"'))
    run("plugins", "enable", sample.name)
    run("run", "validate", *config, reject=True)
    manifest.write_text(raw)
    run("plugins", "enable", sample.name)
    events = [json.loads(line) for line in run("run", *config, reject=True).splitlines()]
    assert events[-1]["type"] == "error" and events[-2]["type"] == "verify", events
    rid = events[-1]["run_id"]
    record, = json.loads(run("run", "status", rid, "--json"))
    assert record["status"] == "needs_human" and record["current_step_index"] == 2
    assert record["total_steps"] == 3 and record["last_output"] == "reviewed"
    run("run", "merge", rid, reject=True)
    work = Path(record["worktree_path"])
    result = work / "result.json"
    assert not (repo / "result.json").exists()
    result.write_text('{"demo":true}')
    git("commit", "-qam", "fix", cwd=work)
    run("plugins", "disable", sample.name)
    run("run", "resume", rid, reject=True)
    run("plugins", "enable", sample.name)
    entry = plugin / "run.py"
    original = entry.read_bytes()
    entry.write_bytes(original + b"\n")
    run("run", "resume", rid, reject=True)
    entry.write_bytes(original)
    resumed = [json.loads(line) for line in run("run", "resume", rid, "--json").splitlines()]
    assert [e["type"] for e in resumed] == ["ready", "verify", "verified", "merge_ready", "done"]
    assert writer.with_suffix(".calls").read_text() == "write\n"
    assert reviewer.with_suffix(".calls").read_text() == "review\n"
    with sqlite3.connect(root / "data/rita.db") as db:
        rows = db.execute("SELECT role,content FROM messages WHERE thread_id=? ORDER BY rowid",
                          (record["thread_id"],)).fetchall()
        assert [role for role, _ in rows] == ["assistant", "assistant", "system", "system"], rows
        assert "未通过" in rows[2][1] and "已通过" in rows[3][1]
    result.write_text("{}")
    git("commit", "-qam", "regression", cwd=work)
    run("run", "merge", rid, reject=True)
    assert not (repo / "result.json").exists()
    git("revert", "--no-edit", "HEAD", cwd=work)
    run("run", "merge", rid)
    assert json.loads((repo / "result.json").read_text()) == {"demo": True}
    run("plugins", "init", "dev-panel")
    run("plugins", "preview", "dev-panel", reject=True)
    run("plugins", "enable", "dev-panel")
    preview = ("plugins", "preview", "dev-panel")
    assert json.loads(run(*preview))["label"]["text"] == "Hello from dev-panel"
    run(*preview, "missing", reject=True)
    entry = repo / "plugins/dev-panel/run.py"
    original = entry.read_text()
    entry.write_text(original.replace("Hello from", "Edited"))
    assert json.loads(run(*preview, "preview"))["label"]["text"] == "Edited dev-panel"
    entry.write_text(original.replace('"id": request["id"]', '"id": 42'))
    run(*preview, reject=True)
    entry.write_text(original.replace('"Hello from dev-panel"', '"x" * 100000'))
    run(*preview, reject=True)
    entry.write_text(original.replace('"label"', '"unknown"'))
    run(*preview, reject=True)
    print("PASS panel preview, approval, edited source, response validation and limits")
    print("PASS plugin approval, handoff, pause, resume without replay, history and guarded merge")

    # An interrupted reply write must not advance the resume cursor.
    git("rm", "-q", "result.json")
    git("commit", "-qm", "reset fixture")
    with sqlite3.connect(root / "data/rita.db") as db:
        db.execute("""CREATE TRIGGER interrupt_reply BEFORE INSERT ON messages
                      WHEN NEW.content='reviewed' BEGIN SELECT RAISE(ABORT, 'offline fault'); END""")
    events = [json.loads(line) for line in run("run", *config, reject=True).splitlines()]
    rid = events[-1]["run_id"]
    record, = json.loads(run("run", "status", rid, "--json"))
    assert record["status"] == "failed" and record["current_step_index"] == 1, record
    assert record["last_output"].strip() == "review-this"
    with sqlite3.connect(root / "data/rita.db") as db:
        db.execute("DROP TRIGGER interrupt_reply")
    resumed = [json.loads(line) for line in run("run", "resume", rid, "--json", reject=True).splitlines()]
    assert [e["engine"] for e in resumed if e["type"] == "start"] == ["claude"], resumed
    print("PASS workflow checkpoints survive interrupted reply storage")
