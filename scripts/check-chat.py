"""Offline check of the built CLI against a recording engine in a disposable workspace."""
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    binary = Path(sys.argv[1]).resolve(strict=True)
    project = root / "测试 project"
    project.mkdir()
    engine = root / "claude"
    engine.write_text('''#!/usr/bin/python3
import json, sys
from pathlib import Path
args = sys.argv[1:]
with Path(__file__).with_name("calls").open("a") as out:
    print(json.dumps(args), file=out)
if args[1].endswith("simulate-empty"):
    sys.exit(0)
if args[1].endswith("simulate-partial"):
    print(json.dumps({"type":"result","result":"unfinished-fragment"}))
    sys.exit(7)
if "--resume" in args and "stale" in args:
    sys.exit("session not found")
result = {"type": "result", "result": "OK"}
if "Rita static panel" in args[1] and "release list" in args[1]:
    result["result"] = json.dumps(["Build", "Test", "Ship"])
if "--resume" not in args:
    result["session_id"] = "fixture-session"
print(json.dumps(result))
''')
    engine.chmod(0o700)
    env = dict(HOME=tmp, PATH="/usr/bin:/bin", RITA_DATA_DIR=str(root / "data"),
               RITA_SOCKET_PATH="", RITA_CLI_CLAUDE_PATH=str(engine))

    def run(*args, payload=None, reject=False):
        result = subprocess.run([binary, *args], cwd=project, env=env, timeout=15,
                                text=True, input=payload, capture_output=True)
        if reject:
            assert result.returncode > 0, result
        else:
            result.check_returncode()
        return result.stdout

    def calls():
        return [json.loads(line) for line in (root / "calls").read_text().splitlines()]

    for args in [("chat", "--help"), ("chat", "-h"), ("chat", "-e", "claude", "--help")]:
        assert "rita chat" in run(*args)
    assert not (root / "calls").exists()
    chat = ("chat", "-t", "test")
    assert run(*chat, "-e", "claude", "-m", "fixture", "first").strip() == "OK"
    state = json.loads(run("state", "dump", "--fields", "project_models"))
    run("state", "patch", "-", payload=json.dumps({
        "schema_version": state["schema_version"], "base_revision": state["revision"],
        "project_models": {"thread:test::engine:claude": "fixture"},
    }))
    run(*chat, "继续")
    first, resumed = calls()
    assert first[:2] == ["-p", "first"] and "--resume" not in first
    assert resumed[:2] == ["-p", "继续"]
    assert resumed[resumed.index("--resume") + 1] == "fixture-session"
    assert resumed[resumed.index("--model") + 1] == "fixture"

    run(*chat, "stale")
    attempt, recovery = calls()[2:]
    assert "--resume" in attempt and "--resume" not in recovery
    assert all(recovery[1].count(text) == 1 for text in ("first", "继续", "stale"))
    assert recovery[recovery.index("--model") + 1] == "fixture"

    run(*chat, "-m", "other", "new")
    changed = calls()[-1]
    assert "--resume" not in changed and changed[changed.index("--model") + 1] == "other"
    run(*chat, "-C", tmp, "wrong workspace", reject=True)
    run(*chat, "-m", "", "empty model", reject=True)
    run(*chat, "-e", "unknown", "bad engine", reject=True)
    assert len(calls()) == 5
    panel = json.loads(run(*chat, "/plugin release-list release list"))
    assert panel["stack"]["items"][1]["label"]["text"] == "Test"
    assert "--resume" not in calls()[-1] and "--tools" in calls()[-1] and "first" not in calls()[-1][1]
    run("plugins", "preview", "release-list", reject=True)
    run(*chat, "/plugin release-list duplicate", reject=True)
    run(*chat, "/plugin ../bad invalid", reject=True)
    assert len(calls()) == 6
    run(*chat, "/plugin bad malformed", reject=True)
    assert not (project / "plugins/bad").exists()
    run("plugins", "enable", "release-list")
    assert json.loads(run("plugins", "preview", "release-list")) == panel
    print("PASS chat plugin creation, isolation, validation, approval and preview")
    print("PASS chat context, model selection, stale recovery and rejected inputs")
    run(*chat, "simulate-empty", reject=True)
    assert "unfinished-fragment" in run(*chat, "simulate-partial", reject=True)
    run(*chat, "-m", "fresh", "after failure")
    assert "unfinished-fragment" not in calls()[-1][1]
    print("PASS empty and interrupted chat failures stay out of subsequent model context")


    # Real process ownership across two invocations. A reader must leave live owners alone.
    with sqlite3.connect(root / "data/rita.db") as db:
        with subprocess.Popen(["/bin/sleep", "15"]) as owner:
            try:
                db.execute("UPDATE runs SET status='running', finished_at=NULL, owner_pid=? "
                           "WHERE rowid=(SELECT max(rowid) FROM runs)", (owner.pid,))
                db.commit()
                def owner_status():
                    run("state", "dump", "--fields", "project_models")
                    return db.execute("SELECT status FROM runs WHERE owner_pid=? ORDER BY rowid DESC LIMIT 1",
                                      (owner.pid,)).fetchone()[0]
                assert owner_status() == "running"
            finally:
                owner.terminate()
        assert owner_status() == "cancelled"
        assert owner_status() == "cancelled"
    print("PASS interrupted CLI run recovery preserves live owners and is idempotent")
