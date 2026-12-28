import AppKit
import SwiftUI
import VolyHost
import VolyModels

// The panel is the app's actual view hierarchy. Substitute only its transport.
// No private traffic, disk archives or system-wide input events.
struct MCPSessionBridge {}
struct FixturePeer { var activePeerID: String? = "test-1" }

@Observable final class InspectorSession {
    var state = FixturePeer()
    var active = true
    var page = NetworkPage.requests
    var pinned = false
    var enabled = true
    var applied: [String: JSONValue]?
    var reads: [Int64] = []
    var cursors: [Int64] = []
    var onTrace: ((inout [String: JSONValue]) -> Void)?
    var recovered = false
    var pending = false
    var captureID = "first"
    var capture: [String: JSONValue]?
    var response: String
    var omitted = false
    var rows: [JSONValue]
    let request = #"{"body":"pattern_03","sku":"hello-world"}"#

    init(bytes: Int) {
        var start = "{\"payload\":\"İstanbul 🫶"
        if bytes == 300_270 {
            let item = #"{"name":"defter","price":15,"inStock":true}"#
            let items = Array(repeating: item, count: 6_000).joined(separator: ",")
            start += "\",\"items\":[\(items)],\"rest\":\""
        }
        let end = "\",\"end\":\"sample_999\"}"
        response = start + String(repeating: "x", count: bytes - start.utf8.count - end.utf8.count) + end
        // Deliberately leave the first ID out of the summary window.
        rows = [["id": 2, "method": "POST", "status": 529, "host": "demo.test", "path": "/cart",
                 "scheme": "https", "duration_ms": 1840, "throttle_ms": 1500, "remaining_ms": 340,
                 "request_bytes": .int(Int64(request.utf8.count)), "bytes": .int(Int64(bytes))]]
    }

    func exchange(_ id: Int64) -> JSONValue {
        var message: [String: JSONValue] = [
            "status": 529, "headers": ["X-Debug": "probe-test", "Content-Type": "application/json"]
        ]
        if omitted {
            message["original_bytes"] = .int(Int64(response.utf8.count))
            message["body_limit_bytes"] = 5242880
            message["omitted"] = "Body exceeds the configured limit."
        } else { message["body"] = .string(response) }
        var query: [JSONValue] = [["name": "store", "value": "34"]]
        var url = "https://demo.test/cart?store=34"
        if response.utf8.count == 300_270 {
            for i in 1...27 {
                query.append(["name": .string("variant\(i)"), "value": "one"])
                url += "&variant\(i)=one"
            }
        }
        return ["id": .int(id),
                "request": ["url": .string(url), "method": "POST",
                            "headers": ["Accept": "application/json", "X-Store": "shops"],
                            "query": .array(query), "body": .string(request)],
                "response": .object(message)]
    }

    func runInspectorTool(_ name: String, _ args: [String: JSONValue] = [:]) async throws -> MCPToolResult {
        switch name {
        case "trace_read":
            let after = args["after"]?.intValue ?? 0
            cursors.append(after)
            let summaries: [JSONValue] = recovered
                ? [["id": 100, "method": "GET", "status": 200, "host": "else.test", "path": "/recent"]] : rows
            let events = summaries.filter { ($0["id"]?.intValue ?? 0) > after }
            var page: [String: JSONValue] = [
                "paused": false, "inspect_json": false, "details_enabled": .bool(active), "events": .array(events),
                "cleared_through": 0, "large_bodies": true, "advanced_matchers": true, "body_limit_kib": 5120,
                "memory_mib": 16, "pinned_ids": pinned ? [2] : [], "mocks": []
            ]
            if applied != nil {
                page["mocks"] = [["rule_id": "qa", "host": "demo.test", "path": "/cart", "method": "POST",
                                  "status": 529, "hits": 0, "enabled": .bool(enabled), "active": .bool(enabled)]]
            }
            if active {
                page["capture_id"] = .string(captureID)
                page["retained_bytes"] = .int(Int64(response.utf8.count))
                page["details_ids"] = recovered ? [2] : [1, 2]
                if recovered { page["retained_events"] = .array(rows) }
                page["curl_host"] = "demo.test"
                page["curl_hosts"] = ["demo.test", "sample.test"]
                page["curl_seconds"] = 120
                page["curl_ids"] = [1, 2]
                if pending {
                    page["details_ids"] = []
                    page["curl_ids"] = []
                    page["pending_ids"] = [2]
                }
            }
            onTrace?(&page)
            return .report("fixture", data: .object(page))
        case "network_capture":
            capture = args
            active = args["enabled"] == true
        case "network_details":
            guard active, let id = args["id"]?.intValue else { return .error("No details") }
            reads.append(id)
            return .report("fixture", data: exchange(id))
        case "network_pin":
            precondition(args["id"] == 2 && args["pinned"] == .bool(!pinned))
            pinned.toggle()
        case "mock_set":
            if let value = args["enabled"]?.boolValue {
                precondition(args.count == 2 && args["rule_id"] == "qa")
                enabled = value
            } else { applied = args }
        case "mock_clear":
            precondition(args["rule_id"] == "qa")
            applied = nil
        default: return .error("Unexpected tool " + name)
        }
        return .report("ok", data: ["success": true])
    }
}

@main struct PanelTests {
    static let output = URL(fileURLWithPath: CommandLine.arguments[1])

    static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    static func snapshot(_ view: NSView, name: String) throws {
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name + ".png"))
    }

    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        try await retained()
        try await search()
        try await archive()
        try await saveArchive()
        try complexity()
        for bytes in [5_242_881, 246_212, 300_270, 5_242_880, 1024] { try await inspect(bytes) }
    }

    static func retained() async throws {
        var history = NetworkTraceWindow(capacity: 2)
        let page: JSONValue = [
            "cleared_through": 3, "events": [["id": 100], ["id": 101]],
            "retained_events": [["id": 2], ["id": 4], ["id": 5, "shape": "old"], ["id": 5], ["id": 100]],
            "marks": ["5": ["note": "retrieved"]]
        ]
        history.consume(page)
        let rows = history.panelEvents(page, retained: [2, 5, 100])
        precondition(rows.compactMap { $0["id"]?.intValue } == [5, 100, 101])
        precondition(rows[0]["shape"] == nil && rows[0]["note"] == "retrieved")
        precondition(history.cursor == 101 && history.events.count == 2 && history.evicted == 0)
        precondition(history.panelEvents(page, retained: []) == history.events)
        let find = NetworkFindState()
        let input = NetworkFindState.Input(peer: "test-1", cursor: 101, marks: nil, detailIDs: [5],
            host: "demo.test", criteria: .init(), search: .init(text: "sample_999", fields: [.responseBody]), allRows: false)
        await find.evaluate(input, rows: rows, session: InspectorSession(bytes: 1024))
        precondition(find.results.map(\.eventID) == [5])
        print("PASS late opening restores only live exchanges, deduplicates, respects clear, marks and search, preserves paging")
    }

    static func search() async throws {
        let session = InspectorSession(bytes: 300_270)
        precondition(NetworkTiming.breakdown(session.rows[0]) == "Throttle 1500 ms · Other 340 ms")
        precondition(NetworkTiming.breakdown(["mock_delay_ms": 380]) == "Mock 380 ms")
        let find = NetworkFindState()
        let rows: [JSONValue] = (2...32).map { id in ["id": .int(Int64(id)), "method": "POST", "status": 529] }
        func query(_ count: Int64, _ search: NetworkSearch) -> NetworkFindState.Input {
            .init(peer: "test-1", cursor: count, marks: nil, detailIDs: Set(2...count), host: "demo.test",
                  criteria: .init(), search: search, allRows: false)
        }
        let input = query(2, .init(text: "529", fields: [.status]))
        await find.evaluate(input, rows: [rows[0]], session: session)
        precondition(find.requestCount == 1 && find.occurrenceCount == 0 && session.reads.isEmpty)
        precondition(find.results.first?.metadata == [.status] && find.results.first?.hit == nil)
        let body = NetworkSearch(text: "sample_999", fields: [.responseBody])
        await find.evaluate(query(31, body), rows: Array(rows.dropLast()), session: session)
        precondition(find.occurrenceCount == 30 && session.reads.count == 30)
        await find.evaluate(query(32, body), rows: rows, session: session)
        precondition(find.occurrenceCount == 31 && session.reads.count == 31)
        find.trim([2])
        precondition(find.results.map(\.eventID) == [2])
        find.erase()
        precondition(find.results.isEmpty)
        print("PASS metadata-only count, body search, incremental reads, eviction, cleanup")
    }

    static func archive() async throws {
        let session = InspectorSession(bytes: 246_212)
        var event = session.rows[0].objectValue!
        event["request_bytes"] = 9068
        let before = session.exchange(2)
        session.response = session.response.replacingOccurrences(of: "sample_999", with: "edited_555")
        let after = session.exchange(2)
        let diff = NetworkArchive.compare(before, after)
        precondition(diff["differences"]?.arrayValue?.first?["path"] == "$.response.body.end")
        let summary = try NetworkHARFile.entries(NetworkHARFile.encode([.object(event)], details: [:]))[0]
        precondition(summary["request"]?["bodySize"] == 9068 && summary["request"]?["postData"] == nil)
        let encoded = try NetworkHARFile.encode([.object(event)], details: [2: before])
        let entries = try NetworkHARFile.entries(encoded)
        precondition(entries[0]["request"]?["bodySize"] == 9068)
        precondition(entries[0]["request"]?["postData"]?["text"] == .string(session.request))
        precondition(entries[0]["response"]?["content"]?["text"] == before["response"]?["body"])
        let panel = NSPanel(contentRect: NSRect(x: -20_000, y: -20_000, width: 590, height: 520),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        func render<Content: View>(_ body: Content, _ target: String, _ image: String) async throws {
            let view = NSHostingView(rootView: body.padding().frame(width: 590, height: 520)
                .background(VolyTheme.panel).environment(\.colorScheme, .dark))
            panel.contentView = view
            try await Task.sleep(for: .milliseconds(500))
            try snapshot(view, name: image)
            precondition(descendants(view).compactMap { $0 as? NSTextView }.contains { $0.string.contains(target) })
        }
        try await render(VStack { NetworkHARReader(entries: entries) }, "9068", "har")
        try await render(NetworkBodyView(raw: String(decoding: diff.encoded(), as: UTF8.self)),
                         "$.response.body.end", "compare")
        let seam = String(repeating: "a", count: 8191) + "🫶" + "ç"
        let match = NetworkTextMatch(range: (seam as NSString).range(of: "🫶"))
        try await render(NetworkBodyView(raw: seam, jump: match), "🫶", "unicode-seam")
        let first = descendants(panel.contentView!).compactMap { $0 as? NSTextView }.first!
        precondition((first.string as NSString).substring(with: first.selectedRange()) == "🫶")
        print("PASS summary and detailed HAR in memory, offline HAR view, body diff view, Unicode page boundary")
    }

    static func saveArchive() async throws {
        // Use only synthetic fixture values. A refused export must not replace
        // a previous file, even when the capture changes during the last read.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = InspectorSession(bytes: 300_270)
        let rows: [JSONValue] = [["id": 1], session.rows[0]]
        func save(detailed: Bool) async throws {
            try await NetworkHARFile.save(rows, detailed: detailed, source: "test-1", session: session, to: url)
        }
        try await save(detailed: false)
        let summary = try Data(contentsOf: url)
        precondition(session.cursors.isEmpty && session.reads.isEmpty)
        for mode in ["erased", "evicted", "paused", "cleared", "restarted", "peer", "cancel"] {
            session.state.activePeerID = "test-1"
            session.cursors = []
            session.reads = []
            session.onTrace = { [weak session] page in
                guard session?.cursors.count == 2 else { return }
                switch mode {
                case "erased": page["details_enabled"] = false
                case "evicted": page["details_ids"] = [2]
                case "paused": page["paused"] = true
                case "cleared": page["cleared_through"] = 1
                case "restarted": page["capture_id"] = "other"
                case "peer": session?.state.activePeerID = "test-2"
                default: withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            do {
                try await Task { @MainActor in try await save(detailed: true) }.value
                preconditionFailure("HAR should have been refused for " + mode)
            } catch is InspectorError { precondition(mode != "cancel") }
            catch is CancellationError { precondition(mode == "cancel") }
            let unchanged = try Data(contentsOf: url)
            precondition(session.cursors.count == 2 && session.reads == [1, 2] && unchanged == summary)
        }
        session.onTrace = nil
        try await save(detailed: true)
        let saved = try NetworkHARFile.entries(Data(contentsOf: url))
        precondition(saved.count == 2 && saved[1]["response"]?["content"]?["text"] == .string(session.response))
        print("PASS atomic HAR save, no overwrite after erase, eviction, pause, clear, restart, peer change or cancellation")
    }

    static func complexity() throws {
        let wide = Data(("[" + String(repeating: "0,", count: 200_000) + "0]").utf8)
        let deep = Data((String(repeating: "[", count: 129) + "\"" + String(repeating: "x", count: 133_000)
                         + "\"" + String(repeating: "]", count: 129)).utf8)
        for data in [wide, deep] {
            precondition(NetworkJSONCheck.problem(data) == NetworkJSONCheck.complexity)
            do {
                _ = try NetworkHARFile.entries(data)
                preconditionFailure("Invalid import")
            } catch let error as InspectorError {
                precondition(error.humanDescription.contains("200,000"))
            }
        }
        precondition(NetworkJSONCheck.problem(Data(#"{"ok":true}"#.utf8)) == nil)
        print("PASS large mock and HAR complexity limits for 200,001 items and 129 levels")
    }

    static func residentMiB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS)
        return Double(info.resident_size) / 1_048_576
    }

    static func inspect(_ bytes: Int) async throws {
        let frame = NSRect(x: -20_000, y: -20_000, width: 440, height: 840)
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        let session = InspectorSession(bytes: bytes)
        session.recovered = bytes == 246_212
        session.pinned = session.recovered
        session.pending = bytes == 1024
        let view = NSHostingView(rootView: NetworkPanel(session: session,
            page: Binding(get: { session.page }, set: { session.page = $0 }))
            .frame(width: frame.width, height: frame.height).font(VolyTheme.body)
            .foregroundStyle(VolyTheme.text).background(VolyTheme.panel).environment(\.colorScheme, .dark))
        panel.contentView = view
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        func editors() -> [NSTextView] {
            descendants(view).compactMap { $0 as? NSTextView }.filter { !$0.isFieldEditor }
        }
        func selected(_ editable: Bool) -> NSTextView? {
            editors().first { text in
                text.isEditable == editable && (text.string as NSString).substring(with: text.selectedRange()) == "sample_999"
            }
        }
        func click(_ x: CGFloat, _ y: CGFloat) {
            let point = view.convert(NSPoint(x: x, y: y), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)!)
            }
        }
        func input(_ value: String, in index: Int) {
            let field = descendants(view).compactMap { $0 as? NSTextField }[index]
            if let text = field.currentEditor() as? NSTextView {
                text.insertText(value, replacementRange: NSRange(location: 0, length: text.string.utf16.count))
            } else {
                field.stringValue = value
                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
            }
        }
        func wait(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }
        func until(_ label: String, _ success: () -> Bool) async throws {
            for _ in 0..<600 { if success() { return }; try await wait(5) }
            try snapshot(view, name: "failure")
            throw InspectorError.unavailable("Panel assertion failed at " + label)
        }
        func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
        try await wait(550)
        if bytes == 1024 {
            click(90, 237)
            try await wait(200)
            precondition(session.reads.isEmpty)
            try snapshot(view, name: "filtering")
            session.pending = false
            try await until("filtered response") { editors().contains { $0.string.contains("sample_999") } }
            click(387, 579)
            try await until("first capture draft") { editors().contains { $0.isEditable && $0.string.contains("sample_999") } }
            session.captureID = "second"
            try await until("replaced session draft cleared") { editors().contains { $0.isEditable && $0.string == "{}" } }
            print("PASS pending summary loads on refresh, same-host capture replacement clears old draft")
            return
        }
        if bytes == 5_242_881 {
            session.omitted = true
            _ = panel.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.shift, .command], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "F",
                isARepeat: false, keyCode: 3)!)
            try await wait(180)
            input("529", in: 1)
            try await wait(450)
            try snapshot(view, name: "metadata")
            click(416, 182)
            try await wait(220)
            click(90, 237)
            try await wait(500)
            try snapshot(view, name: "omitted-response")
            click(387, 579)
            try await until("omitted draft") { editors().contains { $0.isEditable && $0.string.isEmpty } }
            try await wait(280)
            try snapshot(view, name: "omitted-draft")
            click(366, 665)
            try await wait(130)
            precondition(session.applied == nil)
            click(84, 453) // Only a deliberate choice should allow sending an empty response.
            try await wait(170)
            click(366, 639)
            try await until("explicit empty response") { session.applied?["body"] == "" }
            print("PASS oversized capture requires an explicit choice before applying an empty mock")
            return
        }
        if bytes == 300_270 {
            click(210, 19)
            try await wait(500)
            guard let pop = NSApp.windows.first(where: {
                $0 != panel && $0.isVisible && $0.contentView.map { descendants($0).contains(where: { $0 is NSTextField }) } == true
            }), let content = pop.contentView else { throw InspectorError.unavailable("No capture options") }
            try snapshot(content, name: "capture")
            let fields = descendants(content).compactMap { $0 as? NSTextField }
            precondition(fields.first?.stringValue == "demo.test, sample.test")
            fields[4].stringValue = "23"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: fields[4])
            try await wait(180)
            let origin = content.convert(NSPoint(x: 294, y: content.isFlipped ? 425 : content.bounds.height - 425), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                pop.sendEvent(NSEvent.mouseEvent(with: kind, location: origin, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: pop.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)!)
            }
            try await until("start capture") { session.capture != nil }
            precondition(session.capture == ["enabled": true, "hosts": ["demo.test", "sample.test"],
                                            "ttl_seconds": 60, "capacity": 64, "per_host_capacity": 23,
                                            "memory_mib": 16, "body_limit_kib": 5120])
            try await wait(250)
            print("PASS exact allowlist, per-host history and body limit controls")
        }
        let baseline = residentMiB()
        var peak = baseline
        var previous = now(), longest = 0.0
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                let time = now()
                peak = max(peak, residentMiB())
                longest = max(longest, time - previous)
                previous = time
                try? await wait(10)
            }
        }
        defer { heartbeat.cancel() }

        let start = now()
        click(90, session.recovered ? 282 : 237) // recovered row below the newest summary
        try await until("response") { editors().contains { $0.string.contains("İstanbul 🫶") } }
        let render = now() - start
        try await wait(200)
        click(43, 579) // Request tab
        try await until("request") { editors().contains { $0.string.contains("pattern_03") } }
        click(122, 579) // Response tab
        try await until("return to response") { editors().contains { $0.string.contains("İstanbul 🫶") } }
        if session.recovered {
            click(302, 550)
            try await until("unpin") { !session.pinned }
            try await wait(150)
            precondition(session.cursors.first == 0 && session.cursors.dropFirst().allSatisfy { $0 == 100 })
        }
        click(302, 550)
        try await until("pin") { session.pinned }
        try await until("pretty") { editors().contains { $0.string.hasPrefix("{\n") } }
        click(100, 634)
        try await until("raw") { editors().contains { $0.string.hasPrefix("{\"payload\"") } }
        click(46, 634)
        try await until("pretty again") { editors().contains { $0.string.hasPrefix("{\n") } }
        click(297, 634)
        try await wait(160)
        input("$.end", in: 1)
        try await wait(100)
        click(367, 634)
        try await until("JSONPath") { editors().contains { $0.string == "\"sample_999\"" } }
        click(407, 634)
        try await wait(150)
        _ = panel.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.option, .command], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: 3)!)
        try await wait(140)
        input("sample_999", in: 1)
        try await until("last response field") { selected(false) != nil }
        try snapshot(view, name: "response-\(bytes)")
        let draftStart = now()
        previous = draftStart
        click(387, 579) // Create mock
        try await until("mock editor") { editors().contains { $0.isEditable && $0.string.contains("İstanbul 🫶") } }
        let draft = now() - draftStart
        try await wait(150)
        click(91, 455) // Find in mock
        try await wait(80)
        input("sample_999", in: 3)
        try await until("last editor field") { selected(true) != nil }
        let editor = selected(true)!
        editor.insertText("edited_555", replacementRange: editor.selectedRange())
        try await wait(550) // allow debounced JSON validation
        try snapshot(view, name: "editor-\(bytes)")
        if bytes == 300_270 {
            input("other.test", in: 0)
            try await wait(180)
            click(366, 730)
            try await wait(140)
            precondition(session.applied == nil)
            input("demo.test", in: 0)
            try await wait(160)
        }
        let applyStart = now()
        previous = applyStart
        click(366, 730) // Apply response
        try await until("apply") { session.applied != nil }
        let apply = now() - applyStart
        heartbeat.cancel()
        do {
            let expected = session.response.replacingOccurrences(of: "sample_999", with: "edited_555")
            precondition(session.applied?["body"]?.stringValue?.utf8.elementsEqual(expected.utf8) == true)
        }
        precondition(session.applied?["status"] == 529 && session.applied?["from_id"] == 2)
        precondition(session.applied?["query_params"]?["store"] == "34")
        precondition(session.applied?["query_params"]?.objectValue?.count == (bytes == 300_270 ? 28 : 1))
        precondition(session.applied?["response_headers"] == ["Content-Type": "application/json"])
        try await wait(300)
        click(376, 228)
        try await until("disable") { !session.enabled }
        try await wait(180)
        click(376, 228)
        try await until("enable") { session.enabled }
        try await wait(180)
        click(406, 228)
        try await until("remove") { session.applied == nil }
        if bytes == 300_270 {
            try await wait(250)
            click(380, 77)
            try await until("stop and erase") { session.capture?["enabled"] == false }
        } else { session.active = false }
        try await until("expired draft erased") { editors().contains { $0.isEditable && $0.string == "{}" } }
        print("PASS \(bytes) B · Request / Response / pin / Pretty / Raw / JSONPath / tail search / edit / apply / disable / enable / remove / expire")
        print(String(format: "first text %.1f ms, editor %.1f ms, apply %.1f ms, max heartbeat interval %.1f ms",
                     render, draft, apply, longest))
        try await wait(380)
        print(String(format: "Panel process RSS MiB before %.1f, sampled peak %.1f, after erase %.1f",
                     baseline, peak, residentMiB()))
    }
}
