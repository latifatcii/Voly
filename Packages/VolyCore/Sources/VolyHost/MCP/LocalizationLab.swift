import Foundation
import VolyModels
import VolyProtocol

/// Validate the complete Cartesian product before making the first change.
struct MatrixPlan: Sendable {
    let target: MCPApp
    let device: LabDevice?
    let languages: [String?]
    let variants: [[DisplaySetting: String]]
    let initial: LocalizationState?
    let forceRTL: Bool
    var count: Int { languages.count * variants.count }

    init(_ args: Arguments, app: MCPApp, initial: LocalizationState?, matrix: Bool,
         runner: @escaping LabDevice.Run) throws {
        target = app
        self.initial = initial
        forceRTL = args.bool("rtl") ?? false
        let available = initial?.available.map(\.code) ?? []
        if let input = args.raw["languages"] {
            guard let list = input.arrayValue, list.allSatisfy({ available.contains($0.stringValue ?? "") }) else {
                throw ToolError("Use language codes from get_app_state: " + available.joined(separator: ", "))
            }
            languages = list.map(\.stringValue)
        } else {
            languages = matrix ? [nil] : available.map(Optional.some)
        }
        guard (1...24).contains(languages.count), Set(languages).count == languages.count else {
            throw ToolError("Choose 1–24 distinct languages from get_app_state.")
        }
        var variations = [[DisplaySetting: String]()]
        for (name, key) in [("appearances", DisplaySetting.appearance), ("sizes", .size), ("contrast", .contrast)] {
            guard let input = args.raw[name] else { continue }
            guard matrix, let list = input.arrayValue, !list.isEmpty,
                  list.count <= key.choices.count, Set(list).count == list.count else {
                throw ToolError("Choose distinct \(name) in run_ui_matrix.")
            }
            let values = try list.map { entry in
                guard let value = entry.stringValue else { throw ToolError("Invalid \(name).") }
                _ = try key.native(value, for: app.platform)
                return value
            }
            variations = variations.flatMap { row in
                values.map { choice in
                    var copy = row
                    copy[key] = choice
                    return copy
                }
            }
        }
        variants = variations
        device = variations[0].isEmpty ? nil : try LabDevice(app: app, run: runner)
    }
}

extension MCPToolbox {
    static var matrixConfigSchema: JSONValue {
        auditTools.first?.inputSchema["properties"]?["config"] ?? ["type": "object"]
    }

    static let matrixTool: MCPTool = {
        func array(_ item: JSONValue) -> JSONValue {
            ["type":"array", "minItems":1, "maxItems":24, "uniqueItems":true, "items":item]
        }
        return MCPTool(name: "run_ui_matrix", title: "Test screen variants",
            description: """
            Check up to 24 combinations of language, appearance, text size, contrast and device. \
            Omitted dimensions keep the current value. Checks use the same config as audit_screen. \
            Device-wide changes require device controls and full write permission. Restores settings \
            after the run. Check settingsRestored and uiRestorationVerified separately. Each row \
            separates requested, simulator and observed traits. On a theme mismatch checks are unverified and \
            observedAudit describes the actual theme. A moving layout produces a partial row with \
            layoutSettled=false. Activity recreation can change the screen. Check partial rows.
            """, inputSchema: schema([
                app, ("config", matrixConfigSchema),
                ("languages", array(string("A language code from get_app_state."))),
                ("appearances", array(string("Device appearance", options: DisplaySetting.appearance.choices))),
                ("sizes", array(string("Dynamic Type preset or Android font scale.", options: DisplaySetting.size.choices))),
                ("contrast", array(string("iOS Simulator only.", options: DisplaySetting.contrast.choices))),
                ("additional_apps", ["type":"array", "maxItems":5, "items":string("Another running process handle.")]),
                ("rtl", boolean("Force right-to-left layout.")),
                ("issue_report", boolean("For a single combination only, return a masked HTML issue report before restoring settings.")),
                ("screenshots", boolean("Include unmasked app thumbnails. Default false."))
            ]), changesApp: true)
    }()

    func testLocalizations(_ args: Arguments, _ app: MCPApp, matrix: Bool = false) async throws -> MCPToolResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(115))
        let allowed = Set(["app", "languages", "additional_apps", "config", "rtl", "screenshots"]
            + (matrix ? ["appearances", "sizes", "contrast", "issue_report"] : []))
        let unknown = Set(args.raw.keys).subtracting(allowed)
        guard unknown.isEmpty else { throw ToolError("Unknown test options: " + unknown.sorted().joined(separator: ", ")) }
        for key in ["rtl", "screenshots", "issue_report"] where args.raw[key] != nil && args.raw[key]?.boolValue == nil {
            throw ToolError("\(key) must be a boolean.")
        }
        let config = try args.raw["config"].map { try AuditConfig.read($0.encoded()) } ?? AuditConfig()
        var targets = [app]
        if let input = args.raw["additional_apps"] {
            guard await inspector.access == .full else { throw ToolError("Testing multiple devices requires full write access.") }
            guard let handles = input.arrayValue, handles.count <= 5 else { throw ToolError("Choose up to five additional app handles.") }
            let running = await inspector.apps()
            for handle in handles {
                guard let id = handle.stringValue, let match = running.first(where: { $0.id == id }),
                      !targets.contains(where: { $0.id == id }) else {
                    throw ToolError("Use distinct process handles from list_apps for additional_apps.")
                }
                targets.append(match)
            }
        }
        var plans: [MatrixPlan] = []
        for target in targets {
            try Task.checkCancellation()
            var initial: LocalizationState?
            if !matrix || args.raw["languages"] != nil || args.bool("rtl") == true {
                guard case .localization(let state) = try await send(.localizationState, to: target) else {
                    throw ToolError("This app does not support localization.")
                }
                initial = state
            }
            let plan = try MatrixPlan(args, app: target, initial: initial, matrix: matrix, runner: lab.deviceRunner)
            if plan.device != nil { try await requireDevicePermission() }
            plans.append(plan)
        }
        guard plans.reduce(0, { $0 + $1.count }) <= 24 else {
            throw ToolError("Choose at most 24 combinations across all devices, languages and display settings.")
        }
        let exporting = args.bool("issue_report") == true
        if exporting {
            guard plans.count == 1, plans.first?.count == 1, args.bool("screenshots") != true, await inspector.allowsReports else {
                throw ToolError("Choose a single combination, turn off unmasked thumbnails and enable Issue reports.")
            }
        }
        var summary = MatrixSummary()
        for plan in plans {
            let app = plan.target
            if targets.count > 1, await inspector.access != .full { throw ToolError("Write permission was revoked.") }
            guard await lab.reserve(app.id) else { throw ToolError("A language test is already running for this app.") }
            // A launch or permission change can replace even an app being
            // audited without display changes.
            let deviceKey = plan.device?.lockKey ?? (try? LabDevice(app: app).lockKey)
            if let key = deviceKey, !(await lab.reserve(key)) {
                await lab.release(app.id)
                throw ToolError("Another device action is running on \(app.simulatorName ?? app.name).")
            }
            do {
                try await languageSweep(plan, config: config, deadline: deadline, images: args.bool("screenshots") ?? false,
                                        multiple: targets.count > 1, exporting: exporting, result: &summary)
            } catch {
                if let key = deviceKey { await lab.release(key) }
                await lab.release(app.id)
                throw ToolError("\(app.simulatorName ?? app.name) · \(Self.message(error))")
            }
            if let key = deviceKey { await lab.release(key) }
            await lab.release(app.id)
        }
        if exporting, !(await inspector.allowsReports) { throw ToolError("Report permission revoked.") }
        return summary.report
    }

    private func languageSweep(_ plan: MatrixPlan, config: AuditConfig, deadline: ContinuousClock.Instant,
                               images: Bool, multiple: Bool, exporting: Bool, result: inout MatrixSummary) async throws {
        let app = plan.target
        if let initial = plan.initial {
            // Multi-device plans can wait for earlier targets to finish.
            // Check again after taking the lock, before touching anyone's state.
            guard case .localization(let latest) = try await send(.localizationState, to: app),
                  latest.activeOverride == initial.activeOverride, latest.layoutDirectionMode == initial.layoutDirectionMode else {
                throw ToolError("The app language changed before this run started. Run the matrix again.")
            }
        }
        let baseline = try await describeScreen(.init(includeTraitSummary: true), in: app)
        let transactionID = UUID()
        var display = plan.device.map(DisplayTransaction.init)
        try await display?.prepare(DisplaySetting.allCases.filter { plan.variants[0][$0] != nil })
        var languageChanged = false
        var failure: Error?
        func requireAccess() async throws {
            try Task.checkCancellation()
            if plan.device != nil { return try await requireDevicePermission() }
            let access = await inspector.access
            let temporary = await inspector.temporaryWriteTarget
            guard access == .full || (!multiple && access == .readOnly && temporary == app.id) else {
                throw ToolError("Write permission was revoked.")
            }
        }
        do {
            for variant in plan.variants {
                guard ContinuousClock.now < deadline else { throw ToolError("Test exceeded 115 seconds. Run a smaller batch.") }
                for key in DisplaySetting.allCases {
                    guard let value = variant[key] else { continue }
                    try Task.checkCancellation()
                    try await requireDevicePermission()
                    try await display?.apply(key, value: value)
                }
                for language in plan.languages {
                    try await requireAccess()
                    guard ContinuousClock.now < deadline else { throw ToolError("Test exceeded 115 seconds. Run a smaller batch.") }
                    var refresh: LocalizationRefreshResult?
                    if let initial = plan.initial {
                        var set = LocalizationOverrideRequest(language: language ?? initial.activeOverride,
                            layoutDirectionMode: plan.forceRTL ? .rightToLeft : .followLanguage, refreshUI: true)
                        set.transactionID = transactionID
                        languageChanged = true
                        guard case .localization(let applied) = try await send(.setLocalizationOverride(set), to: app) else {
                            throw ToolError("No response for the language change.")
                        }
                        refresh = applied.lastRefresh
                    }
                    let sample = try await sampleLayout(app, expected: variant, requireAccess: requireAccess)
                    try await requireAccess()
                    var screen = sample.screen
                    var state: LocalizationState?
                    if plan.initial != nil {
                        // UIKit may still be propagating direction to the visible view
                        // when the override is acknowledged. Read the observed layout.
                        guard case .localization(let current) = try await send(.localizationState, to: app) else {
                            throw ToolError("Could not verify localization after layout.")
                        }
                        state = current
                        refresh = refresh ?? current.lastRefresh
                    }
                    var notes = refresh?.notes ?? []
                    var invalid = !sample.settled
                    if !sample.settled {
                        notes.append("Layout did not settle across consecutive reads. Checks for this variant are unverified.")
                    }
                    if screen.topViewController != baseline.topViewController || screen.bundleIdentifier != baseline.bundleIdentifier {
                        notes.append("The active screen changed.")
                        invalid = true
                    }
                    if let language, state?.activeOverride != language {
                        notes.append("Language override was not confirmed.")
                        invalid = true
                    }
                    let expectedRTL = plan.forceRTL ? true : plan.initial?.available.first { $0.code == language }?.isRightToLeft
                    if let expectedRTL {
                        let requested = expectedRTL ? "RTL" : "LTR"
                        let observed = screen.traits?.rootDirection ?? state.map { $0.isLayoutRightToLeft ? "RTL" : "LTR" }
                        if observed != requested || state?.isLayoutRightToLeft != expectedRTL {
                            let forced = screen.traits.map {
                                $0.windowForcesDirection || (expectedRTL ? $0.forcedLTR : $0.forcedRTL) > 0
                                    || $0.windowDirectionOverride == (expectedRTL ? "LTR" : "RTL")
                            } ?? false
                            notes.append("The app did not adopt the requested \(requested) layout."
                                + (forced ? " An explicit UIKit direction was observed." : " No specific cause was verified."))
                            invalid = true
                        }
                        if let traits = screen.traits, traits.differentDirection > 0 {
                            notes.append("\(traits.differentDirection) visible descendants differ from the root direction. Check semantic overrides.")
                            invalid = true
                        }
                    }
                    if let traits = screen.traits, expectedRTL != nil || variant[.appearance] != nil {
                        if traits.truncated {
                            notes.append("Only part of the view hierarchy could be checked for traits.")
                            invalid = true
                        }
                        if traits.hasSwiftUIHost {
                            notes.append("UIKit hosting traits were sampled. Local SwiftUI environment overrides cannot be verified.")
                            if expectedRTL != nil { invalid = true }
                        }
                        if variant[.appearance] != nil, traits.differentAppearance > 0 {
                            notes.append("\(traits.differentAppearance) visible descendants differ from the root appearance.")
                            invalid = true
                        }
                    }
                    if let refresh, refresh.unresolved + refresh.ambiguous > 0 {
                        notes.append("\(refresh.unresolved) unresolved and \(refresh.ambiguous) ambiguous strings. Rebuild the screen to verify.")
                    }
                    var unstable: AuditReport?
                    if config.checks?.isEmpty == false && !invalid {
                        let (verified, report) = try await verify(checks: config, screen: screen, app: app)
                        if let verified {
                            if verified.topViewController != screen.topViewController || verified.bundleIdentifier != screen.bundleIdentifier {
                                notes.append("Screen changed while verifying checks.")
                                invalid = true
                            }
                            let traits = screen.traits
                            screen = verified
                            screen.traits = verified.traits ?? traits
                        } else {
                            unstable = report
                            notes += report.notes
                        }
                    }
                    try await requireAccess()
                    let unstableRow = !sample.settled || unstable != nil
                    if exporting && unstableRow { notes.append("No issue report was captured for this unstable variant.") }
                    var simulatorAppearance: String?
                    if let requested = variant[.appearance], let device = plan.device {
                        let native = try await device.read(.appearance)
                        simulatorAppearance = device.android ? ["yes":"dark","no":"light"][native] : native
                        if simulatorAppearance != requested {
                            notes.append("The simulator theme changed while checking the app.")
                            invalid = true
                        }
                    }
                    let mismatches = variant.filter { !$0.key.matches($0.value, screen: screen, platform: app.platform) }
                    let appearanceOnly = !invalid && unstable == nil && mismatches.count == 1 && mismatches[.appearance] != nil
                    for (setting, value) in mismatches {
                        if setting == .appearance {
                            let traits = screen.traits
                            let overrides = [traits?.controllerStyleOverride, traits?.windowStyleOverride, traits?.declaredStyle]
                            let explanation = overrides.contains(screen.appearance)
                                ? "The app has an explicit appearance override."
                                : "Check the app’s theme settings. The cause was not verified."
                            notes.append("Requested \(value), simulator \(simulatorAppearance ?? "unknown"), app \(screen.appearance). " + explanation)
                        } else {
                            notes.append("App did not adopt \(setting.rawValue) \(value).")
                        }
                    }
                    invalid = invalid || !mismatches.isEmpty
                    var report = unstable ?? ScreenAudit.run(screen, platform: app.platform, config: config, checksOnly: !sample.settled)
                    // Preserve actual-screen findings without crediting them
                    // to an untested theme or double-counting its failures.
                    let observedAudit = appearanceOnly ? report : nil
                    if invalid {
                        let unknown = report.findings.filter { $0.status != "warning" }.map {
                            AuditFinding(rule: $0.rule, viewID: $0.viewID, identifier: $0.identifier,
                                         message: notes.joined(separator: " "), status: "unverified")
                        }
                        report = AuditReport(screen, platform: app.platform, findings: unknown, notes: notes, incomplete: true)
                    }
                    try result.append(report, screen: screen, app: app, notes: notes, language: language,
                                      state: state, refresh: refresh, layoutSettled: sample.settled,
                                      variant: variant, observedAudit: observedAudit, simulatorAppearance: simulatorAppearance,
                                      requestedDirection: expectedRTL.map { $0 ? "RTL" : "LTR" })
                    if exporting && !unstableRow {
                        guard !invalid, let row = result.rows.last, let findings = row["audit"], await inspector.allowsReports else {
                            throw ToolError("The requested condition was not verified. No report was captured.")
                        }
                        let steps = ["Run the same checks in Inspection Lab.", row["label"]?.stringValue ?? "Current settings"] + notes
                        let request = Arguments(.object(["app": .string(app.id), "steps": .string(steps.joined(separator: "\n")), "mask_text": true]))
                        let export = try await issueReportHTML(request, app, report: findings)
                        result.html = export.structuredContent?["html"]
                    }
                    if images && !unstableRow && (!invalid || appearanceOnly) {
                        guard case .screenshot(let shot) = try await send(.captureScreenshot(.application), to: app),
                              let thumb = MCPImage.fit(png: shot.png, maxDimension: 720) else { throw ToolError("Could not capture the app.") }
                        result.addImage(thumb.png)
                    }
                }
            }
        } catch { failure = error }

        // A caller may cancel during a write. Always run cleanup, including
        // independent verification, in a fresh task and wait for it to finish.
        let transaction = display, changed = languageChanged
        let cleanup = await Task.detached {
            var errors = await transaction?.restore() ?? []
            var skipped = 0
            if changed, let initial = plan.initial {
                var restore = LocalizationOverrideRequest(language: initial.activeOverride,
                    layoutDirectionMode: initial.layoutDirectionMode, refreshUI: true)
                restore.transactionID = transactionID
                restore.restoring = true
                do {
                    guard case .localization(let restored) = try await send(.setLocalizationOverride(restore), to: app),
                          restored.activeOverride == initial.activeOverride, restored.layoutDirectionMode == initial.layoutDirectionMode else {
                        throw ToolError("Original values could not be verified.")
                    }
                    skipped = restored.lastRefresh?.skippedOnRestore ?? 0
                } catch {
                    errors.append("Set the app back to \(initial.activeOverride ?? "system") / \(initial.layoutDirectionMode.rawValue).")
                }
            }
            if changed || transaction != nil { await inspector.appDidChange(app.id) }
            var matches = true
            if changed || transaction != nil {
                do {
                    matches = try await verifyRestore(app: app, baseline: baseline, initial: plan.initial)
                } catch {
                    errors.append(Self.message(error))
                }
            }
            return (errors, matches, skipped)
        }.value
        let (errors, matches, skipped) = cleanup
        guard errors.isEmpty else { throw ToolError("Restore failed. " + errors.joined(separator: " ")) }
        result.recordRestore(app, initial: plan.initial, verified: matches, skipped: skipped)
        if let failure {
            guard matches && skipped == 0 else {
                throw ToolError(Self.message(failure) + " Settings restored, but the visible UI could not be verified. Review the screen before continuing.")
            }
            throw failure
        }
    }

    /// Compare two consecutive post-cleanup reads, including app-rendered
    /// strings. Never return baseline text to clients or write it back.
    private func verifyRestore(app: MCPApp, baseline: ScreenDescription, initial: LocalizationState?) async throws -> Bool {
        guard !baseline.isTruncated, !baseline.roots.isEmpty, baseline.traits?.truncated != true else { return false }
        let before = VisibleContent(baseline)
        var lastMatched = false
        for _ in 0..<5 {
            do {
                try await Task.sleep(for: .milliseconds(app.platform == .android ? 250 : 120))
                guard await inspector.access != .off else { return false }
                let screen = try await describeScreen(.init(checkLayout: false, includeTraitSummary: true), in: app)
                var matched = !screen.isTruncated && !screen.roots.isEmpty && VisibleContent(screen) == before
                if let initial {
                    guard case .localization(let actual) = try await send(.localizationState, to: app) else { return false }
                    guard actual.activeOverride == initial.activeOverride, actual.layoutDirectionMode == initial.layoutDirectionMode else {
                        throw RestoreConflict()
                    }
                    matched = matched && actual.isLayoutRightToLeft == initial.isLayoutRightToLeft
                }
                if matched && lastMatched { return true }
                lastMatched = matched
            } catch is RestoreConflict {
                throw ToolError("The language or direction setting changed after cleanup. No further edit was attempted.")
            } catch { return false }
        }
        return false
    }

    private struct RestoreConflict: Error {}

    private func sampleLayout(_ app: MCPApp, expected: [DisplaySetting: String], requireAccess: () async throws -> Void) async throws
        -> (screen: ScreenDescription, settled: Bool) {
        try await Task.sleep(for: .milliseconds(app.platform == .android ? 550 : 150))
        var prior: ScreenDescription?
        for attempt in 0..<10 {
            try await requireAccess()
            let current = try await describeScreen(.init(includeTraitSummary: true), in: app)
            try Task.checkCancellation()
            if !current.roots.isEmpty, let prior, current.topViewController == prior.topViewController,
               current.labViews.map(\.frame) == prior.labViews.map(\.frame),
               attempt == 9 || expected.allSatisfy({ $0.key.matches($0.value, screen: current, platform: app.platform) }) {
                return (current, true)
            }
            prior = current
            if attempt < 9 { try await Task.sleep(for: .milliseconds(160)) }
        }
        guard let latest = prior, !latest.roots.isEmpty else {
            throw ToolError("No visible screen after changing the screen settings.")
        }
        // Keep the final observation for context only. A moving banner or
        // other animation should not prevent testing later variants.
        return (latest, false)
    }
}

/// No object IDs or frames. Recreating a screen is fine if its visible text
/// and observed traits really did return. A data change makes this uncertain.
private struct VisibleContent: Equatable {
    let bundle: String?
    let controller: String?
    let style: String
    let size: String
    let traits: ScreenTraitSummary?
    let text: [[String?]]

    init(_ screen: ScreenDescription) {
        bundle = screen.bundleIdentifier
        controller = screen.topViewController
        style = screen.appearance
        size = screen.contentSizeCategory
        traits = screen.traits
        text = screen.labViews.compactMap { view in
            guard !view.isHidden, view.alpha > 0.01, !view.state.contains("secure"),
                  !view.flags.contains(.offscreen),
                  view.text != nil || view.placeholder != nil || view.accessibilityLabel != nil else { return nil }
            return [view.className, view.accessibilityIdentifier, view.text, view.placeholder, view.accessibilityLabel]
        }
    }
}

private struct MatrixSummary {
    var html: JSONValue?
    var rows: [JSONValue] = []
    var lines: [String] = []
    var images: [MCPToolResult.Content] = []
    var violations = 0
    var partial = false
    var uiVerified = true
    var completeRestore = true
    var restorations: [JSONValue] = []

    mutating func recordRestore(_ app: MCPApp, initial: LocalizationState?, verified: Bool, skipped: Int) {
        let complete = verified && skipped == 0
        uiVerified = uiVerified && verified
        completeRestore = completeRestore && complete
        partial = partial || !complete
        var info: [String:JSONValue] = ["app":.string(app.id), "settingsRestored":true,
            "uiRestorationVerified":.bool(verified), "skippedControls":.int(Int64(skipped)), "restored":.bool(complete)]
        if let initial {
            info["systemLanguage"] = initial.preferredLanguage.map(JSONValue.string) ?? .null
            info["bundleLanguage"] = initial.systemLanguage.map(JSONValue.string) ?? .null
            info["initialOverride"] = initial.activeOverride.map(JSONValue.string) ?? .null
            info["initialDirection"] = initial.isLayoutRightToLeft ? "RTL" : "LTR"
            info["initialDirectionMode"] = .string(initial.layoutDirectionMode.rawValue)
        }
        if let source = rows.first(where: { $0["app"] == .string(app.id) })?["localization"]?["sourceLanguage"] {
            info["inferredSourceLanguage"] = source
        }
        if !complete {
            let note = "Settings restored. Some controls or visible text could not be verified. App updates were preserved. Review the screen and reopen it if needed."
            lines.append(note)
            info["note"] = .string(note)
        }
        restorations.append(.object(info))
    }

    mutating func append(_ report: AuditReport, screen: ScreenDescription, app: MCPApp, notes: [String],
                         language: String?, state: LocalizationState?, refresh: LocalizationRefreshResult?,
                         layoutSettled: Bool, variant: [DisplaySetting: String],
                         observedAudit: AuditReport?, simulatorAppearance: String?, requestedDirection: String?) throws {
        let direction = screen.traits?.rootDirection ?? state.map { $0.isLayoutRightToLeft ? "RTL" : "LTR" } ?? "current"
        let language = language ?? state?.activeOverride ?? state?.systemLanguage ?? "current"
        let device = app.simulatorName ?? app.simulatorUDID ?? app.name
        let unit = app.platform == .android ? "dp" : "pt"
        let width = ScreenDescriptionFormatter.number(screen.screenSize.width)
        let height = ScreenDescriptionFormatter.number(screen.screenSize.height)
        let appearance = variant[.appearance].map { value in
            value == screen.appearance ? value : "\(value) requested, \(screen.appearance) shown"
        } ?? screen.appearance
        let label = [device, language, direction, appearance, screen.contentSizeCategory, variant[.contrast]]
            .compactMap { $0 }.joined(separator: " · ")
        let incomplete = report.incomplete || !notes.isEmpty
        violations += report.violations
        partial = partial || incomplete
        lines.append("\(label) · \(width)×\(height) \(unit) · \(report.summary)")
        lines += notes
        lines += report.findings.prefix(8).map(\.text)
        var row: [String: JSONValue] = ["app": .string(app.id), "device": .string(device), "label": .string(label),
                     "language": .string(language), "direction": .string(direction), "unit": .string(unit),
                     "appearance": .string(screen.appearance), "size": .string(screen.contentSizeCategory),
                     "requested": .object(Dictionary(uniqueKeysWithValues: variant.map { ($0.key.rawValue, .string($0.value)) })),
                     "width": .double(screen.screenSize.width), "height": .double(screen.screenSize.height),
                     "notes": .array(notes.map(JSONValue.string)), "partial": .bool(incomplete),
                     "layoutSettled": .bool(layoutSettled),
                     "audit": try .parse(JSONEncoder().encode(report))]
        row["observedAppearance"] = .string(screen.appearance)
        row["simulatorAppearance"] = simulatorAppearance.map(JSONValue.string) ?? .null
        row["observedDirection"] = .string(screen.traits?.rootDirection ?? direction)
        if let requestedDirection { row["requestedDirection"] = .string(requestedDirection) }
        if let traits = screen.traits { row["traits"] = try .parse(JSONEncoder().encode(traits)) }
        if let observedAudit {
            row["observedAudit"] = try .parse(JSONEncoder().encode(observedAudit))
            lines.append("Observed \(screen.appearance) · \(observedAudit.summary)")
        }
        if let refresh {
            row["localization"] = try .parse(JSONEncoder().encode(refresh))
        }
        rows.append(.object(row))
    }

    mutating func addImage(_ png: Data) {
        if var row = rows.last?.objectValue, let label = row["label"]?.stringValue {
            row["imageIndex"] = .int(Int64(images.count / 2))
            rows[rows.count - 1] = .object(row)
            images += [.text(label), .image(base64: png.base64EncodedString(), mimeType: "image/png")]
        }
    }

    var report: MCPToolResult {
        let summary = "\(rows.count) variants · \(violations) failed checks" + (partial ? " · partial" : "") + " · settings restored"
        var result = MCPToolResult.report(([summary] + lines).joined(separator: "\n"), data: [
            "results": .array(rows), "restored": .bool(completeRestore), "settingsRestored": true,
            "uiRestorationVerified": .bool(uiVerified), "partialRestoration": .bool(!completeRestore),
            "relaunchRequired": completeRestore ? false : .null,
            "restoration": .array(restorations), "violations": .int(Int64(violations)), "partial": .bool(partial)])
        if let html, var fields = result.structuredContent?.objectValue {
            fields["html"] = html
            result.structuredContent = .object(fields)
        }
        result.content += images
        return result
    }
}
