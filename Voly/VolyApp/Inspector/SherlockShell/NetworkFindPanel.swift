import AppKit
import SwiftUI
import VolyHost

/// A metadata match opens the corresponding message without fabricating a text range.
nonisolated struct NetworkFindResult: Hashable, Sendable {
    let eventID: Int64
    let hit: NetworkHit?
    let metadata: [NetworkField]
}

/// A search only borrows exchanges during the active, host-specific capture.
/// Only rows from the retained summary window can be returned to the table.
@MainActor @Observable
final class NetworkFindState {
    struct Input: Hashable {
        let peer: String?
        let cursor: Int64
        let marks: JSONValue?
        let detailIDs: Set<Int64>
        let host: String?
        let criteria: NetworkFilter
        let search: NetworkSearch?
        let allRows: Bool
        var windowCount: Int = 0
        var shapeEnabled = false
        var captureID: String?
    }

    var open = false
    var options = NetworkSearch(text: "")
    var allRows = false
    var current: NetworkFindResult?
    var jumpRevision = 0
    var focusRevision = 0
    var issue: String?
    var searchIssue: String?
    var busy = false
    var truncated = false
    var results: [NetworkFindResult] = []
    var filteredRows: [JSONValue] = []
    var applied: NetworkFilter?
    var pendingMove: Int?
    // Cache decisions and short, filtered snippets, never full message bodies.
    // New traffic should not download the previous 200 exchanges on every poll.
    @ObservationIgnored private var cache: [Int64: NetworkScan.Row] = [:]
    @ObservationIgnored private var cachedInput: Input?
    @ObservationIgnored private var generation = 0

    var requested: NetworkSearch? { open && !options.text.isEmpty ? options : nil }
    var index: Int? { current.flatMap { results.firstIndex(of: $0) } }
    var occurrenceCount: Int { results.lazy.filter { $0.hit != nil }.count }
    var requestCount: Int { Set(results.map(\.eventID)).count }

    func invalidateRows() {
        generation += 1
        busy = false
        resetSearch()
        applied = nil
        filteredRows = []
    }

    func resetSearch() {
        current = nil
        results = []
        searchIssue = nil
        pendingMove = nil
        truncated = false
    }

    func erase() {
        invalidateRows()
        cache.removeAll()
        cachedInput = nil
    }

    func trim(_ valid: Set<Int64>) {
        let removed = Set(cache.keys).union(cachedInput?.detailIDs ?? []).subtracting(valid)
        guard !removed.isEmpty else { return }
        generation += 1
        cache = cache.filter { valid.contains($0.key) }
        results.removeAll { removed.contains($0.eventID) }
        if let current, removed.contains(current.eventID) { self.current = nil }
        if applied?.usesExchange == true { applied = nil; filteredRows = [] }
    }

    func evaluate(_ input: Input, rows: [JSONValue], session: InspectorSession) async {
        generation += 1
        let ticket = generation
        let changed = input.criteria != applied
        issue = nil
        searchIssue = nil
        if changed { filteredRows = []; applied = nil }
        let changedSearch = input.search != cachedInput?.search
        if changedSearch || input.criteria != cachedInput?.criteria || input.peer != cachedInput?.peer ||
            input.host != cachedInput?.host || input.captureID != cachedInput?.captureID || input.marks != cachedInput?.marks ||
            input.allRows != cachedInput?.allRows || input.shapeEnabled != cachedInput?.shapeEnabled {
            cache.removeAll()
        }
        cachedInput = input
        guard input.search != nil || !input.criteria.isEmpty else {
            busy = false
            resetSearch()
            return
        }
        busy = true
        defer { if ticket == generation { busy = false } }
        do {
            if changed || changedSearch { try await Task.sleep(for: .milliseconds(100)) }
            let scan = try NetworkScan(input)
            let detailIDs = scan.needsDetails && input.host != nil ? input.detailIDs : []
            let summaries = try await scan.summaries(rows, excluding: detailIDs)
            let captured = rows.filter { detailIDs.contains($0["id"]?.intValue ?? -1) }
            for attempt in 0..<6 {
                try Task.checkCancellation()
                guard session.state.activePeerID == input.peer, generation == ticket else { return }
                var waiting = false
                var missing = 0
                var resultsByID = summaries
                var retained = 0
                for row in captured.reversed() {
                    guard let id = row["id"]?.intValue else { continue }
                    if let old = cache[id] {
                        resultsByID[id] = old
                        retained += old.hits.count
                        continue
                    }
                    try Task.checkCancellation()
                    var item: JSONValue?
                    do {
                        item = try await load(id, session: session, metadataOnly: scan.metadataOnly)
                    } catch { try Task.checkCancellation() }
                    guard generation == ticket, session.state.activePeerID == input.peer else { return }
                    let pending = item?["response"]?["pending"] == true
                    waiting = waiting || pending
                    if item == nil { missing += 1 }
                    let result = try await scan.detail(row, exchange: item, limit: max(0, NetworkScan.maxHits + 1 - retained))
                    try Task.checkCancellation()
                    guard generation == ticket, session.state.activePeerID == input.peer else { return }
                    resultsByID[id] = result
                    if item != nil && !pending && !result.limited && retained + result.hits.count <= NetworkScan.maxHits {
                        cache[id] = result
                    }
                    retained += result.hits.count
                }
                if !input.criteria.isEmpty {
                    filteredRows = rows.filter { resultsByID[$0["id"]?.intValue ?? -1]?.matches == true }
                }
                applied = input.criteria
                searchIssue = scan.invalidSearch
                issue = missing > 0 ? "\(missing) captured exchanges unavailable. Try a fresh capture." : nil
                var hits: [NetworkFindResult] = []
                for row in rows.reversed() {
                    guard let outcome = resultsByID[row["id"]?.intValue ?? -1] else { continue }
                    hits.append(contentsOf: outcome.hits)
                    if hits.count > NetworkScan.maxHits { break }
                }
                results = Array(hits.prefix(NetworkScan.maxHits))
                truncated = hits.count > NetworkScan.maxHits
                if let current, !results.contains(current) { self.current = nil }
                busy = false
                if !waiting || attempt == 5 { break }
                try await Task.sleep(for: .milliseconds(500 * (attempt + 1)))
            }
        } catch {
            guard !Task.isCancelled, generation == ticket else { return }
            resetSearch()
            issue = error.localizedDescription
            applied = nil
            filteredRows = []
        }
    }

    private func load(_ id: Int64, session: InspectorSession, metadataOnly: Bool) async throws -> JSONValue? {
        #if DEBUG
        if UIPreviewRenderer.active { return NetworkExchangeView.example }
        #endif
        var args: [String: JSONValue] = ["id": .int(id)]
        if metadataOnly { args["metadata_only"] = true }
        let value = try await session.runInspectorTool("network_details", args)
        try Task.checkCancellation()
        guard let item = value.structuredContent, item["id"]?.intValue == id else { return nil }
        return item
    }
}

/// Scan the summary list in one background pass and release each detailed
/// exchange as soon as its matches are known. Only active captures require IPC.
nonisolated private struct NetworkScan: Sendable {
    static let maxHits = 1000

    struct Row: Sendable {
        var matches: Bool
        var hits: [NetworkFindResult] = []
        var limited = false
    }

    let engine: NetworkFilterEngine
    let search: NetworkSearchEngine?
    let invalidSearch: String?
    let allRows: Bool
    let needsDetails: Bool
    let metadataOnly: Bool

    init(_ input: NetworkFindState.Input) throws {
        let filter = input.criteria
        engine = try NetworkFilterEngine(filter)
        allRows = input.allRows
        do {
            search = try input.search.map(NetworkSearchEngine.init)
            invalidSearch = nil
        } catch {
            search = nil
            invalidSearch = error.localizedDescription
        }
        var fields = Set(filter.rules.filter(\.enabled).map(\.field))
        for query in [input.search, filter.find].compactMap({ $0 }) {
            fields.formUnion(query.fields.isEmpty ? Set(NetworkField.searchable) : query.fields)
        }
        needsDetails = filter.usesExchange || fields.contains(where: { $0.requiresDetails || $0 == .url })
        metadataOnly = fields.isDisjoint(with: [.requestBody, .responseBody, .operation])
    }

    private func evaluate(_ event: JSONValue, exchange: JSONValue?, limit: Int) throws -> Row {
        try Task.checkCancellation()
        var row = Row(matches: engine.matches(event, exchange: exchange))
        guard !engine.timedOut else { throw NetworkFilterError("Filter timed out. Simplify the pattern.") }
        guard allRows || row.matches, let search, let id = event["id"]?.intValue else { return row }
        guard limit > 0 else { row.limited = true; return row }
        let fields = search.metadataFields(event)
        let text = search.hits(event, exchange: exchange, limit: limit)
        guard !search.timedOut else { throw NetworkFilterError("Search timed out. Simplify the pattern.") }
        row.hits = text.map { .init(eventID: id, hit: $0, metadata: fields) }
        if text.isEmpty, !fields.isEmpty { row.hits = [.init(eventID: id, hit: nil, metadata: fields)] }
        row.limited = row.hits.count == limit
        return row
    }

    func summaries(_ rows: [JSONValue], excluding ids: Set<Int64>) async throws -> [Int64: Row] {
        let task = Task.detached(priority: .userInitiated) {
            var summaries: [Int64: Row] = [:]
            var remaining = Self.maxHits + 1
            for row in rows.reversed() {
                guard let id = row["id"]?.intValue, !ids.contains(id) else { continue }
                let result = try evaluate(row, exchange: nil, limit: remaining)
                summaries[id] = result
                remaining -= result.hits.count
            }
            return summaries
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func detail(_ row: JSONValue, exchange: JSONValue?, limit: Int) async throws -> Row {
        let task = Task.detached(priority: .userInitiated) {
            try evaluate(row, exchange: exchange, limit: limit)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

struct NetworkFindBar: View {
    @Bindable var state: NetworkFindState
    let filtered: Bool
    let captured: Int
    let showingDetails: Bool
    let move: (Int) -> Void
    let back: () -> Void
    let close: () -> Void
    let capture: () -> Void
    var keepMatches: (() -> Void)? = nil
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(VolyTheme.dim)
                    TextField("Find in traffic", text: $state.options.text).textFieldStyle(.plain)
                        .focused($focused).onSubmit { move(1) }
                    if !state.options.text.isEmpty {
                        Button { state.options.text = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help("Clear search")
                    }
                }.volyField()
                Button { state.options.caseSensitive.toggle() } label: {
                    Text("Aa").font(.system(size: 11, weight: .medium))
                }.buttonStyle(VolyIconButtonStyle(isOn: state.options.caseSensitive)).help("Match case")
                Button { state.options.wholeWord.toggle() } label: {
                    Image(systemName: "textformat.abc")
                }.buttonStyle(VolyIconButtonStyle(isOn: state.options.wholeWord)).help("Whole words")
                Button { move(-1) } label: { Image(systemName: "chevron.up") }
                    .background(NetworkShiftShortcut(key: "g") { move(-1) }).help("Previous match ⇧⌘G")
                    .disabled(state.results.isEmpty)
                Button { move(1) } label: { Image(systemName: "chevron.down") }
                    .keyboardShortcut("g", modifiers: .command).help("Next match ⌘G")
                    .disabled(state.results.isEmpty)
                Button(action: close) { Image(systemName: "xmark") }.help("Close search")
            }
            HStack(spacing: 8) {
                scopes
                Menu {
                    Picker("Pattern", selection: $state.options.mode) {
                        Text("Text").tag(NetworkOperator.contains)
                        Text("Wildcard").tag(NetworkOperator.wildcard)
                        Text("Regex").tag(NetworkOperator.regex)
                    }
                } label: {
                    Text(state.options.mode == .contains ? "Text" : state.options.mode.title)
                }.menuStyle(.borderlessButton).fixedSize()
                if filtered {
                    Button(state.allRows ? "All traffic" : "Filtered") { state.allRows.toggle() }
                        .help("Switch between filtered requests and all traffic")
                }
                Spacer(minLength: 0)
                if let keepMatches, !state.options.text.isEmpty, state.searchIssue == nil {
                    Button(action: keepMatches) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Filter to matching requests")
                    .help("Keep matching requests as a filter. Use the bookmark to save it for later.")
                    .disabled(state.busy)
                }
                if state.busy {
                    ProgressView().controlSize(.mini)
                } else if showingDetails {
                    Button("Results") { back() }.buttonStyle(.link)
                }
                Text(count).monospacedDigit().foregroundStyle(VolyTheme.dim).lineLimit(1).fixedSize()
                    .help("\(state.requestCount) requests · \(state.occurrenceCount) text occurrences")
            }.font(VolyTheme.small)
            if let problem = state.searchIssue {
                Text(problem).font(VolyTheme.small).foregroundStyle(VolyTheme.warning).lineLimit(2)
            } else if captured == 0 && (state.options.fields.isEmpty || !state.options.fields.isSubset(of: [.url, .method, .status])) {
                HStack {
                    Text("Capture details to search headers and bodies.").foregroundStyle(VolyTheme.dim)
                    Spacer()
                    Button("Capture…", action: capture)
                }.font(VolyTheme.small)
            } else if state.truncated {
                Text("First 1,000 matches shown. Narrow your search for more.").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
            }
        }
        .onAppear { focused = true }
        .onChange(of: state.focusRevision) { focused = true }
        .onExitCommand(perform: close)
    }

    private var count: String {
        if let index = state.index { return "\(index + 1) / \(state.results.count)" }
        if state.options.text.isEmpty { return "\(captured) captured" }
        return "\(state.requestCount) req · \(state.occurrenceCount) text"
    }

    private var scopes: some View {
        Menu {
            Button("All fields") { state.options.fields = [] }
            Button("Request only") { state.options.fields = [.method, .url, .query, .requestHeaders, .requestBody, .operation] }
            Button("Response only") { state.options.fields = [.status, .responseHeaders, .responseBody] }
            Divider()
            ForEach(NetworkField.searchable) { field in
                Button {
                    if state.options.fields.contains(field) { state.options.fields.remove(field) }
                    else { state.options.fields.insert(field) }
                    if state.options.fields.count == NetworkField.searchable.count { state.options.fields.removeAll() }
                } label: {
                    if state.options.fields.contains(field) { Label(field.title, systemImage: "checkmark") }
                    else { Text(field.title) }
                }
            }
        } label: {
            let fields = state.options.fields
            Text(fields.isEmpty ? "All fields" : fields.count == 1 ? fields.first?.title ?? "" : "\(fields.count) fields")
        }.menuStyle(.borderlessButton).fixedSize().help("Choose which parts of requests and responses to search")
    }
}

struct NetworkFindResults: View {
    let hits: [NetworkFindResult]
    let rows: [JSONValue]
    let current: NetworkFindResult?
    let busy: Bool
    let select: (NetworkFindResult) -> Void

    var body: some View {
        let byID = Dictionary(rows.compactMap { row in row["id"]?.intValue.map { ($0,row) } }, uniquingKeysWith: { _,last in last })
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if hits.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "text.magnifyingglass").font(.title2)
                            Text(busy ? "Searching…" : "No matches").font(VolyTheme.title)
                            Text("Try another field or change the filters.").font(VolyTheme.small)
                        }.foregroundStyle(VolyTheme.dim).padding(.top, 20).frame(maxWidth: .infinity)
                    }
                    ForEach(hits.indices, id: \.self) { i in
                        let hit = hits[i]
                        if i == 0 || hits[i-1].eventID != hit.eventID, let event = byID[hit.eventID] {
                            HStack(spacing: 6) {
                                Text("#\(hit.eventID)").foregroundStyle(VolyTheme.dim)
                                Text(NetworkAnalysis.route(event)).truncationMode(.middle)
                                Spacer()
                                Text(String(event["status"]?.intValue ?? 0)).foregroundStyle(VolyTheme.selection)
                            }.font(VolyTheme.code(10.5)).lineLimit(1).padding(.top, 6).padding(.horizontal, 5)
                        }
                        Button { select(hit) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    if let text = hit.hit {
                                        Image(systemName: [.responseBody,.responseHeaders].contains(text.field) ? "arrow.down.left" : "arrow.up.right")
                                        Text(text.field.title)
                                        if text.isName { Text("· Name") }
                                    }
                                    if !hit.metadata.isEmpty {
                                        Text(hit.metadata.map(\.title).joined(separator: ", "))
                                            .foregroundStyle(VolyTheme.warning)
                                    }
                                    Spacer()
                                    Text("\(i + 1)").monospacedDigit()
                                    Image(systemName: "chevron.right")
                                }.font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                                if let text = hit.hit {
                                    Text(highlighted(text)).font(VolyTheme.code(11)).lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    Text("Metadata match").foregroundStyle(VolyTheme.dim).font(VolyTheme.small)
                                }
                            }.padding(8).contentShape(Rectangle())
                                .background(hit == current ? VolyTheme.selection.opacity(0.18) : VolyTheme.card,
                                            in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain).id(hit)
                    }
                }
            }.onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
            .onChange(of: current) { if let current { proxy.scrollTo(current, anchor: .center) } }
        }
    }

    private func highlighted(_ hit: NetworkHit) -> AttributedString {
        var text = AttributedString(hit.snippet)
        if let range = Range(hit.snippetRange, in: hit.snippet),
           let selection = Range(range, in: text) {
            text[selection].backgroundColor = Color.yellow.opacity(0.88)
            text[selection].foregroundColor = Color.black
        }
        return text
    }
}
