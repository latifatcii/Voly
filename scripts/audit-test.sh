#!/usr/bin/env bash
# Device-free checks for the packaged CLI, CI exit codes and Voly socket path.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# == 0 ]]; then
  swift build --package-path Packages/VolyCore --product volyctl
  set -- "$(swift build --package-path Packages/VolyCore --show-bin-path)/volyctl"
fi
python3 - "$1" <<'PY'
import json, pathlib, socket, subprocess, sys, tempfile
import xml.etree.ElementTree as XML

def invoke(code, *args):
    run = subprocess.run([sys.argv[1], "check", *args], text=True, capture_output=True, timeout=12)
    assert run.returncode == code, (run.returncode, args, run.stderr, run.stdout)
    return run.stdout

assert "Usage" in invoke(0, "--help")
assert json.loads(invoke(0, "--demo", "--format", "json"))["warnings"] == 2
invoke(1, "--demo", "--app", "com.store")
view = dict(id=1, className="UILabel", accessibilityIdentifier='title<&"',
            frame=dict(x=16, y=50, width=180, height=40),
            text="Private customer name", font="System Regular 17", state=[], flags=["truncated"],
            isHidden=False, alpha=1, clipsToBounds=False, children=[], omittedChildren=0)
screen = dict(appName="Shop", bundleIdentifier="com.shop", screenSize=dict(width=320, height=640),
              scale=2, orientation="portrait", appearance="light", contentSizeCategory="L",
              topViewController="Checkout", roots=[view], viewCount=1, isTruncated=False)
config = dict(screen="Checkout", checks=[dict(id=view["accessibilityIdentifier"], rule="noTruncation"),
                                         dict(id=view["accessibilityIdentifier"], rule="height", expected=40)])
with tempfile.TemporaryDirectory(prefix="voly-audit-", dir="/tmp") as temp:
    snapshot, rules, endpoint = [pathlib.Path(temp, f) for f in ["screen.json", "checks.json", "inspector.sock"]]
    rules.write_text(json.dumps(config))
    snapshot.write_text(json.dumps(screen))
    target = ["--snapshot", snapshot, "--platform", "ios"]
    check = target + ["--config", rules]
    hint = json.loads(invoke(0, *target, "--format", "json"))
    assert hint["violations"] == 0 and hint["warnings"] == 1
    result = json.loads(invoke(2, *check, "--format", "json"))
    assert result["passed"] == result["violations"] == 1
    assert "Private customer" not in json.dumps(result)
    snapshot.write_text(json.dumps({"screenDescription":{"_0":screen}}))
    suite = XML.fromstring(invoke(2, *check, "--format", "junit"))
    assert suite.attrib["tests"] == "2" and suite.attrib["failures"] == "1"
    assert view["accessibilityIdentifier"] in suite.find("testcase").attrib["name"]
    assert len(suite.findall("testcase/failure")) == 1
    assert "1 failed" in invoke(0, *check, "--report-only")
    screen["isTruncated"] = True
    snapshot.write_text(json.dumps(screen))
    skipped = XML.fromstring(invoke(3, *check, "--fail-on-skipped", "--format", "junit"))
    assert skipped.attrib["skipped"] == "2" and skipped.attrib["failures"] == "0"
    assert "partial" in invoke(0, *check)
    screen["isTruncated"] = False
    view["flags"] = []
    snapshot.write_text(json.dumps(screen))
    assert "2 passed" in invoke(0, *check)
    invoke(1, "--snapshot", snapshot)
    invoke(1, *target, "--app", "com.shop")
    invoke(1, *target, "--format", "html")
    invoke(1, *target, "--android", "emulator")
    # Validate the relay contract without connecting to a real user session.
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(endpoint))
        listener.listen()
        listener.settimeout(5)
        proc = subprocess.Popen([sys.argv[1], "check", "--socket", str(endpoint), "--app", "Shop:123",
                                 "--config", rules, "--format", "json"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            with listener.accept()[0] as client:
                client.settimeout(5)
                query = json.loads(client.makefile("rb").readline())
                assert query["method"] == "tools/call"
                assert query["params"] == {"name":"audit_screen", "arguments":{"config":config,"app":"Shop:123"}}
                response = {"jsonrpc":"2.0", "id":query["id"],
                            "result":{"content":[], "structuredContent":result, "isError":False}}
                client.sendall(json.dumps(response).encode() + b"\n")
            out, err = proc.communicate(timeout=5)
            assert proc.returncode == 2 and json.loads(out) == result, (proc.returncode, out, err)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    rules.write_text('{"checks":[{"rule":"unknown","id":"title"}]}')
    invoke(1, *check)
print("volyctl check passed offline, XML, JSON, socket and exit-code tests")
PY
