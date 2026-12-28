# UI audits and regression checks

Use **View Tree → Scan issues** to inspect the current screen. Filter by status, click a result to select the view, then **Rescan** after an edit. A warning is a suggestion for review. An explicit check records an expectation you can verify after rebuilding.

To try the CLI on macOS without a device, run these commands from the repository root.

```sh
swift build --package-path Packages/VolyCore --product volyctl
VOLYCTL="$(swift build --package-path Packages/VolyCore --show-bin-path)/volyctl"
"$VOLYCTL" check --demo --format json
```

The Storefront sample has a truncated title and a short button. Neither warning changes the exit status.

## Save a check

Give the view a unique accessibility identifier, Android resource name or test tag. Select it and choose **Checks → Save check for selection**. Option-click a second named view to capture the gap between them. Use **Checks → Verify saved checks** after returning to the same screen. A live check waits for consecutive matching results and skips unstable assertions.

Voly keeps the current configuration locally per app and platform. Export it to a project file such as `voly-checks.json` and commit that file to share it. Importing replaces the local configuration. Use a separate file for each screen. This example targets the sample and also works with `check --demo --config voly-checks.json`.

```json
{
  "bundle": "com.example.Storefront",
  "screen": "ProductViewController",
  "checks": [
    {"id":"product_title", "rule":"noTruncation"},
    {"id":"add_to_cart", "rule":"height", "expected":44, "tolerance":0.5},
    {"id":"product_card", "rule":"minHorizontalInset", "expected":16},
    {"id":"product_title", "rule":"horizontalGap", "other":"add_to_cart", "expected":28}
  ],
  "tokens": {
    "colors": ["#222222", "#FFFFFF", "#3D7965"],
    "fonts": ["System Semibold 17", "System Semibold 14", "System Regular 14"],
    "radii": [8, 12],
    "spacing": [4, 8, 12, 16, 24, 28]
  },
  "ignore": {"product_title":["contrast"]}
}
```

All top-level fields are optional. Supply 1–500 checks when including `checks`. The configuration must fit in 256 KiB. Use exact names reported by Voly. The same component ID can be checked on both platforms by sharing checks and adapting bundle, screen and platform-specific expectations.

| Rules | Expected value |
| --- | --- |
| `exists`, `noTruncation`, `unambiguous`, `nonZero`, `onScreen`, `labeled` | Omit `expected`. These test unique presence, reported text fit, Auto Layout ambiguity, nonzero size, screen intersection and a label or visible text. |
| `width`, `height`, `radius` | Number in iOS points or Android dp. |
| `minHorizontalInset` | Minimum distance from either horizontal screen edge. |
| `horizontalGap`, `verticalGap` | Distance between facing edges along the chosen axis. Supply `other` with a second unique identifier in the same window. Overlap measures as a negative gap. |
| `textColor`, `backgroundColor`, `font` | Hex color such as `#RRGGBB` or `#RRGGBBAA`, or an exact font description. |

Numeric checks allow 0.5 pt or dp by default. Use `tolerance: 0` for an exact match. Voly searches visible nodes, excluding hidden or effectively transparent subtrees. A missing `exists` target fails only on an explicitly named matching screen. Ambiguous matches, missing measurements, mismatched screens, partial trees and unsupported rules produce skipped checks. A screen name shared by several states cannot distinguish those states. Navigate to the intended state before checking.

Automatic warnings cover reported truncation, ambiguous layout, zero size and offscreen content, plus possible overlap, safe-area issues, missing labels, small controls and low solid-color contrast. Geometry cannot establish the actual hit region. Semantic elements expose fewer measurements. Checks for missing capabilities are skipped. Color, font, radius and spacing tokens produce advisory warnings on named views. Spacing compares adjacent content siblings. Suppress a warning for a named view with `ignore` and the warning's `rule`. Explicit checks still run.

## MCP

Agents can call all three tools with read-only access. A live call without `app` uses the active app. Supply the exact `list_apps` handle if more than one device runs the app. The following sequence uses only the in-memory Storefront sample.

1. Call `audit_screen` with `{"demo":true}`. Read `structuredContent.findings` for the title and button IDs.
2. Call `make_check` with `{"demo":true,"view":12,"rule":"noTruncation"}`. The returned `structuredContent` is a configuration that can be saved directly. For a numeric or style rule, omit `expected` to use the current value.
3. Call `verify_fix` with `{"demo":true,"config":{"checks":[{"id":"product_title","rule":"noTruncation"}]}}`. Expect one violation.
4. Repeat with `"demo_fixes":["product_title"]` to verify the simulated fix. Add `"add_to_cart"` to simulate the taller button too.

For live checks, omit both demo arguments and pass the saved configuration. Only `audit_screen` includes automatic suggestions. Inspect `violations`, `skipped`, `incomplete` and the individual `status` fields. A violation is a successful tool call with a failed assertion.

## Test screen variants

On iOS Voly checks the visible controller or window. If an app keeps light mode when dark mode is requested, the row remains partial. Review the requested conditions, actual appearance, notes and optional `observedAudit` for the screen that was visible. This cannot certify the missing dark appearance. A language override can reuse compatible regional translations. Ambiguous text and missing translations still require review in the app's own localization resources.

Open **Inspection Lab → UI test matrix** on the screen to check. Choose languages, optional forced RTL, light and dark appearances, text sizes, and additional running apps. Increased contrast is available on iOS Simulator. Enable **Apply saved checks** to reuse the current app’s rules. The matrix runs up to 24 combinations. Omitted settings retain their current values. Preview images are unmasked and opt-in.

Agents call `run_ui_matrix` with the same `config` as `audit_screen`. The existing `test_localizations` tool also accepts `config`. Use exact `list_apps` handles in `additional_apps`. Each row in `structuredContent.results` includes requested settings, observed appearance and text size, notes and an audit. A continuously moving layout returns `layoutSettled: false` and a partial row. Its checks are unverified, and its image and report are omitted. Later variants still run. A missing screen remains an error. Voly checks the actual layout direction after the language change. To test direction alone, choose RTL or LTR in the language menu without selecting a language. Android may recreate the activity and apps may override device settings. Voly attempts to restore the original settings even on cancellation and reports any failure. It leaves conflicting external display changes in place.

### Reading matrix results

- Compare `requested.appearance`, `simulatorAppearance` and `observedAppearance`. Voly reads the simulator setting separately. An explicit window, view controller or Info.plist override can explain a different app theme. Voly preserves the app’s choice. For a theme mismatch, only `observedAudit` applies to the displayed theme.
- Compare `requestedDirection` and `observedDirection`. On iOS, `traits` includes the window and root direction, explicit UIKit semantics and counts of visible descendants that differ. A mixed hierarchy or a SwiftUI hosting boundary can prevent verification even when the root mirrors correctly. An unverified direction makes the row partial and skips credit for requested checks.
- Both tools report `settingsRestored`, `uiRestorationVerified`, `partialRestoration` and `restored`. Settings recovery alone cannot establish success. After cleanup, Voly compares consecutive samples against the initial visible labels, placeholders, accessibility labels and traits. It ignores object IDs, which can change after recreation. A changed screen, unreadable or truncated sample, or conflicting edit requires review. Unresolved and ambiguous strings are counted per row under `localization`.
- The per-app `restoration` list distinguishes the process language preference (`systemLanguage`), the main bundle’s selected language (`bundleLanguage`), Voly’s initial override and the source inferred from unambiguous localized strings, when available. A custom app language picker can differ from all system settings. On iOS the agent records only edits it made to table-backed controls in memory. It restores a control only if the same object and property still show its applied value. It never restores user input, restarts the app or rewrites settings to resolve a conflict. If `relaunchRequired` is null, inspect the current screen before deciding whether to reopen it.

The CLI commands below use a running Voly.app. For agent and CLI changes, grant **AI Agents → Allow Agents to Change the App**. Device actions and display variants also require **AI Agents → Diagnostics → Simulator controls**. Choose **Allow Until Quit** for a single Voly session or **Always Allow** to [keep access across updates](DIAGNOSTICS.md#agent-permissions). The matrix shares the exit codes and report formats of `check`.

```sh
"$VOLYCTL" matrix --app "$BUNDLE" --languages en,fr --appearances light,dark \
  --sizes large,xxxl --config voly-checks.json --format junit --fail-on-skipped > matrix.xml
"$VOLYCTL" device route --app "$BUNDLE" --gpx trip.gpx --params '{"speed":12}'
"$VOLYCTL" device record --app "$BUNDLE" --params '{"seconds":10}'
```

## Device controls

**Device Controls** and the MCP tool `device_control` target the simulator or emulator running the chosen app. They do not support physical devices. Send `action` and the fields shown by `volyctl device --help`. For example, `{"action":"appearance","value":"dark"}` changes the entire device until changed again.

| Action | Behavior |
| --- | --- |
| `appearance`, `size`, `contrast` | Choose light or dark, a Dynamic Type or Android font-scale preset, or iOS normal or high contrast. |
| `location`, `route`, `clear_location` | Supply latitude and longitude or 2–500 pairs in `points` or GPX text in `gpx`. Speed is in m/s. Android playback lasts up to 60 seconds and keeps the last location. On iOS, clear location to stop playback. |
| `permission`, `launch` | Grant or revoke one permission, or reset it on iOS. Relaunch accepts iOS arguments or Android `key=value` string extras. Both actions may end the debug session. Refresh the process handle afterward. |
| `push`, `status_bar` | iOS only. Supply an APNs `payload` with an `aps` dictionary, or set the status bar to `clean` or `clear`. |
| `record` | Record the entire unmasked display for 1–60 seconds without audio. Review the local video in `~/Movies/Voly` before sharing. |

## Continuous integration

```sh
# Relay through a running Voly.app using its inspection permission.
"$VOLYCTL" check --app com.example.Storefront --config voly-checks.json --format junit > audit.xml

# Direct mode for isolated test devices with the target screen open.
"$VOLYCTL" check --ios "$UDID" --app "$BUNDLE" --config ios-checks.json --format json
"$VOLYCTL" check --android "$SERIAL" --app "$PACKAGE" --config android-checks.json --format junit

# Save one iOS agent reply, then evaluate it without any device connection.
"$VOLYCTL" send "$UDID" "$BUNDLE" '{"describeScreen":{"_0":{}}}' > screen.json
"$VOLYCTL" check --snapshot screen.json --platform ios --config ios-checks.json
```

Direct mode can disconnect a live inspector. The iOS app must already be instrumented. Android requires a debug build, adb and a matching Android agent payload. See `check --help` for overrides. A saved snapshot may contain user text and other sensitive data. Keep it local. Offline runs accept a raw `ScreenDescription` or a `describeScreen` response and cannot check stability or request missing details.

| Exit | Meaning |
| --- | --- |
| 0 | No confirmed violation or report-only mode. |
| 1 | Invalid input, missing permission, connection or tool error. |
| 2 | At least one explicit check failed. |
| 3 | Incomplete scan or skipped checks with `--fail-on-skipped` and no violations. |

Start with `--report-only` while reviewing rules. Remove it to enforce approved checks. JUnit emits one test per check, skipped elements for unavailable evidence and advisory warnings in `system-out`. Run `scripts/audit-test.sh` to exercise the CLI, formats and local socket contract without a device.
