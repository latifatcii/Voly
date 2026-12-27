# Simulator diagnostics

Use a test build and a test account. Voly loads its own simulator agent. No application code, proxy, network certificate or third-party service is required. The optional linked iOS SDK does not start this network observer. Device controls operate on simulators and emulators only.

## Capture a launch

1. Start Voly and the simulator or emulator. Select your app in **Simulators**. The Android target must be debuggable and allow the platform debug agent.
2. Press **⌘K**, search for **Network** and select **Requests**. Voly leaves pick mode when you switch to an interactive test panel.
3. Choose **Capture launch**. This terminates the selected process, discards its in-memory state and starts a new process. On Android Voly resolves a launcher activity in the selected package and asks ART to load the agent at startup. An ordinary attachment to an existing process cannot recover earlier calls.
4. Interact with the app. Search by host or path, or combine terms such as `method:GET status:>=400 slow:>300ms`. Select a row to inspect timing, status, route or supported JSON structure. **Insights** summarizes the current filter. A repeated route can represent legitimate polling or different inputs.

| Transport | Observation | Simulation |
| --- | --- | --- |
| iOS Simulator URLSession HTTP(S) | The injected loader installs the observer before the app entry point. Completion order determines event IDs. Redirects can share one task. | Exact rules on supported foreground tasks. Offline and latency affect supported requests only. |
| Android Emulator OkHttp | Tested with OkHttp 4.12. Relies on compatible, unobfuscated per-call interceptors in the app process. | Exact rules, timeout, offline and delay on compatible calls. |
| Android HttpURLConnection | Best effort through cache callbacks when no other response cache is installed. Some calls never enter those callbacks. | Observation only. |

Traffic from other processes, WebKit, WebView, Cronet, background sessions, direct sockets and custom transports can be invisible. Initializers that run before the agent and requests completed before a late attachment cannot be recovered. If a test depends on complete coverage, compare with a controlled origin log. Never use these simulations to prevent a production write. An unmatched call can reach the server.

The process buffers 512 completed events. The visible panel drains pages of up to 200 and retains up to 5,000 events while open. It reports gaps and evictions. Reopening the panel starts with what the process still has. `trace_read` defaults to the newest page. For ordered export, pass `after: 0`, then use the returned `cursor` as the next exclusive `after`. Compare `dropped`, `cleared_through` and event IDs. A new process starts a new sequence. Re-select the handle from `list_apps` after launching. Pausing capture intentionally omits events and does not remove active simulations.

Voly omits query strings, request bodies, headers and response values. Route masking is heuristic. Hostnames, route names, custom drawings, logs and JSON keys can still contain private information. To disable network inspection for one injected iOS launch, set `VOLY_DISABLE_NETWORK=1` in the app's launch environment.

## Test a failure and verify its UI

| Request detail | Latency distribution | Response simulation |
| --- | --- | --- |
| ![Example request](assets/inspector-network.png) | ![Example histogram](assets/inspector-insights.png) | ![Example rule](assets/inspector-simulation.png) |

The images show sample data rendered by Voly's native debug preview.

Choose **Simulate** on a request or enter the method, host and exact path. Replace any masked identifiers with test values. A rule matches every query string for that method, host and path. Apply one synthetic HTTP response, an empty array, a delay or timeout. The status range is 200–599. Responses accept up to 32 KiB of JSON, delays up to 10 seconds and rule lifetimes up to 300 seconds. A process has one response rule and one general delay or offline setting. **Open** and **Save** store the response and UI target. Load any separate checks file again after opening a saved scenario. Remove each separately. Saved scenario files can contain your supplied response and deep link. Keep them local and use synthetic values.

For an automated check use `run_scenario`. The following is an example tool argument object for the standalone iOS fixture.

```json
{
  "app": "local.voly.EarlyNetwork",
  "method": "GET",
  "host": "127.0.0.1",
  "path": "/orders",
  "status": 503,
  "body": "{\"message\":\"Try again\"}",
  "delay_ms": 175,
  "accessibility_id": "network-log",
  "expected_text": "503",
  "timeout_ms": 15000
}
```

Press **Request /orders** in the fixture while the tool waits. In your own app an optional `url` can trigger the action. Voly first confirms a hit on the unique rule, then checks a stable visible element and optional text. Use a distinctive expected value or supply `config` with saved checks to distinguish an error state from a view that was already visible. The tool removes its own rule on success or failure. If disconnected, its rule expires after 45 seconds. Each wait has its own timeout. Automatic warnings are advisory. Review `passed`, `audit` and `restored`.

Enable **JSON** or call `trace_pause` with `{"paused":false,"inspect_json":true}` before making a request. This enables bounded structural sampling on supported JSON responses. Field names are filtered, arrays are sampled, and some callbacks have no accessible data. `response_contract` accepts the event `id` and an `action` of `save`, `compare` or `remove`. Save and compare within the current host session using the same app, route and status. Disabling JSON removes captured structures from the trace. Explicitly saved contracts remain in memory until removed or Voly exits.

## Diagnostics Studio and device actions

| Process vitals | Device actions |
| --- | --- |
| ![Example vitals](assets/inspector-studio.png) | ![Device controls](assets/inspector-device.png) |

- **Vitals** samples CPU, memory, frame callbacks and frame gaps. These are indicative process measurements. CPU may exceed 100% and the memory metrics differ between platforms. The first sample warms up the counters.
- **Console** shows recent logs for the selected process. Filtering suppresses some sensitive patterns. Review the remaining lines before sharing.
- **Design** compares a local PNG of the same aspect ratio. Use overlay opacity, grid, channel tolerance, and top or bottom exclusion percentages. Pink pixels mark changes at a working resolution capped at 1,600 pixels on the longest side. The first changed area is mapped to a nearby view in a fresh tree when available. This mapping can be approximate on animated screens. The comparison image is unmasked.
- **Report** saves a standalone HTML file with reproduction notes, measurements and a masked image. Add IDs of sensitive views. Review images, drawn text and notes before sharing. The screenshot and audit are sequential samples. A matrix row's **Report** button reruns that condition and captures before restoration. MCP clients can pass `issue_report:true` for one variant in `run_ui_matrix` without raw thumbnails. Share only the reviewed HTML.
- **Device Controls** includes display overrides, supported permissions, routes, launch arguments and short recordings. Recording captures the full display without masking. Device changes can persist across apps. See [device controls and CI checks](AUDITS.md) for platform limits and restoration behavior.
- **URL Tester** can save test links without query strings, credentials or fragments for this Voly session. Supply an optional destination identifier to check the selected app after opening a URL.

## Agent permissions

Voly exposes the same diagnostics through its existing MCP server. Open **Diagnostics Studio → Agents** to test the local connection, preview client configuration, review the last 50 tool names and timestamps, and grant permissions. Diagnostic permissions start disabled, expire on quit and clear when agent access is disabled. Inspect `diagnostics_status` for permissions and tool availability. These switches govern requests through the Voly app. A user running an independent direct debug client manages its access separately.

| Grant | Tools |
| --- | --- |
| Network summaries | `trace_read`, `wait_for_request` and session contracts. Contract writes require editing access. |
| Network simulation | `trace_pause`, `trace_clear`, `mock_set`, `mock_clear`, `throttle`, `run_scenario`. Also requires summaries and full write access. |
| Simulator controls | `device_control`, display-changing matrices and session favorites. `capture_launch` requires this, summaries and full write access. |
| Performance metrics | `performance_sample` |
| App console | `app_console` |
| Issue reports | `design_diff`, `create_issue_report` and matrix HTML export |

## Regression checks

Use dedicated simulators or emulators. The fixtures do not link a Voly SDK.

- Follow [the iOS fixture instructions](scripts/fixtures/ios-network/README.md) to compare five startup tasks with the loopback server log.
- `VOLY_ANDROID_NETWORK_TEST=1 scripts/android-network-test.sh emulator-5554` builds a temporary Android fixture, checks 34 startup and concurrent requests, reconnects, checks a one-shot rule and removes its test installation. It refuses to overwrite an existing fixture. `--build-only` skips device operations.
- `scripts/diagnostics-test.py` runs a real stdio MCP regression against the foreground fixtures. Start a Debug Voly with a fresh `VOLY_SUPPORT_DIRECTORY`, `VOLY_SCRIPTED_RUN=1`, `VOLY_DIAGNOSTICS_TESTS=1`, `VOLY_SCRIPTED_SIMULATORS` set to the selected identifiers, and `VOLY_SCRIPTED_APPS` set to the comma-separated fixture names. Export `VOLY` as the full path to the built Voly executable. Run the script in that environment with one fixture bundle ID as an argument or both fixtures available. Optional `VOLY_TEST_VARIANTS=1`, `VOLY_TEST_LAUNCH_ARGS=1` and `VOLY_TEST_RECORDING=1` exercise system display changes with restoration, startup arguments and two-second display capture. The test removes its own movie after checking it.
