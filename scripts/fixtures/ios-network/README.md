# Early request regression check

This standalone UIKit app links only Apple frameworks. It exercises the injected agent without a target SDK, source change, proxy or remote endpoint. The sample server binds to IPv4 loopback only.

1. From this directory on a Mac with Xcode, run `./build.sh`. It prints the path of a freshly signed simulator app in a temporary directory.
2. Run `python3 server.py` and leave it running. If port 53173 is busy, set `VOLY_TEST_PORT` to the same free port before both building and running the server.
3. Install the app on a booted simulator. Enable Voly simulator integration for `local.voly.EarlyNetwork`, then open **Early Network**. If it was already running, relaunch it.
4. Wait for the “ready” line. Compare Voly's network list or MCP `trace_read` with the server log. Expect exactly five HTTP 200 tasks in a fresh launch. Check paths independently of completion order. The query string, request headers, bodies and response values should be absent from the trace.

| Path | Request origin |
| --- | --- |
| `/early` | Shared session before `UIApplicationMain` |
| `/launch` | Default session in the launch delegate |
| `/temporary` | Ephemeral session in the launch delegate |
| `/async` | Swift concurrency on the shared session |
| `/ready` | Callback one second after launch |

For a simulation check, install a one-shot rule for `GET 127.0.0.1 /orders` with status 502 and 150 ms of delay. Tap **Request /orders** twice. Expect one delayed synthetic 502 and one real 200, with exactly one new entry in the server log. The button and response label have accessibility identifiers `request-orders` and `network-log`.

For an export check, select the host, choose **Capture cURL…**, then tap **POST /orders**. Check that **Copy cURL** contains the demo query, X-Demo header, count and the quoted surname. The fake authorization value and JSON token must be absent. Verify one 201 row and one POST in the server log. Add a one-shot 503 for the same POST and repeat. Only one mock row should appear, and the server count should stay unchanged. Select **Stop & erase** and confirm the earlier command is unavailable.

For schema checks, enable JSON key inspection before the request. A real callback response should show `{"test":"string"}`. Turning inspection off clears retained key names. For an opt-out check, launch with `VOLY_DISABLE_NETWORK=1` and confirm hierarchy inspection still works while network commands report the disabled feature.

Clear test rules and throttling, restore the previous simulator integration setting, then stop the server with Control-C.

## Large exchange regression

Set `VOLY_TEST_BULK=1` when building this fixture. Both the loopback server and the build read `VOLY_TEST_PORT`. The **Request /orders** button will then send five concurrent requests using URLSession. Each response has a known byte length and ends with a Turkish sentinel. The body sizes, query counts and header counts are generated locally.

Use the isolated Debug host setup in [DIAGNOSTICS.md](../../../DIAGNOSTICS.md), with this fixture as the only allowed app. Run the startup smoke check first. From the repository root run `python3 scripts/network-bulk-test.py` with each argument below in order.

1. `begin` clears previous fixture rules and enables explicit detail capture. Press **Request /orders** and wait for all five rows.
2. `inspect` verifies the complete filtered bodies, pages, JSONPath, search, cURL and HAR in memory. It pins one event and installs three rules. Press the same button again.
3. `mocked` checks the conditional rule, fallback, second endpoint, status-only hit, custom headers, comparison and single-rule removal. It installs the 5 MiB edited mock. Press the button once more.
4. `finish` checks that the original endpoint is real again, the large mock has the edited last field and old detail IDs are invalid after erasure. It also checks that rule 21 is rejected without changing the first 20. Use `clean` to clean the fixture after an interrupted run.

Build without `VOLY_TEST_BULK` for the independent `scripts/network-details-test.py` flow.
