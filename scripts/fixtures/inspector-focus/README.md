# Inspector focus regression on macOS

This runs the real Voly panel and session against two debug copies of
[EarlyNetwork](../ios-network/README.md) with VolyAgent already running. Use
two dedicated simulators. Leave the fixture in front on both, keep the local
fixture server running, and quit any test Voly host connected to them before
starting the harness. Each agent accepts only one connection at a time.

The harness does not launch mobile apps, inject a runtime, register global
shortcuts, start Bonjour browsing, or run an MCP server. It discovers the
two fixture processes through their simulator port files. Test integration
preferences are process-local and bridge state uses a fresh temporary folder.

Run from the repository root on a logged-in Mac with Xcode selected.

```sh
scripts/fixtures/inspector-focus/run.sh --build-only
export VOLY_SCRIPTED_SIMULATORS="<UDID-A>,<UDID-B>"
export VOLY_SCRIPTED_APPS=local.voly.EarlyNetwork
scripts/fixtures/inspector-focus/run.sh --no-build
```

The harness preselects B before showing the panel. The automatic run then supplies focus in A → B → A order. It selects
the fixture button, requests a live measurement from the agent, and checks
that selection and measurement state reset on switches and closes. It sends
⌘E to the panel using AppKit's key equivalent path, exercises five rapid
show/hide cycles, reopens on B, clicks the window close button, and hides
again with picking already off. It also checks manual app selection, ambiguous
focus and the case where both agents are picking while the host believes
picking has stopped. Each inactive agent must reject a previously successful
live hover probe. A failed check exits nonzero.

For manual checks, add `--interactive` after `--no-build`. Enter one command
per line. `a` and `b` change the supplied focus, `select` chooses the request
button, `toggle` hides with ⌘E or reopens, `pickoff` leaves picking, `close`
uses the close button, and `status` reports the current state. Use `quit`
or EOF to disconnect. Add `--real-windows` in interactive mode to follow the
actual Device Hub or Simulator windows instead of supplying focus.

To check input delivery, tap **Request /orders** on each simulator before
and after hiding the panel. Picking should intercept it only on the focused
phone while picking is active. With the panel hidden, each tap should append
an order result in the app. This manual check covers touch delivery and
requires the loopback fixture server. The automatic checks cover AppKit
and agent state without synthesizing device taps or global key events.
