#!/usr/bin/env python3
"""Opt-in Voly MCP smoke test against the two local network fixtures only.

Run in a Debug test environment with VOLY, VOLY_SUPPORT_DIRECTORY,
VOLY_SCRIPTED_RUN, VOLY_SCRIPTED_APPS and VOLY_DIAGNOSTICS_TESTS set.
Both independent fixtures must be in the foreground on their simulators.
This restarts the fixtures. No edits to their app sources are needed.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time


IOS = "local.voly.EarlyNetwork"
ANDROID = "dev.voly.netfixture"


def call(name, app=None, **args):
    if app:
        args["app"] = app
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
               "params": {"name": name, "arguments": args}}
    proc = subprocess.run([os.environ["VOLY"], "--mcp"], input=json.dumps(request) + "\n",
                          capture_output=True, text=True, timeout=60, check=True,
                          env=dict(os.environ, VOLY_MCP_NO_LAUNCH="1"))
    response = json.loads(proc.stdout)
    if "error" in response:
        raise RuntimeError(str(response["error"])[:300])
    result = response["result"]
    if result.get("isError"):
        raise RuntimeError(name + " " + result["content"][0]["text"][:240])
    return result


def inspect(app):
    print("Checking", app, flush=True)
    call("list_apps")
    status = call("diagnostics_status")["structuredContent"]
    assert status["tools"] >= 50 and status["calls"][0]["name"] == "diagnostics_status"
    print("  live MCP tools", status["tools"], flush=True)
    state = call("get_app_state", app)["structuredContent"]
    assert all(state["permissions"].values()) and state["simulator"]
    for _ in range(2):
        metrics = call("performance_sample", app)["structuredContent"]
        time.sleep(0.3)
    assert metrics["memory_mb"] > 0 and "fps" in metrics and "cpu" in metrics
    lines = call("app_console", app)["structuredContent"]["lines"]
    assert len(lines) <= 100
    print("  performance and console OK", flush=True)
    png = next(part["data"] for part in call("screenshot", app)["content"] if part["type"] == "image")
    diff = call("design_diff", app, png=png, tolerance=24, include_capture=True)
    assert len(diff["content"]) == 3 and 0 <= diff["structuredContent"]["percent"] <= 100
    report = call("create_issue_report", app, steps="Try <script>unsafe</script>")["structuredContent"]
    assert "&lt;script&gt;unsafe" in report["html"] and report["masked"] > 0
    print("  screenshot, design diff and masked HTML OK", flush=True)
    if os.getenv("VOLY_TEST_VARIANTS") == "1":
        results = call("run_ui_matrix", app, appearances=["light", "dark"], sizes=["large", "xxxl"])["structuredContent"]
        assert results["restored"] and len(results["results"]) == 4
        for row in results["results"]:
            print("  matrix", row["label"], "partial" if row["partial"] else "verified", row["notes"], flush=True)
        single = call("run_ui_matrix", app, appearances=["dark"], issue_report=True)["structuredContent"]
        assert single["restored"] and "Inspection Lab" in single["html"]
        print("  variant report OK", flush=True)
    if os.getenv("VOLY_TEST_RECORDING") == "1":
        recording = call("device_control", app, action="record", seconds=2)["structuredContent"]
        path = Path(recording["path"])
        assert path.parent == Path.home() / "Movies" / "Voly" and path.name.startswith("Voly-")
        assert path.suffix in (".mp4", ".mov") and path.stat().st_size > 0
        print("  recorded", path.stat().st_size, "bytes", flush=True)
        path.unlink()
    if os.getenv("VOLY_TEST_LAUNCH_ARGS") == "1":
        extras = ["volyTest=enabled"] if app == ANDROID else ["-VolyFixture", "enabled"]
        call("device_control", app, action="launch", arguments=extras)
    else:
        call("capture_launch", app)
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        time.sleep(1)
        call("list_apps")
        try:
            trace = call("trace_read", app)["structuredContent"]
        except RuntimeError:
            continue
        paths = [row["path"] for row in trace["events"]]
        if len(paths) >= (5 if app == IOS else 34):
            break
    else:
        raise RuntimeError("Timed out waiting for startup events")
    assert trace["cleared_through"] == 0 and not trace["inspect_json"]
    assert len({e["id"] for e in trace["events"]}) == len(paths)
    assert all(e["status"] == 200 and not e["mocked"] for e in trace["events"])
    if app == IOS:
        assert sorted(paths) == sorted(["/early", "/launch", "/temporary", "/async", "/ready"]), paths
    else:
        assert paths.count("/startup") == 1 and paths.count("/platform/startup") == 1
        assert paths.count("/burst") == 16 and paths.count("/platform/burst") == 16
    print("  startup OK", len(paths), "events", flush=True)
    call("trace_pause", app, paused=True)
    assert call("trace_read", app)["structuredContent"]["paused"]
    call("trace_pause", app, paused=False, inspect_json=True)
    call("trace_clear", app)
    if app == ANDROID:
        try:
            call("mock_set", app, method="GET", host="127.0.0.1", path="/orders",
                 status=429, delay_ms=100, body='{"message":"in-memory test"}', once=True)
            hit = call("wait_for_request", app, query="mocked:true status:429", timeout_ms=10000)
            row = hit["structuredContent"]["events"][0]
            assert row["duration_ms"] >= 95 and row["shape"] and "in-memory test" not in str(row)
            call("response_contract", app, action="save", id=row["id"])
            result = call("response_contract", app, action="compare", id=row["id"])
            assert result["structuredContent"]["matches"]
            print("  HTTP 429, delay, wait, schema and contract OK", flush=True)
        finally:
            call("mock_clear", app)
            call("trace_pause", app, paused=False, inspect_json=False)
        after = call("trace_read", app)["structuredContent"]
        assert not any("shape" in e for e in after["events"])


if __name__ == "__main__":
    selected = sys.argv[1:] or [IOS, ANDROID]
    if (os.getenv("VOLY_SCRIPTED_RUN") != "1" or os.getenv("VOLY_DIAGNOSTICS_TESTS") != "1"
            or not os.getenv("VOLY_SUPPORT_DIRECTORY") or not os.getenv("VOLY_SCRIPTED_SIMULATORS")
            or not set(selected) <= set(os.getenv("VOLY_SCRIPTED_APPS", "").split(",")) <= {IOS, ANDROID}):
        sys.exit("Run with the isolated scripted test host and fixture allowlist.")
    for target in selected:
        inspect(target)
    print("Diagnostics MCP smoke passed")
