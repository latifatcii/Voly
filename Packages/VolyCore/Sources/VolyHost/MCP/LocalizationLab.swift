import Foundation
import VolyModels
import VolyProtocol

extension MCPToolbox {
    func testLocalizations(_ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(115))
        guard let input = args.raw["additional_apps"] else {
            return try await runLanguages(args, app, deadline: deadline, remaining: 24)
        }
        guard await inspector.access == .full else { throw ToolError("Testing multiple devices requires full write access.") }
        guard let handles = input.arrayValue, handles.count <= 5 else { throw ToolError("Choose up to five additional app handles.") }
        let running = await inspector.apps()
        var targets = [app]
        for handle in handles {
            guard let id = handle.stringValue, let match = running.first(where: { $0.id == id }),
                  !targets.contains(where: { $0.id == id }) else {
                throw ToolError("Use distinct process handles from list_apps for additional_apps.")
            }
            targets.append(match)
        }
        var lines: [String] = [], rows: [JSONValue] = [], images: [MCPToolResult.Content] = []
        for target in targets {
            try Task.checkCancellation()
            guard await inspector.access == .full else { throw ToolError("Write permission was revoked. Stopped before testing the next app.") }
            let title = target.simulatorName ?? target.simulatorUDID ?? target.name
            let result: MCPToolResult
            do { result = try await runLanguages(args, target, deadline: deadline, remaining: 24 - rows.count) }
            catch { throw ToolError("\(title) (\(target.id)) · \(Self.message(error))") }
            lines.append("\(title) · \(target.name)\n\(result.text)")
            for row in result.structuredContent?["results"]?.arrayValue ?? [] {
                var item = row.objectValue ?? [:]
                item["app"] = .string(target.id)
                item["device"] = .string(title)
                rows.append(.object(item))
            }
            images += result.content.dropFirst()
        }
        var combined = MCPToolResult.report(lines.joined(separator: "\n\n"), data: ["results": .array(rows), "restored": true])
        combined.content += images
        return combined
    }

    private func runLanguages(_ args: Arguments, _ app: MCPApp, deadline: ContinuousClock.Instant, remaining: Int) async throws -> MCPToolResult {
        guard await lab.reserve(app.id) else { throw ToolError("A language test is already running for this app.") }
        do {
            let result = try await languageSweep(args, app, deadline: deadline, remaining: remaining)
            await lab.release(app.id)
            return result
        } catch {
            await lab.release(app.id)
            throw error
        }
    }

    private func languageSweep(_ args: Arguments, _ app: MCPApp, deadline: ContinuousClock.Instant, remaining: Int) async throws -> MCPToolResult {
        guard case .localization(let initial) = try await send(.localizationState, to: app) else {
            throw ToolError("This app does not support localization.")
        }
        let available = initial.available.map(\.code)
        var languages = available
        if let input = args.raw["languages"] {
            guard let list = input.arrayValue, list.allSatisfy({ available.contains($0.stringValue ?? "") }) else {
                throw ToolError("Use language codes from get_app_state: " + available.joined(separator: ", "))
            }
            languages = list.compactMap(\.stringValue)
        }
        guard (1...24).contains(languages.count), Set(languages).count == languages.count else {
            throw ToolError("Choose 1–24 distinct languages from get_app_state.")
        }
        guard languages.count <= remaining else { throw ToolError("Choose at most 24 language and device combinations.") }
        let forceRTL = args.bool("rtl") ?? false
        let includeImages = args.bool("screenshots") ?? false
        let baseline = try await describeScreen(.init(), in: app)
        var lines: [String] = [], rows: [JSONValue] = [], images: [MCPToolResult.Content] = []
        var failure: Error?
        do {
            for language in languages {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw ToolError("Test exceeded 115 seconds. Run a smaller batch.") }
                let access = await inspector.access
                let temporary = await inspector.temporaryWriteTarget
                guard access == .full || (access == .readOnly && temporary == app.id) else { throw ToolError("Write permission was revoked.") }
                let set = LocalizationOverrideRequest(language: language, layoutDirectionMode: forceRTL ? .rightToLeft : .followLanguage, refreshUI: true)
                guard case .localization(let state) = try await send(.setLocalizationOverride(set), to: app) else {
                    throw ToolError("No language response for \(language).")
                }
                let screen = try await settledScreen(app)
                let report = ScreenAudit.run(screen, platform: app.platform)
                var notes = state.lastRefresh?.notes ?? []
                if screen.topViewController != baseline.topViewController { notes.append("The active screen changed.") }
                if state.activeOverride != language { notes.append("Language override was not confirmed.") }
                if forceRTL && !state.isLayoutRightToLeft { notes.append("RTL was not confirmed.") }
                if let refresh = state.lastRefresh, refresh.unresolved + refresh.ambiguous > 0 {
                    notes.append("\(refresh.unresolved) unresolved and \(refresh.ambiguous) ambiguous strings. Rebuild the screen to verify.")
                }
                let direction = state.isLayoutRightToLeft ? "RTL" : "LTR"
                let unit = app.platform == .android ? "dp" : "pt"
                let width = ScreenDescriptionFormatter.number(screen.screenSize.width)
                let height = ScreenDescriptionFormatter.number(screen.screenSize.height)
                lines.append("\(language) · \(direction) · \(width)×\(height) \(unit) · \(report.summary)")
                lines += notes
                lines += report.findings.prefix(8).map(\.text)
                rows.append(["language": .string(language), "direction": .string(direction), "unit": .string(unit),
                             "width": .double(screen.screenSize.width), "height": .double(screen.screenSize.height),
                             "notes": .array(notes.map(JSONValue.string)), "partial": .bool(report.incomplete || !notes.isEmpty),
                             "audit": try .parse(JSONEncoder().encode(report))])
                if includeImages {
                    guard case .screenshot(let shot) = try await send(.captureScreenshot(.application), to: app),
                          let thumb = MCPImage.fit(png: shot.png, maxDimension: 720) else { throw ToolError("Could not capture \(language).") }
                    images += [.text(language), .image(base64: thumb.png.base64EncodedString(), mimeType: "image/png")]
                }
            }
        } catch { failure = error }
        // Await restoration even if the original caller was cancelled.
        let restore = LocalizationOverrideRequest(language: initial.activeOverride, layoutDirectionMode: initial.layoutDirectionMode, refreshUI: true)
        do {
            guard case .localization(let restored) = try await send(.setLocalizationOverride(restore), to: app),
                  restored.activeOverride == initial.activeOverride, restored.layoutDirectionMode == initial.layoutDirectionMode else {
                throw ToolError("Original values could not be verified.")
            }
        } catch {
            await inspector.appDidChange(app.id)
            throw ToolError("Restore failed. Set the app back to \(initial.activeOverride ?? "system") / \(initial.layoutDirectionMode.rawValue). \(Self.message(error))")
        }
        await inspector.appDidChange(app.id)
        if let failure { throw failure }
        lines.append("Original language and direction restored. Re-select views if the app rebuilt its screen.")
        var result = MCPToolResult.report(lines.joined(separator: "\n"), data: ["results": .array(rows), "restored": true])
        result.content += images
        return result
    }

    private func settledScreen(_ app: MCPApp) async throws -> ScreenDescription {
        try await Task.sleep(for: .milliseconds(app.platform == .android ? 550 : 150))
        var prior: ScreenDescription?
        for _ in 0..<10 {
            let current = try await describeScreen(.init(), in: app)
            if !current.roots.isEmpty, let prior, current.topViewController == prior.topViewController,
               current.labViews.map(\.frame) == prior.labViews.map(\.frame) { return current }
            prior = current
            try await Task.sleep(for: .milliseconds(160))
        }
        throw ToolError("Layout did not settle after the language change.")
    }
}
