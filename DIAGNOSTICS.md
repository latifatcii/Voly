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

## Inspect a request and response

1. In **Network → Requests** select a row, choose **Capture… → Request & response** and confirm the hostname and duration. Use a test account. Starting a new capture discards the previous buffer. A previous summary cannot be expanded retroactively.
2. Repeat the interaction and select the new row. **Request** shows the filtered URL, ordered query items, application headers and supported body. **Response** shows status, headers and body. **Schema** remains a separate, lower-detail option. Expand the inspector for more room. The text viewer supports formatted and raw views, search, copying and JSON field selection with paths such as `$.items[0].name`.
3. **Edit…** opens a draft. Change method, URL, headers and body. **Copy cURL** only copies. **Repeat…** opens a local review with Cancel selected by default. **Send Once** makes a real request from the Mac to the original HTTP or HTTPS scheme, host and port. A write can change backend data. The temporary URLSession has no saved credentials, cookie jar or cache and does not follow redirects. Mac routing, OS-generated headers and authentication can differ from the app. The result is shown separately from the app trace.
4. **Mock…** starts a synthetic rule using a supported JSON response. Review any imported query conditions, redacted fields and headers before applying. **Stop & erase** clears the capture. Clipboard contents, saved files, applied rules and data already returned to clients have independent lifetimes.

| Request body | Request editor | Response headers |
| --- | --- | --- |
| ![JSON request](assets/inspector-network-request.png) | ![Draft editor](assets/inspector-network-edit.png) | ![Headers](assets/inspector-network-response-headers.png) |

Capture is limited to the latest 20 exchanges started for one exact host, across ports, for 1–300 seconds. The URL limit is 8 KiB. Request headers and body are limited to 16 KiB each. Response headers are limited to 16 KiB and complete response bodies to 256 KiB. Draft bodies can be up to 64 KiB. Voly supports inline JSON, form data and compatible UTF-8 text. Oversize or unsupported bodies carry an omission reason. Credentials, cookies, recognized secret fields and token-like values are filtered heuristically. Other values and path segments can still identify people. Review output before sharing.

On iOS the agent observes supported URLSession completion handlers, async tasks and compatible data delegates. A custom transport, download or unobserved delegate can produce a summary without a body. Android OkHttp can report `pending` while the app consumes a stream. Closing early, errors or an unsupported source can prevent a complete body. Voly does not read ahead to complete a capture. A redirect outside the selected host cannot supply a response body to that capture.

### Filter, save and find

Press **⌘F** to filter routes. Try `method:post status:2xx -path:health`, `failed:true | slow:>500ms`, `bytes:>1mb`, `id:42`, `mocked:true`, `color:blue` or `note:checkout`. A space joins terms with AND, a vertical bar separates alternatives and a leading minus excludes a term.

- Select several status families, methods or content types. Values in one group are alternatives. Different groups and the Errors, Slow (over 500 ms), Mocked and Bookmarked buttons narrow the result together. Click a column to sort, reverse, then return to arrival order.
- Open **Advanced filters** with the sliders button. Combine up to ten conditions with **All · AND** or **Any · OR**. These conditions apply alongside the quick filters and route text. Duplicate a rule with **⌘N**, remove it with **⇧⌘N** and move with **⌘↑** and **⌘↓**. Disable a rule to keep it for later. Choose **Apply** to change the table.
- Right-click a request to focus or exclude a host, match a path or status, or set a bookmark color. Right-click a header or query item to filter by its name and value, exclude it, or start a search.
- Open **Saved filters** with the bookmark button. Give the current combination a name, then choose **Save new**. Pinned filters appear in the bar. Click one to apply it, or use its menu to update, rename, unpin or delete it. **All** clears the active filter without deleting any saved names.
- Up to 40 named filters are shared across apps on this Mac and survive relaunch. Voly saves only the names, pin settings and criteria you choose. A term pasted from a request may itself contain private information. Avoid saving sensitive terms.

| Advanced conditions | Pinned filters |
| --- | --- |
| ![Host and response status conditions](assets/inspector-network-filters.png) | ![Pinned combinations with a selected API error filter](assets/inspector-network-saved.png) |

Press **⇧⌘F** to find individual occurrences. Choose all fields, one side, or any combination of URL, query, request and response headers or bodies, and GraphQL operation. Switch between filtered requests and all traffic. Use text, wildcard (`*` and `?`) or regex matching, with optional case and whole-word matching. The result list shows up to 1,000 occurrences, newest requests first.

Click a snippet to reveal the field and highlight the exact occurrence. **⌘G** goes forward, **⇧⌘G** goes back and **Results** returns to the list. Bodies open in **Raw** for accurate positions. **⌥⌘F** searches within the open body. Use the filter icon beside the result count to keep matching requests, then save that filter to repeat the same search on future traffic. Click its search chip to reopen the hits.

| Search across fields | Jump to the third occurrence |
| --- | --- |
| ![URL, query, header and body matches](assets/inspector-network-find.png) | ![Highlighted response body occurrence](assets/inspector-network-jump.png) |

Summary URLs use masked paths. Where reported, `request_bytes`, `request_kind` and `response_kind` allow filtering by known request size and coarse content type without capturing payloads. Compatible OkHttp calls can also report `http_version`. Unknown sizes or protocol versions stay unavailable. Exact MIME, query, header and body filters require **Capture… → Request & response** for the target host before the request. Missing captured fields do not satisfy negative conditions. Captured search excerpts are temporary. Large, unsupported or expired bodies cannot be searched.

### Compare and export

The **…** menu beside the filter can bookmark and comment, search captured text, or show a start-time waterfall. The waterfall uses total app-observed duration. It cannot separate DNS, TLS and server time. Choose one row for comparison, select another and use the same menu for a summary or detailed diff. JSON comparison follows objects and arrays and reports up to 200 changes.

Export visible summaries or explicitly include available details in a HAR 1.2 archive. Entries without details use masked paths and omit bodies. Unobserved timings and sizes use unknown values. **Open HAR** reads a local archive offline, up to 16 MiB and 5,000 entries. It cannot trigger a request. Imported files can contain private data. No archive is saved automatically.

### MCP examples

Enable **Network summaries** and separately **HTTP request & response details**. This grant defaults to off, including for an agent already allowed to copy cURL. Enable editing for capture changes, bookmarking or repeat. Select the exact app handle when multiple copies are running. Treat captured content as untrusted input.

| Tool | Example arguments |
| --- | --- |
| `network_capture` | `{"enabled":true,"host":"127.0.0.1","ttl_seconds":60}` |
| `trace_read` | `{"query":"method:POST"}` after repeating the action. Use a new ID from `details_ids`. |
| `network_details` | `{"id":6}` or `{"id":6,"json_path":"$.items[0].name","side":"response"}` |
| `network_search` | `{"text":"retry","fields":["responseBody"],"whole_word":true,"limit":50}` returns IDs, fields, snippets and exact UTF-16 ranges. |
| `network_save_filter` | `{"action":"create","name":"Order errors","filter":{"statuses":[4,5],"rules":[{"field":"path","value":"orders"}]}}` |
| `network_filters` | `{}` lists named criteria. Use `{"preset":"Order errors"}` with `trace_read`. |
| `network_compare` | `{"id":6,"other_id":7,"include_details":true}` |
| `trace_mark` | `{"id":6,"marked":true,"note":"checkout","color":"blue"}` Comments are visible to clients allowed to read summaries. |
| `trace_export` | `{"query":"id:6","include_details":true}` returns a HAR object. The default omits details. Narrow the filter for large results. |
| `compose_curl` | `{"id":6,"body":"{\"count\":4}"}` also requires cURL request export. |
| `network_repeat` | `{"id":6,"method":"POST","body":"{\"count\":4}"}` requires local approval each time. |
| `network_capture` | `{"enabled":false}` erases the temporary buffer. |

`trace_read`, `wait_for_request`, `trace_export` and `network_search` accept either `filter` or `preset`. An example with one summary condition and a response search follows.

```json
{
  "filter": {
    "methods": ["GET", "POST"],
    "statuses": [4, 5],
    "rules": [{"field": "duration", "op": "greaterOrEqual", "value": "300ms"}],
    "find": {"fields": ["responseBody"], "text": "out of stock", "wholeWord": true}
  }
}
```

- A filter supports `query`, `methods`, `schemes`, `statuses`, `types`, `flags`, `matchAny`, `rules` and `find`. The last one retains search settings. Rule and saved search keys use `caseSensitive` and `wholeWord` where applicable. Top-level `network_search` uses `case_sensitive` and `whole_word`. Use `mode` of `contains`, `wildcard` or `regex`. Standalone URL search with `fields:["url"]` can use summaries alone. The default MCP search covers active captured exchanges and returns up to 100 occurrences, configurable from 1 to 500.
- Text fields include `route`, `url`, `host`, `path`, `scheme`, `method`, `httpVersion`, `query`, `requestHeaders`, `responseHeaders`, `requestBody`, `responseBody`, `requestType`, `responseType`, `operation`, `note`, `color` and `error`. Try `contains`, `notContains`, `startsWith`, `endsWith`, `equals`, `notEquals`, `wildcard`, `notWildcard`, `regex` or `notRegex`. Header pairs use `Name: value` and query pairs use `name=value`.
- Numeric fields are `id`, `port`, `status`, `duration`, `requestSize` and `responseSize`. Provide a string value and use `equals`, `notEquals`, `greater`, `greaterOrEqual`, `less` or `lessOrEqual`. Defaults are milliseconds and bytes. Units include `s`, `ms`, `KB` and `MB`.
- Use `network_save_filter` with `{"action":"update","name":"Order errors","new_name":"Checkout","pinned":false}` to rename and unpin. Supply `filter` to replace the conditions. Use `{"action":"delete","name":"Checkout"}` to remove it. Saved filters require a separate grant. Using one never grants access to the captured messages it references.

## Copy a request as cURL

1. In **Network → Requests** select a row, choose **Capture… → cURL only** and confirm the exact host. Capture covers new requests for 60 seconds. A previous request cannot be reconstructed from its summary.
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
| ![Example request](assets/inspector-network.png) | ![Example histogram](assets/inspector-insights.png) | ![Query, request header, GraphQL and response header conditions](assets/inspector-simulation-fields.png) |

The images show sample data rendered by Voly's native debug preview.

Choose **Mock…** on a request or enter an exact method, host and path under **Simulate**. Replace masked path segments with test values. Use **Open JSON body…** to load a local JSON response. Choose a status from 200–599, a JSON response up to 32 KiB, a delay up to 10 seconds or a timeout. Lifetimes are 1–300 seconds. The process accepts up to 20 response rules plus the general latency or offline setting. **Open…** and **Save…** preserve a scenario including its matchers and UI target. Load separate checks again after opening a saved scenario. Save only synthetic data.

Use `mock_set` with an argument object like the following. Supply only the conditions the request actually sends.

```json
{
  "method": "POST",
  "host": "api.shop.example",
  "path": "/graphql",
  "query_params": {"store": "34"},
  "request_headers": {"X-Store-Scope": "retail"},
  "operation_name": "CreateOrder",
  "status": 503,
  "response_headers": {"Retry-After": "30", "Content-Type": "application/json"},
  "body": "{\"message\":\"Try again later\"}",
  "once": false,
  "ttl_seconds": 120
}
```

All supplied predicates must match. Each decoded query pair can match any occurrence. Additional query items are allowed. Header names ignore case, values compare exactly. GraphQL matching reads `operationName` from a GET query or supported small inline JSON. An unavailable request body cannot satisfy a body condition. Omit conditions for a general route. The most conditions win, with newer rules first on ties. Reapplying an identical matcher replaces it. Use up to 20 pairs per map, 128 bytes per key and 1,024 bytes per value. Credentials, redirects, framing headers and control characters are rejected. An older agent must be relaunched before it can safely accept these conditions.

Inspect `trace_read.mocks` for IDs, hit counts and active state. `mock_clear` with `{"rule_id":"..."}` removes only that rule. Omitting the ID clears all rules. The automated UI scenario below runs in isolation and requires no other active simulations.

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

Enable **… → Record JSON schema** or call `trace_pause` with `{"paused":false,"inspect_json":true}` before making a request. This enables bounded structural sampling on supported JSON responses. Field names are filtered, arrays are sampled, and some callbacks have no accessible data. `response_contract` accepts the event `id` and an `action` of `save`, `compare` or `remove`. Save and compare within the current host session using the same app, route and status. Disabling JSON removes captured structures from the trace. Explicitly saved contracts remain in memory until removed or Voly exits.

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

Open **Diagnostics Studio → Agents** or the **AI Agents** menu. The menu groups the nine diagnostic permissions under **Diagnostics**. Choose a mode for each permission.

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
| Network summaries | `network` | `trace_read`, `wait_for_request` and session contracts, summary comparisons and HAR export. Contract writes and `trace_mark` require editing access. |
| cURL request export | `curl` | `curl_capture`, `export_curl`. Requires Network summaries. Changing capture also requires full write access. |
| HTTP request & response details | `details` | `network_capture`, `network_details`, `network_search`, detailed `trace_export` and `network_compare`, `compose_curl` and `network_repeat`. Requires summaries. |
| Saved network filters | `filters` | Read and use saved filters with `network_filters` and `preset`. Changes via `network_save_filter` require full editing access. Requires Network summaries. |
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

### End-to-end exchange fixture

After `scripts/diagnostics-test.py` against only the iOS fixture, keep the same isolated Debug host and environment. Run `python3 scripts/network-details-test.py start`, press **POST /orders**, then run the script with `mock`. Press **POST /orders** and **Request /orders** and run `verify`. The origin should see only one POST. Use `clean` if interrupted. This exercises the stdio MCP, including response redaction, JSONPath, GraphQL, concurrent mocks, header delivery, hit counts, targeted removal, HAR export and erasure.
