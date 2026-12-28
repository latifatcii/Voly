#!/usr/bin/env python3
"""Opt-in Voly MCP smoke test against the two local network fixtures only.

Run in a Debug test environment with VOLY, VOLY_SUPPORT_DIRECTORY,
VOLY_SCRIPTED_RUN, VOLY_SCRIPTED_APPS and VOLY_DIAGNOSTICS_TESTS set.
Both independent fixtures must be in the foreground on their simulators.
This restarts the fixtures. No edits to their app sources are needed.
"""
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import time


IOS = "local.voly.EarlyNetwork"
ANDROID = "dev.voly.netfixture"


def call(tool, app=None, **args):
    if app:
        args["app"] = app
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
               "params": {"name": tool, "arguments": args}}
    proc = subprocess.run([os.environ["VOLY"], "--mcp"], input=json.dumps(request) + "\n",
                          capture_output=True, text=True, timeout=60, check=True,
                          env=dict(os.environ, VOLY_MCP_NO_LAUNCH="1"))
    response = json.loads(proc.stdout)
    if "error" in response:
        raise RuntimeError(str(response["error"])[:300])
    result = response["result"]
    if result.get("isError"):
        raise RuntimeError(tool + " " + result["content"][0]["text"][:240])
    return result


def check_two_simulators():
    """Keep the non-target PID and all its requests unchanged across relaunch."""
    devices = os.environ["VOLY_SCRIPTED_SIMULATORS"].split(",")
    assert len(devices) == 2 and len(set(devices)) == 2

    def instances():
        text = call("list_apps")["content"][0]["text"]
        found = re.findall(r"handle=(file:([^: ]+):local\.voly\.EarlyNetwork:\d+)", text)
        assert len(found) == 2 and {device for _, device in found} == set(devices)
        return {device: handle for handle, device in found}

    def startup(handle):
        call("wait_for_request", handle, query="/ready", timeout_ms=10000)
        result = call("trace_read", handle)["structuredContent"]
        rows = result["events"]
        assert result["observer_installed"] and sorted(e["path"] for e in rows) == sorted(
            ["/early", "/launch", "/temporary", "/async", "/ready"])
        assert all(e["status"] == 200 and not e["mocked"] for e in rows)
        return rows

    current = instances()
    if os.getenv("VOLY_TEST_FORCE_LIGHT") == "1":
        matrix = call("run_ui_matrix", current[devices[0]], appearances=["dark"])["structuredContent"]
        row = matrix["results"][0]
        assert matrix["restored"] and row["partial"] and row["requested"]["appearance"] == "dark"
        assert row["appearance"] == "light" and row.get("observedAudit") and row["notes"]
        print("  verified forced light is reported separately from requested dark", flush=True)
    for target, other in [devices, list(reversed(devices))]:
        startup(current[target])
        untouched = startup(current[other])
        call("capture_launch", current[target])
        new = instances()
        assert new[target] != current[target] and new[other] == current[other]
        assert startup(new[other]) == untouched
        startup(new[target])
        print("  verified independent launch on", target, flush=True)
        current = new


def inspect(app):
    print("Checking", app, flush=True)
    call("list_apps")
    if app == IOS and os.getenv("VOLY_TEST_UNATTACHED") == "1":
        device = os.environ["VOLY_SCRIPTED_SIMULATORS"].split(",")[0]
        call("capture_launch", bundle_id=IOS, simulator=device)
        early = call("wait_for_request", app, query="/ready", timeout_ms=10000)["structuredContent"]
        assert early["observer_installed"]
        initial = call("trace_read", app)["structuredContent"]
        assert sorted(e["path"] for e in initial["events"]) == sorted(["/early", "/launch", "/temporary", "/async", "/ready"])
        print("  attached and verified startup on a previously uninstrumented simulator app", flush=True)
    status = call("diagnostics_status")["structuredContent"]
    assert status["tools"] >= 64 and status["calls"][0]["name"] == "diagnostics_status"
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
        duo = os.getenv("VOLY_TEST_DUO") if app == IOS else None
        expected = "primary-1" if duo in ("open", "1") else "primary"
        displays = [(None, expected)]
        if expected == "primary-1":
            displays.append(("primary-1", "primary-1"))
        for requested, display in displays:
            options = {} if requested is None else {"display": requested}
            recording = call("device_control", app, action="record", seconds=2, **options)["structuredContent"]
            assert recording["display"] == display, recording["display"]
            path = Path(recording["path"])
            assert path.parent == Path.home() / "Movies" / "Voly" and path.name.startswith("Voly-")
            assert path.suffix in (".mp4", ".mov") and path.stat().st_size > 0
            print("  recorded", display, path.stat().st_size, "bytes", flush=True)
            if shutil.which("ffprobe"):
                probe = subprocess.check_output([
                    "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                    "stream=codec_name,width,height,nb_frames,duration", "-of", "json", str(path)
                ], text=True, timeout=10)
                video = json.loads(probe)["streams"][0]
                print("  video", video, flush=True)
                assert video["width"] > 0 and video["height"] > 0 and int(video["nb_frames"]) >= 1
                if app == IOS:
                    assert float(video["duration"]) >= 1.98
            path.unlink()
        if duo == "closed":
            try:
                inactive = call("device_control", app, action="record", seconds=2, display="primary-1")
            except RuntimeError as error:
                assert "primary-1" in str(error) and "black frame" in str(error), error
                print("  inactive inner display correctly rejected", flush=True)
            else:
                path = Path(inactive["structuredContent"]["path"])
                if path.parent == Path.home() / "Movies" / "Voly" and path.name.startswith("Voly-"):
                    path.unlink()
                raise AssertionError("Expected an inactive inner display with the Duo folded")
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
        assert trace["observer_installed"]
        assert sorted(paths) == sorted(["/early", "/launch", "/temporary", "/async", "/ready"]), paths
    else:
        assert paths.count("/startup") == 1 and paths.count("/platform/startup") == 1
        assert paths.count("/burst") == 16 and paths.count("/platform/burst") == 16
    assert not trace.get("details_enabled")
    scope = {"types":["json"], "methods":["GET"]}
    if app == ANDROID:
        scope["rules"] = [{"field":"httpVersion", "op":"equals", "value":"h1"}]
    summaries = call("trace_read", app, filter=scope)["structuredContent"]["events"]
    assert summaries and all(row.get("response_kind") == "json" for row in summaries)
    if app == ANDROID:
        assert all(row.get("http_version") == "h1" for row in summaries)
    path = "/early" if app == IOS else "/startup"
    hit = call("network_search", app, fields=["url"], text=path)["structuredContent"]
    assert hit["count"] > 0 and hit["matches"][0]["hits"][0]["field"] == "url"
    print("  metadata filters and masked URL search OK", flush=True)
    print("  startup OK", len(paths), "events", flush=True)
    call("trace_pause", app, paused=True)
    assert call("trace_read", app)["structuredContent"]["paused"]
    call("trace_pause", app, paused=False, inspect_json=True)
    call("trace_clear", app)
    if app == ANDROID:
        try:
            call("network_capture", app, host="127.0.0.1", enabled=True, ttl_seconds=60)
            call("mock_set", app, method="GET", host="127.0.0.1", path="/orders",
                 query_params={"test": "fixture-query"}, request_headers={"x-test": "fixture-header"},
                 operation_name="FixtureOp", response_headers={"X-Fixture": "fixture-debug"},
                 status=429, delay_ms=100, body='{"message":"fixture-mock"}', once=True)
            hit = call("wait_for_request", app, query="mocked:true status:429", timeout_ms=10000)
            row = hit["structuredContent"]["events"][0]
            assert row["duration_ms"] >= 95 and row["shape"] and "fixture-mock" not in str(row)
            def exchange(event_id):
                for _ in range(30):
                    data = call("network_details", app, id=event_id)["structuredContent"]
                    if not data["response"].get("pending"):
                        return data
                    time.sleep(0.1)
                raise AssertionError("App did not consume the response")
            mock = exchange(row["id"])
            assert mock["request"]["operation_name"] == "FixtureOp"
            assert mock["response"]["headers"]["X-Fixture"] == "fixture-debug"
            assert "fixture-mock" in mock["response"]["body"]
            next_page = call("wait_for_request", app, after=row["id"],
                             query="path:/orders -path:/platform status:200", timeout_ms=10000)
            real = exchange(next_page["structuredContent"]["events"][0]["id"])
            assert "fixture-secret" not in str(real) and "fixture-value" in real["response"]["body"]
            assert real["response"]["redacted"] and "Set-Cookie" not in real["response"]["headers"]
            criteria = {"statuses":[2], "find":{"text":"fixture-v?lue","mode":"wildcard","fields":["responseBody"]}}
            real_id = next_page["structuredContent"]["events"][0]["id"]
            assert real_id in [e["id"] for e in call("trace_read", app, filter=criteria)["structuredContent"]["events"]]
            hits = call("network_search", app, filter=criteria, fields=["responseBody"], text="fixture-value")["structuredContent"]
            assert any(group["id"] == real_id and group["hits"][0]["length"] == 13 for group in hits["matches"])
            print("  scoped search, HTTP headers, GraphQL, mock and real response bodies and filtering OK", flush=True)
            call("response_contract", app, action="save", id=row["id"])
            result = call("response_contract", app, action="compare", id=row["id"])
            assert result["structuredContent"]["matches"]
            print("  HTTP 429, delay, wait, schema and contract OK", flush=True)
        finally:
            call("mock_clear", app)
            call("network_capture", app, enabled=False)
            call("trace_pause", app, paused=False, inspect_json=False)
        after = call("trace_read", app)["structuredContent"]
        assert not any("shape" in e for e in after["events"])


if __name__ == "__main__":
    selected = sys.argv[1:] or [IOS, ANDROID]
    if (os.getenv("VOLY_SCRIPTED_RUN") != "1" or os.getenv("VOLY_DIAGNOSTICS_TESTS") != "1"
            or not os.getenv("VOLY_SUPPORT_DIRECTORY") or not os.getenv("VOLY_SCRIPTED_SIMULATORS")
            or not set(selected) <= set(os.getenv("VOLY_SCRIPTED_APPS", "").split(",")) <= {IOS, ANDROID}):
        sys.exit("Run with the isolated scripted test host and fixture allowlist.")
    if os.getenv("VOLY_TEST_TWO_IOS") == "1":
        assert selected == [IOS]
        check_two_simulators()
    else:
        for target in selected:
            inspect(target)
    print("Diagnostics MCP smoke passed")
