#!/usr/bin/env python3
"""Local-only stdio MCP check. See fixtures/ios-network/README.md for the four passes."""
import json
import os
from pathlib import Path
import runpy
import sys
import time

app = "local.voly.EarlyNetwork"
if (os.getenv("VOLY_SCRIPTED_APPS") != app or os.getenv("VOLY_SCRIPTED_RUN") != "1"
        or os.getenv("VOLY_DIAGNOSTICS_TESTS") != "1" or not os.getenv("VOLY_SUPPORT_DIRECTORY")):
    sys.exit("Use an isolated Debug Voly with only the Early Network fixture.")
mcp = runpy.run_path(str(Path(__file__).with_name("diagnostics-test.py")))["call"]
host = "127.0.0.1"


def call(tool, **args):
    start = time.perf_counter()
    result = mcp(tool, app, **args)["structuredContent"]
    if tool in ("network_details", "network_search", "network_compare", "trace_export", "mock_set"):
        print(tool, args.get("id", args.get("from_id", "")), round((time.perf_counter()-start)*1000, 1), "ms", flush=True)
    return result


def reset():
    call("network_capture", enabled=False)
    call("mock_clear")
    call("trace_clear")


def begin():
    reset()
    state = call("network_capture", enabled=True, hosts=[host, "localhost"], capacity=40, per_host_capacity=32,
                 ttl_seconds=600, memory_mib=32, body_limit_kib=5120)
    assert state["hosts"] == [host, "localhost"] and state["capacity"] == 40


def batch():
    state = call("trace_read")
    deadline = time.monotonic() + 8
    while state.get("pending_ids") and time.monotonic() < deadline:
        time.sleep(0.1)
        state = call("trace_read")
    assert not state.get("pending_ids")
    assert state["large_bodies"] and state["retained_bytes"] <= 32 << 20
    rows = state["events"]
    assert rows and len(rows) % 5 == 0, [(e["id"],e["path"],e["status"]) for e in rows]
    assert len(state["details_ids"]) == len(rows)
    return {e["path"]:e for e in rows[-5:]}


def inspect():
    rows = batch()
    for path, n in [("/search/widgets", 300270), ("/search/filters", 246212), ("/search/color-option-groups", 1024),
                    ("/demeter", 131072), ("/large", 5242880)]:
        row = rows[path]
        event = row["id"]
        assert row["status"] == 200 and not row["mocked"]
        meta = call("network_details", id=event, metadata_only=True)
        assert "body" not in meta["response"] and meta["response"]["original_bytes"] == n
        exchange = call("network_details", id=event)
        response = exchange["response"]
        assert "private!" not in response["body"] and response["redacted"]
        assert json.loads(response["body"])["last"] == "özgün"
        assert response["body_bytes"] == len(response["body"].encode()) == n
        assert len(exchange["request"]["headers"]) == 23 and len(response["headers"]) == 19
        expected = 28 if path == "/search/filters" else 21
        assert len(exchange["request"]["query"]) == expected
        print(path, n, "bytes, queries", expected, "headers", len(exchange["request"]["headers"]), len(response["headers"]))
        assert call("network_details", id=event, json_path="$.last")["value"] == "özgün"
        if path == "/demeter":
            assert row["request_bytes"] == 131072
            assert call("network_details", id=event, json_path="$.last", side="request")["value"] == "yazı"
            assert "yazı" in call("compose_curl", id=event)["command"]
        if path == "/search/filters":
            parts = []
            offset = 0
            while offset is not None:
                page = call("network_details", id=event, body_offset=offset)
                parts.append(page["body"])
                offset = page["next_offset"]
            assert "".join(parts) == response["body"]
    search = call("network_search", text="özgün", fields=["responseBody"])
    assert search["matched_exchange_count"] == search["occurrence_count"] == 5
    for details in [False, True]:
        har = call("trace_export", include_details=details)["log"]
        assert har["version"] == "1.2" and len(har["entries"]) == 5
        req = next(e["request"] for e in har["entries"] if e["request"]["method"] == "POST")
        assert req["bodySize"] == 131072 and ("postData" in req) == details
        assert ("özgün" in str(har)) == details and "private!" not in str(har)
    event = rows["/search/filters"]["id"]
    call("network_pin", id=event, pinned=True)
    assert event in call("trace_read")["pinned_ids"]
    call("mock_set", from_id=event, json_path="$.last", value="değiş", status=529, once=False, ttl_seconds=300,
         response_headers={"X-Rule":"A"}, query_params={"q":"kalem"}, request_headers={"X-Demo":"fixture"})
    for route, label in [("filters","B"), ("color-option-groups","C")]:
        call("mock_set", method="GET", host=host, path="/search/"+route, status=200, once=False, ttl_seconds=300,
             body=json.dumps({"last":label}), response_headers={"X-Rule":label})
    assert len(call("trace_read")["mocks"]) == 3
    print("Body, JSONPath, masking, pagination, search, HAR, large POST and 3 rules OK.")


def mocked():
    rows = batch()
    state = call("trace_read")
    assert sorted(r["hits"] for r in state["mocks"]) == [0,1,1]
    event = rows["/search/filters"]["id"]
    for route, label, tail in [("filters","A","değiş"),("color-option-groups","C","C")]:
        row = rows["/search/"+route]
        details = call("network_details", id=row["id"])
        assert row["mocked"] and label in details["response"]["headers"].values()
        assert call("network_details", id=row["id"], json_path="$.last")["value"] == tail
    search = call("network_search",text="529")
    assert search["matched_exchange_count"] == search["count"] == 1 and search["occurrence_count"] == 0
    assert search["matches"] == [{"id":event,"fields":["response.status"],"hits":[]}]
    source, = state["pinned_ids"]
    diff = call("network_compare", id=source, other_id=event, include_details=True)
    assert any(x["path"].endswith(".last") for x in diff["differences"])
    assert call("network_details", id=event, metadata_only=True)["response"]["original_bytes"] == 246212
    rule = rows["/search/filters"]["rule_id"]
    call("mock_set",rule_id=rule,enabled=False)
    assert any(r["rule_id"] == rule and not r["enabled"] for r in call("trace_read")["mocks"])
    call("mock_set",rule_id=rule,enabled=True)
    call("mock_clear",rule_id=rule)
    assert len(call("trace_read")["mocks"]) == 2
    call("mock_clear")
    call("mock_set",from_id=rows["/large"]["id"],json_path="$.last",value="yeni",once=True)
    print("Specific > fallback, hits 1/0/1, custom headers, 529 metadata, diff, toggle, selective clear OK.")


def finish():
    rows = batch()
    assert not rows["/search/filters"]["mocked"]
    event = rows["/large"]["id"]
    assert rows["/large"]["mocked"] and call("network_details",id=event,json_path="$.last")["value"] == "yeni"
    assert call("network_details",id=rows["/search/filters"]["id"],json_path="$.last")["value"] == "özgün"
    call("network_capture",enabled=False)
    assert not call("trace_read")["details_ids"]
    try:
        call("network_details",id=event)
    except RuntimeError as error:
        assert "details" in str(error)
    else:
        raise AssertionError("Expired event still accessible")
    reset()
    print("Large mock, real response restored, stop and erase OK.")
    try:
        for index in range(20):
            call("mock_set",method="GET",host=host,path=f"/local/{index}",status=204,once=False)
        assert len(call("trace_read")["mocks"]) == 20
        try:
            call("mock_set",method="GET",host=host,path="/local/overflow",status=204)
        except RuntimeError as error:
            assert "20" in str(error)
        else:
            raise AssertionError("Accepted rule 21")
        assert len(call("trace_read")["mocks"]) == 20
        print("20 active rules retained after refusing rule 21.")
    finally:
        reset()


if __name__ == "__main__":
    {"begin":begin, "inspect":inspect, "mocked":mocked, "finish":finish, "clean":reset}[sys.argv[1]]()
