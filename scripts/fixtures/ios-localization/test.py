#!/usr/bin/env python3
"""Run via a dedicated Debug host against one synthetic login app in the foreground."""
import os
from pathlib import Path
import re
import runpy
import sys
import time

invoke = runpy.run_path(str(Path(__file__).resolve().parents[2] / "diagnostics-test.py"))["call"]
modes = {"forced", "following"}
prefix = "local.voly.Language."
mode = sys.argv[1] if len(sys.argv) == 2 else ""
allowed = set(os.getenv("VOLY_SCRIPTED_APPS", "").split(","))
app = prefix + mode
device = os.getenv("VOLY_SCRIPTED_SIMULATORS", "")
if (mode not in modes or not device or "," in device or not os.getenv("VOLY_SUPPORT_DIRECTORY")
        or os.getenv("VOLY_SCRIPTED_RUN") != "1" or os.getenv("VOLY_DIAGNOSTICS_TESTS") != "1"
        or app not in allowed or not allowed <= {prefix + suffix for suffix in modes}):
    sys.exit("Select following or forced on an isolated test host restricted to this fixture.")

forced = mode == "forced"


def check_label(expected):
    text = invoke("get_screen", app)["content"][0]["text"]
    assert expected in text, f"Login label did not show {expected}"


def run(tool, expected="Giriş Yap", **options):
    report = invoke(tool, app, **options)["structuredContent"]
    assert report["restored"] and report["settingsRestored"] and report["uiRestorationVerified"], report["restoration"]
    restoration, = report["restoration"]
    if options.get("languages") == ["tr", "ar", "en"]:
        assert restoration["inferredSourceLanguage"] == "tr"
        print("System preference", restoration["systemLanguage"], "bundle", restoration["bundleLanguage"],
              "inferred from labels", restoration["inferredSourceLanguage"])
    assert restoration["skippedControls"] == 0
    assert not report["partialRestoration"] and report["relaunchRequired"] is False
    check_label(expected)
    return report["results"]


listing = invoke("list_apps")["content"][0]["text"]
current = re.search(r"handle=(file:" + re.escape(device + ":" + app) + r":\d+)", listing)
if current:
    invoke("capture_launch", current.group(1))
else:
    invoke("capture_launch", bundle_id=app, simulator=device)
for _ in range(30):
    try:
        check_label("Giriş Yap")
        break
    except (RuntimeError, AssertionError):
        time.sleep(0.3)
else:
    raise AssertionError("No inspectable login screen after launch")

print(f"{app} initial Turkish login verified")
for tool in ("test_localizations", "run_ui_matrix"):
    rows = run(tool, languages=["tr", "ar", "en"])
    assert len(rows) == 3
    assert rows[-1]["localization"]["updated"] >= 1
    assert rows[1]["requestedDirection"] == "RTL"
    assert rows[1]["observedDirection"] == ("LTR" if forced else "RTL"), rows[1]["traits"]
    assert rows[1]["partial"] == forced, rows[1]["notes"]
    print(tool, "tr → ar → en → Turkish verified", rows[1]["traits"])
try:
    invoke("set_language", app, language="en")
    check_label("Log in")
    run("run_ui_matrix", expected="Log in", languages=["tr"])
    run("test_localizations", expected="Log in", languages=["ar"])
finally:
    invoke("set_language", app, language="system")
check_label("Giriş Yap")
print("Custom override restored, Turkish manual reset verified")
rtl, = run("run_ui_matrix", rtl=True)
assert rtl["partial"] == forced, rtl["notes"]
assert rtl["observedDirection"] == ("LTR" if forced else "RTL")
print("Explicit RTL observed", rtl["observedDirection"])
checks = [{"id": "login.title", "rule": "exists"}]
rows = run("run_ui_matrix", appearances=["light", "dark"], sizes=["large", "xxl"],
           contrast=["normal", "high"], config={"checks": checks})
assert len(rows) == 8
for row in rows:
    requested = row["requested"]["appearance"]
    mismatch = forced and requested == "dark"
    assert row["simulatorAppearance"] == requested
    assert row["observedAppearance"] == ("light" if forced else requested)
    assert row["layoutSettled"] and row["partial"] == mismatch, row["notes"]
    assert row["audit"]["passed"] == (0 if mismatch else 1)
    if mismatch:
        assert row["traits"]["controllerStyleOverride"] == "light"
        assert row["observedAudit"]["passed"] == 1
print(f"{len(rows)} variants verified, {sum(row['partial'] for row in rows)} expected partial rows")
