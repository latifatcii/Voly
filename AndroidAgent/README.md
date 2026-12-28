# Voly's Android agent

What Voly loads into a running Android app to inspect it. The counterpart
of `Packages/VolyCore/Sources/VolyAgent` (the iOS agent), speaking the same
wire protocol, so the Mac side talks to both the same way.

```
src/main/java/dev/voly/agent/   the agent (Java, platform APIs only, no dependencies)
src/main/cpp/                   the JVMTI library that loads it
build.sh                        builds both into ../Voly/AndroidAgentPayload
```

## How it gets into an app

```
adb push            voly-agent.dex, libvolyagent-<abi>.so → /data/local/tmp/voly-<version>/
run-as <package>    copies them into the app's code_cache/      (debuggable apps only)
cmd activity attach-agent <pid> …/libvolyagent-<abi>.so=dex=…,socket=…,token=…,info=…
adb forward         tcp:<port on the Mac> → localabstract:<socket>
```

`attach-agent` is the mechanism Android Studio's Layout Inspector uses. The
library is loaded into the running process — the app is not restarted and a
debugger stays attached — and calls `Bootstrap.start`, which opens a
WebSocket server on an abstract Unix socket. Every command is refused until
a handshake carries the token Voly generated for that attach.

Requirements this puts on the app: Android 8 (API 26) or later, and a
debuggable build. Nothing is added to the app's view hierarchy: the
highlight is drawn through each window's `ViewOverlay`, and pick mode wraps
each window's `Window.Callback` while it is on.

One thing does change in the process: the agent reads a few platform
internals (the list of windows and activities, a drawable's stroke), so the
loader lifts the hidden-API filter for that process when it attaches. An
app that itself reflects on hidden APIs can therefore behave differently
with the agent loaded than without. It lasts until the app exits.

## Network capture on a debug emulator

For an opted-in emulator the host adds `network=1`. A normal attach records
subsequent calls. Launch capture explicitly restarts the selected debug app
with Android's `--attach-agent-bind` and `launch=1`. The loader registers its
observer synchronously before the UI session starts. It shares the same
history across Android 16's two launch loader namespaces and later reconnects.

- A JVMTI breakpoint on the unmodified OkHttp `RealInterceptorChain.proceed`
  attaches an application interceptor to each supported call. This requires
  the expected class and field names and a mutable per-call list. The fixture
  exercises OkHttp 4.12. Each event represents one application call, including
  any redirects and retries. The trace includes the HTTP scheme, host and
  effective port. Timing starts at interception and ends at response headers.
  Byte counts use the reported content length, with zero for unknown length.
- Platform `HttpURLConnection` observation relies on matching response cache
  callbacks. The agent leaves existing caches alone. Cache bypasses and
  failures can be absent. Only OkHttp supports mocks, offline mode, delay and
  optional JSON structure from small, already buffered responses.
- WebView, Cronet, native sockets, other processes and calls before late
  attachment are outside this capture. No certificates or proxy changes
  are required.

The authenticated `debugAction` command reads at most 200 events from a
512-event ring. A missing cursor selects the latest page. `after` reads
forward and `dropped` counts evictions. Clearing the trace invalidates
in-flight records. Traces omit queries, headers and body values. Hosts,
route labels and optional JSON keys may still carry identifying information.
Rules default to one use and expire after 60 seconds. The maximum lifetime is
300 seconds, the maximum delay is 10 seconds and test JSON is limited to
32 KiB. Up to 20 concurrent rules match method, exact host and path. Optional
conditions include decoded query pairs, request headers and a GraphQL
`operation_name`. Repeated query names match any exact value. Request headers
use the first value, ignoring case only in the field name. The GraphQL name
comes from `operationName` in the GET query or in a built-in UTF-8 JSON body
up to 16 KiB for other methods. All conditions must match. The most conditions
win, then the newest rule. Setting the same route and conditions replaces it.
Use `mock_clear` with `rule_id` to remove one or omit it to remove all.
Each of `query_params`, `request_headers` and `response_headers` can contain
up to 20 entries per rule. The agent rejects credential-bearing fields and
reserved headers.
`telemetry` samples process CPU, PSS and Choreographer timing on demand for
five seconds after each request.

The host's `network_capture` enables `curl_capture` with `include_response`
on the agent for one exact host, 1–300 seconds and up to 20 OkHttp calls.
`network_details` reads one exchange by ID. The trace contains only IDs and
summary fields. Capture accepts UTF-8 JSON, forms and plain text, with 16 KiB
for request bodies, 256 KiB for responses and 16 KiB for headers on each side.
Known credential fields are filtered, but arbitrary application data can
still be sensitive. Disable, pause, clear or start another capture to discard
all details, including unfinished samples.

For streamed OkHttp responses Voly copies only the bytes read by the app.
While `pending` is true, read the same ID again after the app consumes the
response. Partial, oversized, unsupported and cross-host redirected response
bodies are omitted. Voly never asks the app to write a request body again.
Custom, streaming and one-shot request bodies are omitted.

`scripts/android-agent-test.sh` runs JVM tests on the Compose version matrix
and exercises independent OkHttp chains and a local loopback server.
`scripts/android-network-test.sh --build-only` compiles the loopback app and
host XCTest without a device. To exercise the entire launch path on a clean
disposable emulator, set `VOLY_ANDROID_NETWORK_TEST=1` and pass an emulator
serial to that script. It installs and removes only `dev.voly.netfixture`
and refuses to replace an existing copy.

## Building

```sh
ANDROID_HOME=~/Library/Android/sdk AndroidAgent/build.sh
```

Needs a JDK (the one inside Android Studio is used when there is no other)
and, from the Android SDK, a platform, build-tools and the NDK
(`sdkmanager "platforms;android-35" "build-tools;35.0.0" "ndk;27.2.12479018"`).
The NDK only builds the small loader in `src/main/cpp`: after a change to the
Java alone, `AndroidAgent/build.sh --java-only` rebuilds the agent and keeps
the loaders that are checked in.
The output in `Voly/AndroidAgentPayload` is checked in, so building Voly.app
itself needs none of this; rebuild and commit it after changing the agent.
`voly-agent.version` is a hash of the built files and names the copy on a
device, so a new build is picked up without cleaning anything.

## How Android maps onto the protocol

| Host concept | On Android |
| --- | --- |
| Points | dp, measured from the display's top-left corner (every window shares it) |
| Accessibility identifier | the entry name of the view's `android:id` |
| View controller | the activity a window belongs to, the fragment a view is the root of |
| `view` / `layer` properties | alpha, visibility, background and tint colors; corner radius, border, elevation |
| Custom properties | text, text size and color, padding, margins, `layout_width`/`height`, weight, bias, …, plus getter/setter pairs of the app's own view classes |
| Constraints | fixed sizes, non-zero margins and every ConstraintLayout connection, with the margin as the constant |
| A view (`ViewNode`) | a view, or a node of Jetpack Compose content inside an `AndroidComposeView` |
| SwiftUI accessibility elements | Jetpack Compose semantics nodes: text, role, state, test tag, bounds |
| UserDefaults | SharedPreferences; a suite is a preferences file |
| Language override | per-app language (`LocaleManager`) on Android 13+, a configuration override before |
| Dismiss / pop / pop to root | close a dialog, sheet or popup / Back / empty the back stacks |
| Source lookup | class names and the view's id, resolved on the Mac by searching the project |

## Jetpack Compose

A Compose screen is one view. Its content is layout nodes, which
`ViewGroup.getChildAt` never returns, so the view tree would end at
`AndroidComposeView`. `ComposeTree` reads them and the rest of the agent
treats them like views: `Snapshots` adds them to the tree, `Ui.hitTest`
finds the node under a point, and everything that only needs to know where
a thing is (`Overlay`, `Screenshots`, measuring) takes a `Target`, which is
a view or a node.

Compose is part of the app, so all of it is reflection, and nearly all of
it on public API: a node is a `LayoutInfo`, with its coordinates, modifiers
and semantics. The exception is a node's children (`LayoutNode.zSortedChildren`,
or the `internal` `children`, whose compiled name changed from
`getChildren$ui_release` to `getChildren$ui` in Compose 1.10). When neither
is there, the tree is built from the semantics tree instead: fewer nodes,
the same frames, the same ids.

| | |
| --- | --- |
| Identity | `ComposeNode`: the host view and Compose's own id for the node (`semanticsId`). Stable from one snapshot to the next. |
| Name | The semantics role, `Text` for text, else the class of the measure policy: `RowMeasurePolicy` is a `Row`. Not the composable function: that is not in the node. |
| Frame | The box of the outermost modifier that paints or takes taps (background, border, clip, clickable), else the node's content box. Padding outside that is spacing; padding inside it is part of the node. Unclipped. |
| Properties | Semantics, text style (from the text modifier's `TextStyle`), and each modifier with what it tells Compose's own inspector, or else its fields. Read-only. |

`scripts/android-agent-test.sh` runs `tests/` — the agent against a real
Compose on the JVM (Robolectric), for whichever releases of Compose it is
given. CI runs it for four of them. Run it with a new release before
relying on that release.
