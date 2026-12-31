"""A read-only Rita pipeline verifier. Never echo user content."""
import json
import sys


def reject_constant(value):
    raise ValueError(value)


def valid(path):
    limit = 1024 * 1024
    try:
        with open(path, "rb") as file:
            data = file.read(limit + 1)
        if len(data) > limit:
            return False
        value = json.loads(data.decode("utf-8"), parse_constant=reject_constant)
        return isinstance(value, dict) and bool(value)
    except (OSError, ValueError, RecursionError):
        return False


request = json.loads(sys.stdin.readline())
passed = request["method"] == "tool/json_object" and valid(request["params"]["artifact"])
print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": {"passed": passed}}))
