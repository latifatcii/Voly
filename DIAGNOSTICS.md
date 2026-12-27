# Simulator diagnostics

Use a test build and a test account. Voly loads its own simulator agent. No application code, proxy, network certificate or third-party service is required. The optional linked iOS SDK does not start this network observer. Device controls operate on simulators and emulators only.

## Capture a launch

1. Start Voly and the simulator or emulator. Select your app in **Simulators**. The Android target must be debuggable and allow the platform debug agent.
2. Press **⌘K**, search for **Network** and select **Requests**. Voly leaves pick mode when you switch to an interactive test panel.
3. Choose **Capture launch**. This terminates the selected process, discards its in-memory state and starts a new process. On iOS Voly checks the new PID, bundle, simulator, handshake and network observer before reporting success. If the app is running without an agent, select **Simulators → Relaunch… → Capture launch**. An MCP client can call `capture_launch` with the exact `bundle_id` and `simulator` UDID from `list_apps`, omitting `app`. This recovery path is limited to a running, uninstrumented simulator app. On Android Voly resolves a launcher activity in the selected package and asks ART to load the agent at startup. An ordinary attachment to an existing process cannot recover earlier calls.
4. Interact with the app. Search by host or path, or combine terms such as `method:GET status:>=400 slow:>300ms`. Select a row to inspect timing, status, route or supported JSON structure. **Insights** summarizes the current filter. A repeated route can represent legitimate polling or different inputs.

On iOS, **Capture launch** and MCP `capture_launch` use a single restart. Voly retains other developer libraries and supplies the same staged agent through the standard simulator launch environment and, when available, `XCTestBundleInjectPath`. Some simulator helpers read that path when they replace the library list. A clean simulator still needs the standard path. Voly leaves existing XCTest settings alone. This extra path applies only to explicit launch capture. It does not change the simulator’s global environment or ordinary launches.

| Transport | Observation | Simulation |
| --- | --- | --- |
| iOS Simulator URLSession HTTP(S) | The injected loader installs the observer before the app entry point. Completion order determines event IDs. Redirects can share one task. | Exact rules on supported foreground tasks. Offline and latency affect supported requests only. |
| Android Emulator OkHttp | Tested with OkHttp 4.12. Relies on compatible, unobfuscated per-call interceptors in the app process. | Exact rules, timeout, offline and delay on compatible calls. |
| Android HttpURLConnection | Best effort through cache callbacks when no other response cache is installed. Some calls never enter those callbacks. | Observation only. |

Traffic from other processes, WebKit, WebView, Cronet, background sessions, direct sockets and custom transports can be invisible. Initializers that run before the agent and requests completed before a late attachment cannot be recovered. If a test depends on complete coverage, compare with a controlled origin log. Never use these simulations to prevent a production write. An unmatched call can reach the server.

The process buffers 512 completed events. The visible panel drains pages of up to 200 and retains up to 5,000 events while open. It reports gaps and evictions. Reopening the panel starts with what the process still has. `trace_read` defaults to the newest page. For ordered export, pass `after: 0`, then use the returned `cursor` as the next exclusive `after`. Compare `dropped`, `cleared_through` and event IDs. A new process starts a new sequence. Re-select the handle from `list_apps` after launching. Pausing capture intentionally omits events and does not remove active simulations.

The normal trace omits query strings, request bodies, headers and response values. On iOS, an internal URLProtocol marker relates a forwarding task to the original request without sending a header. Independent requests to the same URL and real retries are separate events. A transport that recreates a request without its metadata can still break this relationship. Route masking is heuristic. Hostnames, route names, custom drawings, logs and JSON keys can still contain private information. To disable network inspection for one injected iOS launch, set `VOLY_DISABLE_NETWORK=1` in the app's launch environment.

## Copy a request as cURL

1. In **Network → Requests** select a row, choose **Capture cURL…** and confirm the exact host. Capture covers new requests for 60 seconds. A previous request cannot be reconstructed from its summary.
2. Repeat the interaction, such as opening a banner. Select the new request and choose **Copy cURL**. Voly places a shell-quoted command on the clipboard. It never runs that command.
3. Review the result before sharing or running it. It may still contain personal data. **Stop & erase**, pause, clear, changing the capture host, process exit or expiry discards the in-app buffer. Clipboard contents and responses already returned to an MCP client have their own lifetimes.

The buffer holds the most recent 20 requests started for one exact hostname, across ports. Voly preserves the request method, the app's URL with query parameters, available application headers and supported inline JSON or form bodies. The URL limit is 8 KiB. The header and body limits are 16 KiB each. Credentials in URL user info, cookies, authorization headers and recognized secret fields are removed or replaced. Filtering is heuristic. Transport-added headers, redirects and credentials may differ on replay. An authenticated request may therefore need fresh test credentials supplied outside Voly.

Supported sources are injected iOS Simulator URLSession tasks and compatible Android Emulator OkHttp calls. Voly skips Android platform cache callbacks and rejects unsupported exports such as file uploads, streams, custom bodies or binary data. Android header names must be unique. No stream is consumed to assemble a command.

For MCP, grant **Network summaries** and **cURL request export**. Starting or stopping a capture also requires full write access. Even with **Always Allow**, each capture expires and erases its buffer. Use a test account and send the following tool calls in order, substituting the current app and event ID.

| Tool | Example arguments |
| --- | --- |
| `curl_capture` | `{"app":"local.voly.EarlyNetwork","host":"127.0.0.1","enabled":true,"ttl_seconds":60}` |
| `trace_read` | `{"app":"local.voly.EarlyNetwork"}` after repeating the interaction. Choose an ID from `curl_ids`. |
| `export_curl` | `{"app":"local.voly.EarlyNetwork","id":6}` returns `command` and `redacted`. |
| `curl_capture` | `{"app":"local.voly.EarlyNetwork","enabled":false}` |

The lifetime is 1–300 seconds. The ordinary summary, analytics and history of agent tool names do not contain the exported request.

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
- **Device Controls** includes display overrides, supported permissions, routes, launch arguments and short recordings. Recording captures one full display without masking. On iOS, **Auto · App screen** (omit `display` or pass `"auto"`) matches the app’s scene to an integrated display when multiple panels are available. On iPhone Duo, fold for the outer screen (`primary`) or unfold for the inner one (`primary-1`) before starting. The result names the recorded display. An explicit selection never switches to another panel. A single black frame from the inner screen is discarded with an error. If automatic matching is ambiguous, show the app full screen or select a screen explicitly. Android accepts a physical display ID as a decimal string. Device changes can persist across apps. See [device controls and CI checks](AUDITS.md) for platform limits and restoration behavior.
- **URL Tester** can save test links without query strings, credentials or fragments for this Voly session. Supply an optional destination identifier to check the selected app after opening a URL.

## Agent permissions

Open **Diagnostics Studio → Agents** or the **AI Agents** menu. The menu groups the seven diagnostic permissions under **Diagnostics**. Choose a mode for each permission.

| Mode | Effect | MCP value |
| --- | --- | --- |
| Always Allow | Keep access across Voly restarts and updates. | `always` |
| Allow Until Quit | Access ends when Voly quits or restarts for an update. | `until_quit` |
| Never Allow | Deny access until you change the setting. | `never` |

New installations allow inspection only. Updates preserve previously saved choices. Setting **Allow Agents to Inspect Apps** to **Never Allow** blocks all MCP tool calls through Voly and clears temporary grants, including edits for the current process. Other **Always Allow** choices take effect again when you restore inspection.

Agents can read these settings through `diagnostics_status` and `get_app_state`. Both return current diagnostic access as booleans in `permissions` and the selected modes in `permission_modes`. Only you can change the modes in Voly. Independent direct debug clients manage access separately.

To verify a setup, use **Diagnostics Studio → Agents → Check tool list**. The same panel shows the client configuration and the last 50 tool names and timestamps.

| Permission | Mode key | What it allows |
| --- | --- | --- |
| Allow Agents to Inspect Apps | `inspect` | Basic inspection and access to the MCP server's other tools, subject to their own permissions. |
| Allow Agents to Change the App | `edit` | Full write access. **Allow Edits for Current Process Only** is a separate temporary grant for limited edits. Source writes still require your approval. |
| Allow Preference Values | `preferences` | Read preference values in `get_user_defaults`. |
| Network summaries | `network` | `trace_read`, `wait_for_request` and session contracts. Contract writes require editing access. |
| cURL request export | `curl` | `curl_capture`, `export_curl`. Requires Network summaries. Changing capture also requires full write access. |
| Network simulation | `simulation` | `trace_pause`, `trace_clear`, `mock_set`, `mock_clear`, `throttle`, `run_scenario`. Also requires summaries and full write access. |
| Simulator controls | `device` | `device_control`, display-changing matrices and session favorites. `capture_launch` requires this, summaries and full write access. |
| Performance metrics | `performance` | `performance_sample` |
| App console | `console` | `app_console` |
| Issue reports | `reports` | `design_diff`, `create_issue_report` and matrix HTML export |

## Regression checks

Use dedicated simulators or emulators. The fixtures do not link a Voly SDK.

- Follow [the iOS fixture instructions](scripts/fixtures/ios-network/README.md) to compare five startup tasks with the loopback server log.
- `VOLY_ANDROID_NETWORK_TEST=1 scripts/android-network-test.sh emulator-5554` builds a temporary Android fixture, checks 34 startup and concurrent requests, reconnects, checks a one-shot rule and removes its test installation. It refuses to overwrite an existing fixture. `--build-only` skips device operations.
- `scripts/diagnostics-test.py` runs a real stdio MCP regression against the foreground fixtures. Start a Debug Voly with a fresh `VOLY_SUPPORT_DIRECTORY`, `VOLY_SCRIPTED_RUN=1`, `VOLY_DIAGNOSTICS_TESTS=1`, `VOLY_SCRIPTED_SIMULATORS` set to the selected identifiers, and `VOLY_SCRIPTED_APPS` set to the comma-separated fixture names. Export `VOLY` as the full path to the built Voly executable. Run the script in that environment with one fixture bundle ID as an argument or both fixtures available. Optional `VOLY_TEST_VARIANTS=1`, `VOLY_TEST_LAUNCH_ARGS=1` and `VOLY_TEST_RECORDING=1` exercise system display changes with restoration, startup arguments and two-second display capture. Add `VOLY_TEST_DUO=open` on an unfolded Duo to verify both automatic and explicit inner-screen selection. Use `VOLY_TEST_DUO=closed` on a folded Duo to check the outer screen and rejection of an inactive inner screen. With `ffprobe` installed the test verifies video tracks and iOS duration. The test removes its own movie after checking it. For two isolated iOS simulators running the same fresh fixture, set both UDIDs, use only the iOS fixture argument and enable `VOLY_TEST_TWO_IOS=1` to verify that each restart leaves the other process and its trace intact. To exercise recovery, launch the iOS fixture before the scripted host, set its UDID first in the simulator list and use `VOLY_TEST_UNATTACHED=1`.
