# Voly

A live UI inspector for the iOS Simulator and the Android Emulator. Voly is a macOS menu-bar app that docks next to the Simulator and lets you inspect and edit the app that is running in it — without adding anything to the app, and without disturbing your Xcode debug session. Debug builds running in an Android emulator are inspected the same way, in the same window ([Android](#android-emulators)).

| View tree | Layout |
| --- | --- |
| ![The inspector's view tree with a selected label](assets/inspector-tree.png) | ![Frame, bounds and constraints of the selected view](assets/inspector-layout.png) |

- Inspect [HTTP requests and startup traffic](DIAGNOSTICS.md), simulate failures and verify the resulting UI
- Scan for layout issues, try a fix and [save a regression check](AUDITS.md) for the inspector, MCP or CI
- Review and undo live edits made by you or an agent, then apply supported source changes after reviewing the diff
- Compare layouts, record motion, test translations and export measurable screenshots from **Inspection Lab**
- Inspect the full view hierarchy and pick views by clicking them in the simulator
- Edit `UIView` / `CALayer` properties and Auto Layout constraints live
- Measure the distance between two views
- Jump to the exact source file and line in Xcode
- Switch the app's language live, with independent layout direction
- Capture the simulator screen, the app's content, or a single view
- Dismiss / pop / pop to root from the inspector
- Inspect and edit `UserDefaults`, and fire deep links
- Let an AI coding agent see all of the above through a built-in [MCP server](#ai-agents-mcp)
- The same for Android apps: views, layout params, SharedPreferences, languages, and Jetpack Compose content

## Install

1. Download `Voly-<version>.dmg` from [Releases](https://github.com/latifatcii/Voly/releases).
2. Open it and drag **Voly** into **Applications**.
3. Open Voly. The 2.3.0 disk image and app have Developer ID signatures. This release has no Apple notarization ticket. If macOS blocks the first launch, review the download and allow Voly in **System Settings → Privacy & Security**.

Requirements: macOS 14 or later, and Xcode with at least one iOS Simulator runtime. Runtime integration is verified on Xcode 26.2 with the iOS 18.3 and 26.2 simulator runtimes and on Xcode 27.2 with the iOS 27.2 runtime; on a runtime it can't work with, Voly says so instead of guessing. Simulators are shown by Simulator.app through Xcode 26 and by Device Hub from Xcode 27; Voly works next to either.

### Updates

Voly asks GitHub once a day whether a newer release is out. **Check for Updates…** in the menu asks now, and **Check for Updates Automatically** turns the daily check off. A check sends nothing but the request for this repository's latest release.

When there is a newer release Voly shows its notes and, if you agree, downloads the disk image, checks it against the size and checksum GitHub lists for it, puts the new app in place of the installed one and reopens it. Nothing is installed without asking, and a failed update leaves the installed copy as it was.

- Starting with 2.0.0, a Developer ID build verifies the expected app identifier and developer team on every architecture before installing an update. Older ad hoc copies only check the download and signature integrity.
- Voly asks for Accessibility when you request live hover measurements on iOS. You can run MCP and scan an app without granting it.
- A copy that cannot replace itself (run from the disk image, or in a folder you cannot write to) sends you to the release page instead.

For Android: `adb` (the Android SDK's platform-tools, as installed by Android Studio) and an emulator running Android 8 (API 26) or later. Nothing else to set up, and nothing changes for you if you don't use Android — see [Android emulators](#android-emulators).

## Using it

1. Launch Voly. It lives in the menu bar. Each booted simulator gets runtime integration within a few seconds.
2. Run your app as usual — Xcode ⌘R, the home screen, or `simctl launch`. It comes up inspectable, with the debugger still attached.
3. Press **⌘E** while the Simulator or Device Hub is frontmost (or **⌃⌥⌘V** from anywhere) to show Voly. It docks next to the simulator window you last focused and opens in pick mode. Click a view on that device to select it. Press Esc to hand taps back to the app. Hiding Voly with ⌘E or the close button clears picking, highlights and measurement guides across all connected apps.

Apps that were already running before Voly started are listed as not instrumented; they become inspectable the next time they launch. Voly never restarts an app by itself — the **Relaunch…** button next to such an app does it after asking.

| Shortcut | Action |
| --- | --- |
| ⌘E (Simulator or Device Hub frontmost) | Show / hide Voly |
| ⌃⌥⌘V | Show / hide Voly from anywhere |
| ⌃⌥⌘M | Pick mode on / off |
| ⌃⌥⌘J | Jump to Source for the selected view |
| Esc | Leave pick mode |

With multiple iPhones open, bring a Simulator or Device Hub window to the front to switch devices. A manual choice in **Simulators** stays selected until the focused device changes. Voly uses the front window’s title or existing Accessibility access to identify it. If the title is unavailable or ambiguous, choose the app in **Simulators**. Click selection still works without Accessibility. Live hover measurement needs Accessibility and a matching window.

### Choosing simulators and apps

Integration applies to every booted simulator by default. Switch a simulator off in the Simulators tab or under menu bar → **Runtime Integration**, or uncheck **All simulators** to pick them by hand. Right-click an app in the list to exclude it, or to instrument only selected apps. Apple's own apps are left alone.

An app launched with `VOLY_DISABLE=1` in its environment is never instrumented.

## Find a problem and keep it fixed

Open **Simulators → Try a sample** to work through a truncated title and an undersized button without a device. All changes in this demo stay in memory. The same sample is available with `audit_screen` and `{"demo":true}` or with the CLI bundled in the disk image.

```sh
/Applications/Voly.app/Contents/MacOS/volyctl check --demo --format json
```

1. Open **View Tree → Scan issues** on a live screen. Search visible text or select a finding. Review automatic warnings and ignore intentional exceptions by identifier.
2. Inspect **Properties → Diagnose tap** for hit-test candidates. UIKit probes the center and four corners without sending an action. SwiftUI uses its host. Android estimates likely blockers from geometry and properties. Gesture completion still needs manual verification.
3. Edit a property or a constraint. **Live edits** in Layout and Properties lets you review measured changes and undo or redo supported edits while the process is alive. Voly verifies the current value before replay and excludes text input from history.
4. Choose **Review** to copy a fix summary or review a source diff. Voly can replace some unambiguous Swift property and named constraint literals and Android XML dimensions. When several files match the identifier and current value, choose a file in Voly and review the exact diff. Computed values and duplicate assignments still need a manual edit. Every write needs an explicit local confirmation. Save pending editor changes first. Live undo applies to the running app only.
5. Use **Checks → Save check for selection** on a uniquely named view. Rebuild and verify the check, export it to your project and run it in CI. See [checks, tokens, JSON and JUnit](AUDITS.md) for examples and failure semantics.

### Inspection Lab

Open the flask tab to take a baseline and compare it after an edit, relaunch or device switch. Voly retains up to 16 baselines in memory. Across processes, unique identifiers pair the views. Review unmatched counts and partial results before drawing conclusions.

| Layout and tools | Inspection Lab |
| --- | --- |
| ![Property editor and tap diagnosis](assets/inspector-properties.png) | ![Inspection Lab with timeline, language checks and screenshot options](assets/inspector-lab.png) |

- **Wait for view** requires two stable readings. For a selected view, **Explain layout** gathers available sizing inputs and **Record 5 seconds** samples the frame and parent. UIKit also reports presentation frames during animations. Fast changes can occur between samples.
- **Language checks** tests up to 24 language and device pairs. Select additional running processes explicitly. Voly tries to restore the previous language and direction, including after a failed scan. A disconnected app may require manual restoration. Activity recreation can change navigation. Review partial results and unmasked thumbnails locally.
- **Measurable screenshot** exports a standalone HTML file with baked-in masks and view geometry. Select two views offline to see sizes, gaps and edge offsets. Detected text is masked by default. Add IDs for other sensitive regions and review the pixels before sharing. Images, custom drawing and text outside reported frames can remain visible.
- **User Defaults** has a searchable key list and explicit value types. The default string type keeps leading zeroes. Android may enforce an existing preference’s stored type.

### Network and Diagnostics Studio

Open **Network** or use **⌘K** to find a panel. For launch traffic, select the running debug app and choose **Capture launch**. This restarts the app. Voly loads its own agent on the simulator or emulator without adding dependencies to the target project. On Android, ordinary late attachment can only show calls made after attachment. On iOS, the network observer starts before the UIKit inspector.

Select **Capture… → Request & response**, choose an explicit allowlist and repeat the interaction. Enhanced iOS capture supports up to eight hosts, 200 exchanges and 5 MiB per body with an adjustable memory budget. Pin an exchange while inspecting it, edit a captured JSON response in **Mock…** and disable or remove the rule to return to real traffic. Inspect query parameters, headers and supported bodies, compare exchanges or open an editable draft. **Repeat…** asks for local confirmation before sending a real request from the Mac. The **…** menu beside the filter offers search, bookmarks, a waterfall and HAR import and export. **Simulate** supports up to 20 rules per process, including query, header and GraphQL conditions.

**Find the right call.** Press **⌘F** for a route filter, or combine method, status, content type and conditions in **Advanced filters**. Save a named filter with the bookmark button and pin it to reuse it across launches. **⇧⌘F** searches across requests and responses. Click a highlighted snippet to open the field, then press **⌘G** or **⇧⌘G** to move between matches. Use the filter icon in Find to keep matching requests and save the search criteria.

| Requests | Latency and repeated routes | Simulated responses |
| --- | --- | --- |
| ![HTTP request, response body and schema](assets/inspector-network.png) | ![Duration distribution](assets/inspector-insights.png) | ![Exact response rule and UI scenario](assets/inspector-simulation.png) |

These previews use example data. See [the diagnostics guide](DIAGNOSTICS.md) for supported transports, capture limits, JSON keys, optional agent access, and the independent regression fixtures. [Inspection Lab and device controls](AUDITS.md) cover UI variants, saved checks, GPX and recording.

## Android emulators

Run a **debug build** of your app in an Android emulator — from Android Studio, Gradle or `adb` — and it shows up in Voly's **Simulators** tab under **Android** within a few seconds. Select it, or click one of its views in pick mode, and everything above works on it: the view tree, properties, live edits, measuring, screenshots, language switching, navigation, preferences, deep links, Jump to Source and the MCP tools.

Unlike on iOS, an app that was already running is inspectable too: Voly attaches its agent to the running process, so nothing is relaunched and a debugger stays attached. Android Studio's Layout Inspector uses the same mechanism.

What Android things are called in Voly:

| In Voly | On Android |
| --- | --- |
| Frames in points | dp, from the display's top-left corner |
| Accessibility identifier | the view's `android:id` |
| View controller | the activity or fragment a view belongs to |
| Constraints (Layout tab) | fixed `layout_width` / `layout_height`, margins, and every ConstraintLayout connection — the constant is editable |
| Custom properties | text, text size and color, padding, margins, weight, bias…, and the properties of your own view classes |
| UserDefaults | SharedPreferences (one "suite" per preferences file) |
| Language | the app's per-app language on Android 13+; activities are recreated in it |
| Dismiss / Pop / Pop to Root | close a dialog, bottom sheet or popup / Back / empty the back stack |
| A view in the tree | also a node of Jetpack Compose content: a `Text`, a `Row`, a `Button` |
| SwiftUI accessibility elements | Jetpack Compose semantics: text, role, state, test tag, bounds |
| Jump to Source | your Kotlin or Java class, or the layout XML that declares the view's id, opened in Android Studio |

Measuring works as on iOS: with a view selected in pick mode, hover another one in the emulator, or another row in Voly's tree, and the distance is drawn live. Dragging from the selected view in the emulator does the same. Hovering needs no Accessibility permission here; it works when the emulator window shows just the display under its title bar, not when it draws a device frame around it.

**Jetpack Compose.** A Compose screen is a single Android view, and what it shows are not views. Voly's tree goes on into it all the same: under the `AndroidComposeView` are the nodes Compose lays out — `Column`, `Row`, `Box`, `Spacer`, `Text`, `Image`, `Button`, `LazyColumn` — each with its text and test tag next to it. They are picked with a click, highlighted, measured against each other or against views, and captured, like views. A node's frame is the box you see it in: for `padding(8.dp).background(white).padding(12.dp)` that is where the white is, so measuring a card against its neighbour gives the 8 and measuring a text against its card gives the 12. The Properties tab shows what the node says (text, role, state, test tag), how its text is styled (size, weight, family, color) and its modifiers in the order they apply, with their arguments. All of it is read-only: see [Limitations](#limitations).

Emulators are inspected as soon as they run. A phone or tablet that adb can reach is listed but left alone, with nothing copied to it and nothing attached, until you switch it on with its toggle in the Simulators tab. The same toggle switches an emulator off; exclude an app from its context menu. Voly finds `adb` in the usual places (`~/Library/Android/sdk`, `ANDROID_HOME`, Homebrew); point it elsewhere with:

```sh
defaults write com.latifatci.Voly voly.android.adbPath /path/to/adb
```

Voly only uses `adb` while an adb server is already running (Android Studio and the emulator start one), so it never starts a daemon on a Mac that isn't used for Android. It uses the same `adb` executable that server was started from, so it can't trigger the "server version doesn't match this client" restart that would disconnect Android Studio.

To try it, [`SampleAppAndroid`](SampleAppAndroid) is a small app with views, Compose, dialogs, translations and deliberately broken layouts: `cd SampleAppAndroid && ./gradlew :app:installDebug`.

## AI agents (MCP)

Voly is also an MCP server. A coding agent — Claude Code, Cursor, Codex, or anything else that speaks the Model Context Protocol — can read the running app the way you do in the inspector, instead of guessing from a screenshot: every view with its class, exact frame, text, font, colors, constraints, owning view controller and source file. The same tools work on Android apps; the server tells the agent what differs (dp, `android:id`, Compose, SharedPreferences).

Set it up once. Menu bar → **AI Agents** copies the command for your agent with the right path filled in; for an app in `/Applications` it is:

```sh
claude mcp add --scope user voly -- /Applications/Voly.app/Contents/MacOS/Voly --mcp
```

```sh
codex mcp add voly -- /Applications/Voly.app/Contents/MacOS/Voly --mcp
```

For other clients, **Copy Configuration for Other Agents** gives the usual `mcpServers` entry (`"command": "/Applications/Voly.app/Contents/MacOS/Voly", "args": ["--mcp"]`).

Then just ask — “the subtitle on this screen is cut off, find out why and fix it”, “make this screen match the design”, “which view controller draws this banner?”. What the agent reads looks like this:

```
SampleApp (com.example.SampleApp) in iPhone 16 Pro
Screen 393×852 pt @3x, portrait, light mode, text size L. Top view controller: LocalizationDemoVC.

UINavigationTransitionView #9 › UIViewControllerWrapperView #10 › UIView #11 0,0 393×852 bg=#FFFFFF vc=LocalizationDemoVC
  UIStackView #12 16,117.7 361×338.3 stack(vertical spacing=14 alignment=leading distribution=fill)
    UILabel #13 16,117.7 158.7×26.3 "Welcome to Voly" font=System Regular 22 color=#000000 id=loc.greeting
    UILabel #14 16,158 278.7×20.3 "Switch languages from the…" font=System Regular 17 color=#3C3C43@60% ⚠ text truncated
    UIButton #20 16,388.3 122.3×34.3 "Show Details" font=System Regular 17 color=#FFFFFF bg=#007AFF radius=6
    _UIHostingView<Row> #21 16,436.7 131.3×19.3
      ~ #22 "Hello from SwiftUI" staticText 16,436.7 131.3×19.3
```

| Tool | What it does |
| --- | --- |
| `get_screen` | The whole view tree as text, as above, with ⚠ on truncated text, ambiguous layout, zero-size and off-screen views |
| `get_view` | One view in full: layout inputs (intrinsic size, hugging, compression resistance), its constraints as phrases, all properties, subviews, source file and line |
| `find_views` | Search by text, class, accessibility identifier, or the point a view is at |
| `get_selection` / `select_view` | Read the view you picked in Voly; highlight a view for you in the simulator |
| `screenshot` | The app, one view, or the whole simulator display — with the points-to-pixels factor |
| `list_apps`, `get_app_state`, `get_user_defaults` | Simulators and apps, navigation stack, languages, defaults |
| `set_property`, `set_constraint` | Try a fix in the running app before touching source |
| `navigate`, `set_language`, `open_url`, `set_user_default`, `relaunch_app` | Move the app into the state to look at |
| `audit_screen`, `make_check`, `verify_fix` | Find issues, capture a reusable check and rerun it by stable identifier |
| `snapshot_screen`, `diff_screen`, `wait_for_view` | Compare screens and wait for stable layout |
| `explain_layout`, `record_layout`, `diagnose_tap` | Inspect sizing, movement and touch routing |
| `smart_screenshot` | Save `structuredContent.html` as a local HTML file |
| `test_localizations` | Audit selected languages and optionally test other devices using exact handles in `additional_apps` |
| `get_edit_history`, `undo_changes`, `redo_changes` | Review reversible edits and replay by `edit_id` |
| `prepare_source_change`, `apply_source_change` | Produce a fix summary and request a local approval for a supported source change |
| `diagnostics_status` | Check current permissions, their duration and recent tool calls |
| `run_ui_matrix`, `device_control` | Check up to 24 conditions and manage supported simulator settings |
| `capture_launch`, `trace_read`, `wait_for_request`, `trace_pause`, `trace_clear` | Inspect app HTTP activity and control capture |
| `curl_capture`, `export_curl` | [Copy a request as cURL](DIAGNOSTICS.md#copy-a-request-as-curl) with short-lived, host-specific capture |
| `network_filters`, `network_save_filter` | List and use saved filters, create, update, pin, rename or delete with a separate permission |
| `network_capture`, `network_pin`, `network_details`, `network_search` | Inspect filtered headers, query items and bodies, project JSON values or search the active host capture |
| `network_compare`, `trace_mark`, `trace_export` | Compare two exchanges, bookmark a request, export filtered HAR 1.2 |
| `compose_curl`, `network_repeat` | Edit a same-origin request, copy it or send it from the Mac with explicit approval |
| `mock_set`, `mock_clear`, `throttle`, `run_scenario` | Simulate a response, latency or offline behavior and verify the UI |
| `response_contract`, `performance_sample`, `app_console` | Check a JSON structure, inspect the process and filter its recent logs |
| `design_diff`, `create_issue_report` | Compare reference pixels and generate masked HTML |
| `saved_links`, `save_link` | Manage session favorites for the selected app |

All 64 tools are listed through MCP. Reports retain readable text and expose structured results in `structuredContent`. For ambiguous app names, bundle IDs and process IDs, pass the exact `handle` from `list_apps` as `app`. Use `set_user_default` with an explicit `null` to delete a key. Omitting the value is an error.


- **Local only.** The agent starts `Voly --mcp`, which talks to the running Voly over a socket in `~/Library/Developer/Voly/` that only your user can open. Nothing listens on the network.
- **Access controls.** Open **Diagnostics Studio → Agents** or the **AI Agents** menu to choose **Always Allow**, **Allow Until Quit** or **Never Allow** for each [MCP permission](DIAGNOSTICS.md#agent-permissions). **Always Allow** survives restarts and updates. Voly preserves your existing saved choices when you upgrade. New installations allow inspection only.
- **Editing.** You can grant edits for the current app process only. Relaunch, multi-device writes and source approval requests require **Allow Agents to Change the App**. Writing a source file still requires your approval in Voly.
- **Direct CLI clients.** `mcp-direct` connects to the agents independently with write access. Use isolated devices. The app’s permission switches only govern its own socket. Direct clients cannot approve source patches.
- **Voly starts when it is needed.** Having the server configured doesn't launch anything; the first tool call starts Voly if it isn't running. Apps launched after that are inspectable.
- **Missing tools after an update?** In **Diagnostics Studio → Agents**, choose **Check tool list**. Point TYCode or your other client at the executable shown under **JSON**, with the argument `--mcp`, then reconnect that server. The relay refreshes schemas from the running app whenever the client lists tools. With Voly closed it uses the built-in definitions.
- **After updating Voly, relaunch apps that were already running.** A running app keeps the agent it was launched with. `list_apps` marks such apps, and they need one more launch (Run from Xcode is enough) before their screen can be read.
- **User data.** Voly withholds secure text fields from text reports. Ordinary on-screen text, screenshots, optional translation previews, source paths and explicit preference values can contain sensitive information.
- **SwiftUI** content is reported through its accessibility elements: text, role and frame, but not font or color. To read it, Voly switches on application accessibility in that simulator the first time an agent asks — the same switch Xcode's Accessibility Inspector uses.
- **Jetpack Compose** content is reported through its semantics tree in the same way, without changing any setting. Each node comes with its id, so an agent can ask about it with `get_view`, select it, take its screenshot, or list the layout nodes inside it with `get_screen`. A Compose node you select in Voly is read by `get_selection` like a view, with its text style and modifiers.

## How it works

```
Voly.app ──simctl spawn <udid> launchctl debug … ─▶ simulator's runningboardd
                                                     └─ VolyLaunchBridge.dylib
Xcode / SpringBoard / simctl ── launch request ─────▶ bridge appends VolyAgent.dylib
                                                       to DYLD_INSERT_LIBRARIES
app starts with the agent ◀── loopback WebSocket + token ──▶ Voly.app
```

- A small bridge is loaded into the simulator's `runningboardd`, the process every app launch passes through. For eligible apps it appends Voly's agent to the launch's `DYLD_INSERT_LIBRARIES`, keeping whatever was already there — including the libraries Xcode inserts for debugging.
- The agent listens on `127.0.0.1` only and requires a per-process token before accepting any command.
- Jump to Source resolves addresses through LLDB's line tables on the binary on disk. It never attaches to your app.

On Android, Voly can attach to a running debug app. Capture launch uses Android’s startup agent option on emulators and checks that the new process has connected.

```
Voly.app ── adb push / run-as ──▶ agent files in the app's own code cache
         ── adb shell cmd activity attach-agent <pid> ──▶ ART loads the agent into the running app
app with the agent ◀── WebSocket + token, over adb forward to a Unix socket ──▶ Voly.app
```

- The agent is Java plus a small JVMTI library that loads it ([`AndroidAgent`](AndroidAgent)). It speaks the same protocol as the iOS agent, so the inspector and the MCP tools don't care which one answers.
- It listens on an abstract Unix socket that only `adb forward` is pointed at, and like the iOS agent refuses every command until a handshake carries the token Voly chose for that attach.
- It adds nothing to the app's view hierarchy: the highlight is drawn through `ViewOverlay`, and pick mode wraps each window's callback only while it is on.

What Voly changes, and how it is undone:

| Change | Removed by |
| --- | --- |
| A one-shot `launchctl debug` environment for the simulator's `runningboardd` | automatically; it is consumed by the restart Voly triggers |
| The bridge loaded in that `runningboardd` | switching the simulator off, quitting Voly, or shutting the simulator down |
| `~/Library/Developer/Voly/` (config, status, copies of the two dylibs) | switching integration off; pruned as simulators shut down |
| `~/Library/Developer/Voly/mcp.sock`, the socket AI agents reach Voly through | quitting Voly |
| Application accessibility switched on in a simulator, the first time an AI agent reads a screen there | erasing the simulator; it is the simulator's own setting and harmless to leave on |
| Android: the agent loaded into a running debug app, with the hidden-API filter lifted for that process | the app's next launch; it is in memory only |
| Android: `code_cache/voly-<version>/` in the app's data, `/data/local/tmp/voly-<version>/` on the device (≈150 KB) | clearing the app's cache / `adb shell rm -r /data/local/tmp/voly-*` |
| Android: one forwarded port per inspected app (`adb forward --list`) | automatically, when the app exits or Voly quits |
| Android 13+: the app's per-app language, when you switch language through Voly, and a note of it in the app's cache (`voly-language.json`) | choosing System / Default again, which puts back the language the app had before |

Nothing is written into the simulator runtime, Xcode, or macOS settings, and physical devices are never touched. Restarting the simulator's `runningboardd` does not terminate running apps.

## Limitations

- **Simulators only.** The SDK (below) can run on a device and advertise itself on the local network, but that path is not exercised.
- **SwiftUI.** Use the SwiftUI switch in View Tree to include read-only accessibility elements. Select, measure or crop elements with an ID. Detail depends on what the app exposes. Fonts and colors are unavailable for these elements.
- **Language refresh is exact, not exhaustive.** Text already on screen is rewritten only when it is exactly a value from one of the app's `.strings` tables. Formatted strings, plurals, hard-coded text and SwiftUI `Text` keep their old language until their screen is rebuilt. Editable text is never touched.
- **Source lookup needs debug info** (a Debug build, or a dSYM LLDB can find). Without it you get a file-name match.
- **Private API.** The bridge relies on a private RunningBoard method. It checks for it on every load and refuses to hook otherwise, but a future iOS runtime can remove it.
- **One Voly at a time.** A second copy would manage the same simulators, so it says so and quits.

Android:

- **Debug builds only.** Attaching needs a debuggable app (`run-as` and `attach-agent` refuse anything else). Release builds are listed as not inspectable.
- **Android 8 (API 26) or later.**
- **Emulators are what is tested.** A physical device that adb can reach goes through the same path once you switch it on, but that path is not exercised.
- **Jetpack Compose content can be read, not changed.** A view keeps its own values; a composable's are the arguments it was called with, and the next recomposition passes them again. So no live edits, and no constraints: sizes and spacing are modifiers, listed with the properties.
- **Compose nodes are named for what they are**, not for the function that emitted them: a `ProductCard()` is the `Column` it lays out. Which composable a node came from is only in tooling data that Voly doesn't read. Jump to Source therefore goes to the fragment or activity that hosts the content (or to the file of an app-defined custom `Layout`).
- **Listing every Compose node depends on Compose internals.** Everything Voly reads from a node is public API except one thing: a node's children. If a Compose release moves that, the tree falls back to the nodes that have semantics — texts, buttons, images with a description, anything with a test tag — and containers that only arrange their content are missing from it. Checked against Compose 1.5 to 1.12 (`scripts/android-agent-test.sh`); on 1.4 the tree works and text style isn't read.
- **An app's own modifiers** are listed by name, with the fields they have. Voly can't tell whether one of them paints, so it doesn't count for where a node's frame is.
- **Layout params are not Auto Layout.** What the Layout tab shows as constraints are sizes, margins and ConstraintLayout connections; their constant can be changed, priority and "active" cannot.
- **Measuring by hovering in the emulator** needs a window without a device frame: Voly finds the display from the window's shape, and can't tell where it sits inside a drawn phone. With a frame, drag from the selection instead, or hover rows in Voly's tree.
- **No resizable preview**, and DataStore isn't read — SharedPreferences only.
- **The emulator inside Android Studio** (Running Devices) has no window of its own to dock next to; Voly opens where it was. Everything else works.
- **Jump to Source searches by name.** An APK carries no source paths, so classes are found with Spotlight by file name and `package`, and layouts by the view's id. A class in a file of another name is found where its package puts it, in the module the other classes around it were found in or the one whose Gradle file names the app.

## Linking the SDK (optional)

Simulator apps don't need this. Link `VolyAgent` when you want to register custom properties, or to run the agent from inside your own build instead of having it loaded for you.

1. Clone this repository. In Xcode, add the local package at [Packages/VolyCore](Packages/VolyCore/Package.swift) and link the `VolyAgent` library into your app target.
2. At scene setup, wrap your root view controller:

   ```swift
   import VolyAgent

   func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
       VolyAgent.start()
       guard let windowScene = scene as? UIWindowScene else { return }
       let window = UIWindow(windowScene: windowScene)
       window.rootViewController = VolyAgent.wrap(original: YourRootVC())
       self.window = window
       window.makeKeyAndVisible()
   }
   ```

3. Add `NSBonjourServices = ["_voly-agent._tcp"]` and an `NSLocalNetworkUsageDescription` to your Info.plist.
4. Launch with `VOLY_AGENT_ENABLED=1` in the environment.

The SDK is inert unless the app is a Debug build, `VOLY_AGENT_ENABLED=1` (or `--voly-agent-enabled`) is set, and your code calls `VolyAgent.start()`. In Release builds it is a no-op. SDK agents advertise over Bonjour on the local network and are not token-protected.

Custom properties the Objective-C runtime can't see can be registered:

```swift
VolyAgent.register(BadgeView.self, property: "badgeText", type: .string,
    get: { .string($0.badgeText) },
    set: { view, value in
        if case .string(let s) = value { view.badgeText = s }
    })
```

## Building from source

```sh
# The macOS app; also builds and embeds the two simulator dylibs
xcodebuild -project Voly.xcodeproj -scheme Voly -destination 'platform=macOS' build

# Unit tests (host logic, protocol, MCP server and tools, localization support)
(cd Packages/VolyCore && swift test)

# CLI and report tests without a device
scripts/audit-test.sh

# UIKit and shared model tests on a booted simulator
scripts/ios-agent-test.sh <booted-simulator-udid>

# End-to-end check against a booted simulator
scripts/integration-test.sh <booted-simulator-udid>

# End-to-end check of the MCP server: a scripted MCP client against a real
# Voly.app and the sample app (quit your own Voly first)
scripts/mcp-test.sh <booted-simulator-udid>

# Editing text keeps its styling: the sample app's styled-text screen, edited
# the way the property panel does
scripts/text-style-test.sh <booted-simulator-udid>

# End-to-end check of the Android side against a booted emulator and the
# Android sample app
scripts/android-integration-test.sh [<adb-serial>]

# Rebuild the Android agent after changing AndroidAgent/src
# (needs the Android SDK and NDK; the result is checked in).
# --java-only rebuilds just the Java, without the NDK
AndroidAgent/build.sh

# Universal app, CLI and simulator libraries in build/dist (ad hoc by default)
scripts/package-release.sh

# Distribution build using a local Developer ID Application identity
# Optionally export VOLY_NOTARY_PROFILE with a stored notarytool profile
VOLY_SIGN_IDENTITY="<signing identity>" scripts/package-release.sh 2.3.0
```

```
Voly/                  macOS app (SwiftUI + AppKit)
Packages/VolyCore/     Swift package
  Sources/VolyAgent/     the in-app agent
  Sources/VolyHost/      simulator integration, discovery, source lookup, MCP server
    Android/               adb, emulator discovery, attaching the Android agent
  Sources/VolyProtocol/  commands, responses, framing
  Sources/VolyModels/    shared model types
  Sources/volyctl/       command-line client over the same host code
LoaderShim/            starts the agent when it is loaded as a dylib
LaunchBridge/          the dylib loaded into the simulator's runningboardd
SampleApp/             a UIKit app to try Voly against
AndroidAgent/          the Android agent (Java) and the library that loads it
Voly/AndroidAgentPayload/  the built Android agent, bundled into Voly.app
SampleAppAndroid/      an Android app to try Voly against
scripts/               end-to-end tests and release packaging
```

`volyctl` drives the same code as the app from a terminal; see the header of `Packages/VolyCore/Sources/volyctl/main.swift` (and `AndroidCommands.swift` for `volyctl android …`). A Debug build can also render every inspector tab from fixture data to PNG files, without a simulator: `VOLY_UI_PREVIEW=/tmp/voly-ui Voly.app/Contents/MacOS/Voly`.
