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
