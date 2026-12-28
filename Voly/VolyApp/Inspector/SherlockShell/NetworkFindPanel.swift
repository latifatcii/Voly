import AppKit
import SwiftUI
import VolyHost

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
    }

    var open = false
    var options = NetworkSearch(text: "")
    var allRows = false
    var current: NetworkHit?
    var jumpRevision = 0
    var focusRevision = 0
    var issue: String?
    var searchIssue: String?
    var busy = false
    var truncated = false
    var results: [NetworkHit] = []
    var filteredRows: [JSONValue] = []
    var applied: NetworkFilter?
    var pendingMove: Int?
    @ObservationIgnored private var cache: [Int64: JSONValue] = [:]
    @ObservationIgnored private var generation = 0

    var requested: NetworkSearch? { open && !options.text.isEmpty ? options : nil }
    var index: Int? { current.flatMap { results.firstIndex(of: $0) } }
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
    }

    func trim(_ valid: Set<Int64>) {
        let removed = Set(cache.keys).subtracting(valid)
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
        let wantsDetails = input.criteria.usesExchange || input.search != nil
        if !wantsDetails { cache.removeAll() }
        guard input.search != nil || !input.criteria.isEmpty else {
            busy = false
            resetSearch()
            return
        }
        busy = true
        defer { if ticket == generation { busy = false } }
        do {
            if changed || input.search != nil { try await Task.sleep(for: .milliseconds(100)) }
            for attempt in 0..<6 {
                try Task.checkCancellation()
                guard session.state.activePeerID == input.peer, generation == ticket else { return }
                var waiting = false
                var missing = 0
                if wantsDetails, input.host != nil {
                    for id in input.detailIDs.sorted(by: >).prefix(20) {
                        if let existing = cache[id], existing["response"]?["pending"] != true { continue }
                        #if DEBUG
                        if UIPreviewRenderer.active {
                            cache[id] = NetworkExchangeView.example
                            continue
                        }
                        #endif
                        do {
                            let value = try await session.runInspectorTool("network_details", ["id": .int(id)])
                            try Task.checkCancellation()
                            guard generation == ticket, session.state.activePeerID == input.peer else { return }
                            guard let item = value.structuredContent, item["id"]?.intValue == id else { missing += 1; continue }
                            cache[id] = item
                            waiting = waiting || item["response"]?["pending"] == true
                        } catch {
                            try Task.checkCancellation()
                            guard ticket == generation else { return }
                            cache[id] = nil
                            missing += 1
                        }
                    }
                }
                guard generation == ticket else { return }
                let entries = cache.filter { input.detailIDs.contains($0.key) }
                let result = try await NetworkResultPage.run(input, rows: rows, details: entries)
                try Task.checkCancellation()
                guard generation == ticket, session.state.activePeerID == input.peer else { return }
                if !input.criteria.isEmpty { filteredRows = result.rows }
                applied = input.criteria
                searchIssue = result.error
                if missing > 0 { issue = "\(missing) captured exchanges unavailable. Try a fresh capture." }
                results = result.hits
                truncated = result.truncated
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
}

/// Keep regex evaluation, large text searches and 5,000-row scans off the main thread.
nonisolated private struct NetworkResultPage: Sendable {
    var rows: [JSONValue] = []
    var hits: [NetworkHit] = []
    var error: String?
    var truncated = false

    static func run(_ input: NetworkFindState.Input, rows: [JSONValue],
                                details: [Int64: JSONValue]) async throws -> Self {
        let work = Task.detached(priority: .userInitiated) {
            var page = Self()
            let engine = try NetworkFilterEngine(input.criteria)
            if input.criteria.isEmpty { page.rows = rows }
            else {
                for row in rows {
                    try Task.checkCancellation()
                    if engine.matches(row, exchange: row["id"]?.intValue.flatMap { details[$0] }) { page.rows.append(row) }
                    if engine.timedOut { throw NetworkFilterError("Filter timed out. Simplify the pattern.") }
                }
            }
            guard let options = input.search else { return page }
            do {
                let search = try NetworkSearchEngine(options)
                let candidates = input.allRows ? rows : page.rows
                let limit = 1000
                for row in candidates.reversed() {
                    try Task.checkCancellation()
                    let exchange = row["id"]?.intValue.flatMap { details[$0] }
                    let found = search.hits(row, exchange: exchange, limit: limit - page.hits.count + 1)
                    guard !search.timedOut else { throw NetworkFilterError("Search timed out. Simplify the pattern.") }
                    page.hits.append(contentsOf: found)
                    if page.hits.count > limit {
                        page.truncated = true
                        page.hits.removeLast()
                        break
                    }
                }
            } catch {
                page.hits.removeAll()
                page.error = error.localizedDescription
            }
            return page
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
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
                    .help("\(state.requestCount) requests · \(state.results.count) occurrences")
            }.font(VolyTheme.small)
            if let problem = state.searchIssue {
                Text(problem).font(VolyTheme.small).foregroundStyle(VolyTheme.warning).lineLimit(2)
            } else if captured == 0 && state.options.fields != [.url] {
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
        return "\(state.results.count) \(state.results.count == 1 ? "match" : "matches")"
    }

    private var scopes: some View {
        Menu {
            Button("All fields") { state.options.fields = [] }
            Button("Request only") { state.options.fields = [.url, .query, .requestHeaders, .requestBody, .operation] }
            Button("Response only") { state.options.fields = [.responseHeaders, .responseBody] }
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
    let hits: [NetworkHit]
    let rows: [JSONValue]
    let current: NetworkHit?
    let busy: Bool
    let select: (NetworkHit) -> Void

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
                                    Image(systemName: [.responseBody,.responseHeaders].contains(hit.field) ? "arrow.down.left" : "arrow.up.right")
                                    Text(hit.field.title)
                                    if hit.isName { Text("· Name") }
                                    Spacer()
                                    Text("\(i + 1)").monospacedDigit()
                                    Image(systemName: "chevron.right")
                                }.font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                                Text(highlighted(hit)).font(VolyTheme.code(11)).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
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
