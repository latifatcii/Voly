#!/usr/bin/env python3
"""Exercise Voly's Debug stdio MCP against the independent iOS network fixture.

Use after diagnostics-test.py, with the same isolated host and one simulator.
Run 'start', press POST /orders, run 'mock', press POST /orders and Request
/orders, run 'verify'. Run 'clean' if interrupted. Never points at another app.
"""
import json
import os
from pathlib import Path
import runpy
import sys

fixture = "local.voly.EarlyNetwork"
mcp = runpy.run_path(str(Path(__file__).with_name("diagnostics-test.py")))["call"]


def call(tool, **args):
    return mcp(tool, fixture, **args)["structuredContent"]


def clean():
    call("mock_clear")
    call("network_capture", enabled=False)


def start():
    clean()
    call("trace_clear")
    state = call("network_capture", enabled=True, host="127.0.0.1", ttl_seconds=240)
    assert state["details_enabled"] and not call("trace_read")["details_ids"]
    print("Capture enabled. Press POST /orders once.")


def mock():
    state = call("trace_read")
    assert len(state["events"]) == 1 and len(state["details_ids"]) == 1
    assert "notebook" not in str(state) and "O'Brien" not in str(state)
    event = state["details_ids"][0]
    details = call("network_details", id=event)
    assert "dummy-" not in str(details)
    req, res = details["request"], details["response"]
    assert req["method"] == "POST" and req["url"].endswith("/orders?demo=example")
    assert req["operation_name"] == "MakeOrder"
    assert req["query"] == [{"name": "demo", "value": "example"}]
    assert "fixture" in req["headers"].values() and "O'Brien" in req["body"]
    assert req["redacted"] and res["redacted"] and res["status"] == 201
    assert "from-fixture" in res["headers"].values()
    assert json.loads(res["body"])["items"][0]["name"] == "notebook"
    assert call("network_details", id=event, json_path="$.items[0].name")["value"] == "notebook"
    assert call("network_search", text="NOTEBOOK")["matches"][0]["id"] == event
    scoped = call("network_search", text="note*ok", mode="wildcard", fields=["responseBody"])
    hit = scoped["matches"][0]["hits"][0]
    assert hit["field"] == "responseBody" and hit["length"] == 8
    assert res["body"][hit["offset"]:hit["offset"] + hit["length"]] == "notebook"
    assert not call("network_search", text="notebook", fields=["requestBody"])["matches"]
    assert call("network_search", text="MakeOrder", fields=["operation"], whole_word=True)["count"] == 1
    bookmark = "Fixture " + os.urandom(5).hex()
    rules = {"methods": ["POST"], "statuses": [2], "rules": [
        {"field": "query", "op": "equals", "value": "demo=example"},
        {"field": "requestBody", "op": "contains", "value": "O'Brien"},
        {"field": "responseHeaders", "op": "contains", "value": "from-fixture"},
        {"field": "responseBody", "op": "regex", "value": "note[bB]ook"}]}
    call("network_save_filter", action="create", name=bookmark, filter=rules)
    try:
        assert any(p["name"] == bookmark for p in call("network_filters")["presets"])
        assert [row["id"] for row in call("trace_read", preset=bookmark)["events"]] == [event]
        assert call("network_search", preset=bookmark, text="notebook")["count"] == 1
        assert len(call("trace_export", preset=bookmark)["log"]["entries"]) == 1
        call("network_save_filter", action="update", name=bookmark, filter={"statuses": [4]})
        assert not call("trace_read", preset=bookmark)["events"]
        call("network_save_filter", action="update", name=bookmark, filter={"find":{
            "fields":["responseBody"], "text":"note?ook", "mode":"wildcard","wholeWord":True}})
        assert [row["id"] for row in call("trace_read", preset=bookmark)["events"]] == [event]
    finally:
        call("network_save_filter", action="delete", name=bookmark)
    print("Saved filters, multiple conditions, exact jumps, field scope, wildcard and regex passed.")
    command = call("compose_curl", id=event, body='{"count":4}')["command"]
    assert "dummy" not in command and '"count":4' in command
    call("trace_mark", id=event, marked=True, note="test bookmark")
    assert call("trace_read", query="marked:true note:bookmark")["events"][0]["id"] == event
    simple = call("trace_export")
    assert "notebook" not in str(simple) and "O'Brien" not in str(simple)
    detailed = call("trace_export", include_details=True)
    assert simple["log"]["entries"][0]["request"]["url"] == req["url"].split("?")[0]
    assert "notebook" in str(detailed) and "dummy-" not in str(detailed)
    for method, status, query in [("POST", 412, {}), ("POST", 418, {"demo": "example"}), ("GET", 429, {})]:
        criteria = {"request_headers": {"x-demo": "fixture"}, "operation_name": "MakeOrder"} if status == 418 else {}
        call("mock_set", method=method, host="127.0.0.1", path="/orders",
             response_headers={"X-Fixture": "custom-header"}, status=status, query_params=query,
             once=False, ttl_seconds=180, **criteria, body='{"message":"mocked"}')
    rules = call("trace_read")["mocks"]
    assert len(rules) == 3 and any(r["has_operation"] and r["request_header_count"] == 1 for r in rules)
    print("POST, response, redaction, query, JSONPath, search, cURL, marks and HAR passed.")
    print("Three concurrent rules set. Press POST /orders, then Request /orders.")


def verify():
    state = call("trace_read")
    events = state["events"]
    assert [item["status"] for item in events] == [201, 418, 429]
    assert len(state["details_ids"]) == 3 and len(state["mocks"]) == 3
    assert sorted(rule["hits"] for rule in state["mocks"]) == [0, 1, 1]
    for row in events[1:]:
        exchange = call("network_details", id=row["id"])
        assert row["mocked"] and "custom-header" in exchange["response"]["headers"].values()
        assert json.loads(exchange["response"]["body"])["message"] == "mocked"
    diff = call("network_compare", id=events[0]["id"], other_id=events[1]["id"], include_details=True)
    assert any(row["path"] == "$.response.status" for row in diff["differences"])
    call("mock_clear", rule_id=events[1]["rule_id"])
    assert len(call("trace_read")["mocks"]) == 2
    clean()
    state = call("trace_read")
    assert not state["details_ids"] and not state["details_enabled"] and not state["mocks"]
    try:
        call("network_details", id=events[0]["id"])
    except RuntimeError as error:
        assert "details" in str(error)
    else:
        raise AssertionError("Event still readable after erase")
    print("Concurrent rules, hit counts, priority, custom headers, structured compare, selective clear and erase passed.")


if __name__ == "__main__":
    assert os.environ.get("VOLY_DIAGNOSTICS_TESTS") == os.environ.get("VOLY_SCRIPTED_RUN") == "1"
    assert os.environ.get("VOLY_SCRIPTED_APPS") == fixture and os.environ.get("VOLY_SUPPORT_DIRECTORY")
    {"start": start, "mock": mock, "verify": verify, "clean": clean}[sys.argv[1]]()
