import AppKit
import SwiftUI
import VolyHost

/// Preserve duplicate names and empty rows while a user is editing. Only a
/// valid set of fields can be converted to an MCP or saved scenario object.
nonisolated struct NetworkFieldList: Codable, Sendable {
    struct Entry: Identifiable, Sendable {
        let id = UUID()
        var name = ""
        var value = ""
    }
    var rows: [Entry] = []

    init(_ fields: [String: String] = [:]) {
        rows = fields.sorted { $0.key < $1.key }.map { Entry(name: $0.key, value: $0.value) }
    }

    init(from decoder: Decoder) throws {
        self.init(try [String: String](from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        try dictionary.encode(to: encoder)
    }

    var dictionary: [String: String] {
        Dictionary(rows.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    var argument: JSONValue { .object(dictionary.mapValues(JSONValue.string)) }

    func problem(header: Bool, mock: Bool, limit: Int = 20) -> String? {
        if rows.count > (mock ? limit : 100) { return "Use up to \(mock ? limit : 100) fields in this section." }
        guard !rows.contains(where: { $0.name.isEmpty }) else { return "Each field needs a name." }
        guard dictionary.count == rows.count else { return "Use each field name once." }
        if (try? NetworkFields.map(argument, headers: header, request: !mock)) == nil {
            return header ? "Use unique, printable headers. Check credentials, reserved fields and size."
                : "Check sensitive fields, control characters and size."
        }
        return nil
    }
}

struct NetworkFieldsEditor: View {
    let title: String
    @Binding var fields: NetworkFieldList
    let header: Bool
    var mock = true
    var limit = 20
    @State private var expanded = false

    // AppKit can commit a focused text field after its row has been removed.
    private func binding(for row: NetworkFieldList.Entry) -> Binding<NetworkFieldList.Entry> {
        Binding(get: {
            fields.rows.first { $0.id == row.id } ?? row
        }, set: { updated in
            guard let index = fields.rows.firstIndex(where: { $0.id == row.id }) else { return }
            fields.rows[index] = updated
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .frame(width: 10).foregroundStyle(VolyTheme.dim)
                        Text(title)
                        Text("\(fields.rows.count)").font(VolyTheme.code(11)).foregroundStyle(VolyTheme.dim)
                    }
                }.buttonStyle(.plain)
                Spacer(minLength: 0)
                Button {
                    fields.rows.append(.init())
                    expanded = true
                } label: {
                    Label("Add", systemImage: "plus")
                }.disabled(mock && fields.rows.count >= limit)
            }
            if expanded {
                if fields.rows.isEmpty {
                    Text(header ? "No additional headers." : "Matches any query string.")
                        .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                }
                ForEach(fields.rows) { row in
                    let field = binding(for: row)
                    HStack(spacing: 5) {
                        TextField(header ? "Header" : "Parameter", text: field.name)
                            .volyField().frame(maxWidth: 142)
                        TextField("Value", text: field.value).volyField()
                        Button {
                            fields.rows.removeAll { $0.id == row.id }
                        } label: {
                            Image(systemName: "minus.circle").foregroundStyle(VolyTheme.dim)
                        }.buttonStyle(.plain).help("Remove field")
                    }
                }
            }
        }
        #if DEBUG
        .onAppear {
            if NetworkPreview.current == .fields || NetworkPreview.current == .edit { expanded = true }
        }
        #endif
    }
}

/// Captured search ranges index the original string in UTF-16, as do AppKit text views.
/// Renew the selection on repeated clicks, even if the selected occurrence didn't change.
nonisolated struct NetworkTextMatch: Equatable, Sendable {
    let range: NSRange
    var revision = 0

    func fits(_ text: String) -> Bool {
        range.location >= 0 && range.length > 0 && range.location <= text.utf16.count - range.length
    }
}

/// Short fields use inline text to preserve the inspector's existing layout.
/// A very long field needs its own scrolling text view to reveal the exact occurrence.
struct NetworkMatchText: View {
    let text: String
    let match: NetworkTextMatch?

    var body: some View {
        if let match, match.fits(text) {
            if text.utf16.count > 96 || text.contains(where: \.isNewline) {
                NetworkCodeView(text: text, json: false, selection: match, accessibilityTitle: "Matched field")
                    .frame(height: 60)
                    .background(VolyTheme.field, in: RoundedRectangle(cornerRadius: 5))
            } else {
                Text(highlighted(match))
            }
        } else {
            Text(verbatim: text)
        }
    }

    private func highlighted(_ match: NetworkTextMatch) -> AttributedString {
        let result = NSMutableAttributedString(string: text)
        result.addAttributes([.backgroundColor: NSColor.systemYellow, .foregroundColor: NSColor.black], range: match.range)
        return AttributedString(result)
    }
}

/// NSTextView eagerly lays out very long lines. Keep it bounded independently
/// of capture size. All offsets (including global search hits) are UTF-16.
nonisolated private struct BodyPage {
    static let length = 8 * 1024
    let range: NSRange
    let text: String
    let number: Int
    let count: Int
    let match: NetworkTextMatch?

    init(_ body: String, page: Int, selected: NetworkTextMatch?, editedRange: NSRange? = nil) {
        let source = body as NSString
        let total = source.length
        count = max(1, (total + Self.length - 1) / Self.length)
        number = min(count - 1, max(0, page))
        func boundary(_ offset: Int) -> Int {
            guard offset > 0, offset < total else { return min(total, offset) }
            // Never split an emoji, combining character or CRLF in the editor.
            return source.rangeOfComposedCharacterSequence(at: offset).location
        }
        let start = boundary(number * Self.length)
        var end = boundary((number + 1) * Self.length)
        // An insertion must not displace the caret or rebuild the field editor.
        if let editedRange, editedRange.location == start, editedRange.length <= Self.length * 2 {
            end = max(end, min(total, editedRange.upperBound))
        }
        // A match can begin on the last UTF-16 code unit of the nominal
        // page even though that grapheme was moved to the next page.
        if let selected, selected.range.location >= start,
           selected.range.location < min(total, (number + 1) * Self.length) {
            // Include a match spanning the page seam without expanding to an
            // unbounded Regex range. Copy still operates on the entire body.
            let limit = min(total, start + 2 * Self.length)
            if NSMaxRange(selected.range) > end {
                let requested = min(NSMaxRange(selected.range), limit)
                end = requested >= total ? total : source.rangeOfComposedCharacterSequence(at: requested - 1).upperBound
            }
            let local = NSRange(location: selected.range.location - start,
                                length: min(end - selected.range.location, selected.range.length))
            match = .init(range: local, revision: selected.revision)
        } else { match = nil }
        range = NSRange(location: start, length: end - start)
        text = count == 1 ? body : source.substring(with: range)
    }
}

private struct BodyPager: View {
    let page: BodyPage
    let move: (Int) -> Void
    var body: some View {
        HStack(spacing: 4) {
            Button { move(0) } label: { Image(systemName: "backward.end") }.disabled(page.number == 0).help("First page")
            Button { move(page.number - 1) } label: { Image(systemName: "chevron.left") }.disabled(page.number == 0).help("Previous page")
            Text("\(page.number + 1)/\(page.count)").font(VolyTheme.code(10.5)).monospacedDigit().fixedSize()
                .help("Long bodies are displayed in pages. Search and copy use the full text.")
            Button { move(page.number + 1) } label: { Image(systemName: "chevron.right") }
                .disabled(page.number + 1 >= page.count).help("Next page")
            Button { move(page.count - 1) } label: { Image(systemName: "forward.end") }
                .disabled(page.number + 1 >= page.count).help("Last page")
        }
    }
}

nonisolated private struct BodyFind: Equatable, Sendable {
    let needle: String
    let text: String

    /// Retain only a bounded list of locations, not a second copy of each match.
    static let maximum = 10_000

    func search() async -> [NSRange] {
        let work = Task.detached(priority: .userInitiated) { occurrences() }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: { work.cancel() }
    }

    private func occurrences() -> [NSRange] {
        guard !needle.isEmpty else { return [] }
        let source = text as NSString
        var ranges: [NSRange] = []
        var next = 0
        while next < source.length && ranges.count < Self.maximum {
            if Task.isCancelled { return [] }
            let match = source.range(of: needle, options: .caseInsensitive,
                                     range: NSRange(location: next, length: source.length - next))
            guard match.location != NSNotFound, match.length > 0 else { break }
            ranges.append(match)
            next = NSMaxRange(match)
        }
        return ranges
    }
}

/// A selectable, wrapping code viewer. Search is local to this view and
/// doesn't use the shared macOS Find pasteboard for captured data.
struct NetworkBodyView: View {
    let raw: String
    var jump: NetworkTextMatch? = nil
    @State private var formatted: String?
    @State private var formatting = false
    @State private var pretty = true
    @State private var searching = false
    @State private var needle = ""
    @State private var path = ""
    @State private var inspectingPath = false
    @State private var pageIndex = 0
    @State private var pathRequest: String?
    @State private var projected: String?
    @State private var invalidPath = false
    @State private var ranges: [NSRange] = []
    @State private var position = 0
    @State private var step = 0
    @State private var indexing = false
    @State private var copied = false
    @FocusState private var focus: Bool
    private var shown: String { projected ?? (pretty ? (formatted ?? raw) : raw) }
    private var search: BodyFind { BodyFind(needle: needle, text: searching ? shown : "") }

    private var selection: NetworkTextMatch? {
        if searching {
            guard !indexing, ranges.indices.contains(position) else { return nil }
            return NetworkTextMatch(range: ranges[position], revision: step)
        }
        return projected == nil && !pretty ? jump : nil
    }

    var body: some View {
        let page = BodyPage(shown, page: pageIndex, selected: selection)
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                if searching {
                    Image(systemName: "magnifyingglass").foregroundStyle(VolyTheme.dim)
                    TextField("Find in body", text: $needle)
                        .textFieldStyle(.plain).focused($focus)
                        .onKeyPress(.return, phases: .down) { press in
                            advance(by: press.modifiers.contains(.shift) ? -1 : 1)
                            return .handled
                        }
                        .onSubmit { advance(by: 1) }
                        .onExitCommand(perform: closeFind)
                        .onChange(of: needle) { indexing = !needle.isEmpty }
                    if !needle.isEmpty {
                        if indexing {
                            ProgressView().controlSize(.mini)
                        } else if ranges.isEmpty {
                            Text("No matches").font(VolyTheme.small).foregroundStyle(VolyTheme.warning)
                        } else {
                            Text("\(position + 1) / \(ranges.count)\(ranges.count == BodyFind.maximum ? "+" : "")")
                                .font(VolyTheme.code(10.5)).foregroundStyle(VolyTheme.dim).fixedSize()
                            Button { advance(by: -1) } label: { Image(systemName: "chevron.up") }
                                .help("Previous match (Shift-Return)")
                            Button { advance(by: 1) } label: { Image(systemName: "chevron.down") }
                                .help("Next match (Return)")
                        }
                    }
                    Button(action: closeFind) { Image(systemName: "xmark") }.help("Close search (Esc)")
                } else if inspectingPath {
                    TextField("$.items[0].name", text: $path)
                        .textFieldStyle(.plain).font(VolyTheme.code()).focused($focus)
                        .onSubmit(selectPath)
                        .onExitCommand(perform: closePath)
                        .onChange(of: path) { invalidPath = false; projected = nil; pathRequest = nil }
                    if invalidPath { Text("No match").font(VolyTheme.small).foregroundStyle(VolyTheme.warning) }
                    if let projected {
                        Button {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(projected, forType: .string)
                        } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                            .help("Copy result")
                    }
                    if pathRequest != nil { ProgressView().controlSize(.mini) }
                    Button("Run", action: selectPath).disabled(pathRequest != nil || path.isEmpty)
                    Button(action: closePath) {
                        Image(systemName: "xmark")
                    }.help("Clear JSONPath")
                } else {
                    if formatted != nil {
                        Picker("Format", selection: $pretty) {
                            Text("Pretty").tag(true)
                            Text("Raw").tag(false)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    } else if formatting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("Raw").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    }
                    Text(ByteCountFormatter.string(fromByteCount: Int64(raw.utf8.count), countStyle: .file))
                        .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    Spacer(minLength: 0)
                    Button { inspectingPath = true; path = "$"; focus = true } label: { Image(systemName: "point.3.connected.trianglepath.dotted") }
                        .help("Select a JSON path, e.g. $.items[0].name")
                    Button { searching = true; focus = true } label: { Image(systemName: "magnifyingglass") }
                        .keyboardShortcut("f", modifiers: [.command, .option])
                        .help("Find in body (⌥⌘F)")
                    Button {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(shown, forType: .string)
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }.help("Copy displayed body. Personal data may remain.")
                }
            }
            if page.count > 1 {
                HStack {
                    Text("Paged view · search and copy all").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    Spacer()
                    BodyPager(page: page) { pageIndex = $0 }
                }
            }
            NetworkCodeView(text: page.text, json: formatted != nil && page.count == 1, selection: page.match)
                .background(VolyTheme.field, in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .task(id: raw) {
            let source = raw
            pathRequest = nil
            formatted = nil
            projected = nil
            copied = false
            formatting = true
            pageIndex = (selection?.range.location ?? 0) / BodyPage.length
            let job = Task.detached(priority: .userInitiated) { await Self.format(source) }
            let prettyText = await withTaskCancellationHandler {
                await job.value
            } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            formatted = prettyText
            formatting = false
        }
        .task(id: pathRequest) {
            guard let query = pathRequest else { return }
            let source = raw
            let result = await Task.detached(priority: .userInitiated) {
                guard let value = try? NetworkArchive.select(source, path: query) else { return String?.none }
                let text = String(decoding: value.encoded(), as: UTF8.self)
                return await Self.format(text) ?? text
            }.value
            guard !Task.isCancelled, pathRequest == query else { return }
            invalidPath = result == nil
            projected = result
            pathRequest = nil
        }
        .onChange(of: pretty) { copied = false; pageIndex = (selection?.range.location ?? 0) / BodyPage.length }
        .onChange(of: projected) { pageIndex = 0 }
        .onChange(of: selection, initial: true) {
            if let selection { pageIndex = selection.range.location / BodyPage.length }
        }
        .onChange(of: jump, initial: true) {
            guard jump != nil else { return }
            // Pretty JSON changes whitespace. Search offsets
            // refer to exactly the sanitized, unformatted text from network_details.
            closeFind()
            closePath()
            pretty = false
            pageIndex = (jump?.range.location ?? 0) / BodyPage.length
        }
        .task(id: search) {
            let query = search
            if !query.needle.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            let found = await query.search()
            guard !Task.isCancelled else { return }
            position = 0
            ranges = found
            indexing = false
        }
    }

    private func closeFind() {
        searching = false
        focus = false
        needle = ""
        ranges = []
        indexing = false
    }

    private func advance(by delta: Int) {
        guard !ranges.isEmpty, !indexing else { return }
        position = (position + delta + ranges.count) % ranges.count
        step &+= 1
    }

    private func closePath() {
        inspectingPath = false
        path = ""
        projected = nil
        pathRequest = nil
        copied = false
    }

    private func selectPath() {
        guard !path.isEmpty else { return }
        copied = false
        invalidPath = false
        pathRequest = path
    }

    /// Avoid constructing a full object graph with potentially millions of small
    /// nodes on the UI thread. Preserve the original key order and number spelling.
    nonisolated private static func format(_ text: String) async -> String? {
        let limit = 12 * 1024 * 1024
        guard text.utf8.count <= limit, let first = text.utf8.first(where: { $0 > 32 }),
              first == 91 || first == 123 else { return nil }
        guard NetworkFields.withinJSONBudget(Data(text.utf8)) else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(text.utf8.count)
        var quoted = false, escaped = false
        var stack: [UInt8] = []
        var last: UInt8 = 0
        func line() {
            output.append(10)
            output.append(contentsOf: repeatElement(32, count: stack.count * 2))
        }
        for c in text.utf8 {
            guard output.count < limit else { return nil }
            if output.count % 4096 == 0 && Task.isCancelled { return nil }
            if quoted {
                output.append(c)
                if escaped { escaped = false }
                else if c == 92 { escaped = true }
                else if c == 34 { quoted = false }
                continue
            }
            if c <= 32 { continue }
            if c != 125 && c != 93 && (last == 44 || last == 123 || last == 91) { line() }
            switch c {
            case 123, 91:
                guard stack.count < 256 else { return nil }
                stack.append(c)
            case 125, 93:
                guard let open = stack.popLast(), open == (c == 125 ? 123 : 91) else { return nil }
                if last != open { line() }
            case 34: quoted = true
            default: break
            }
            output.append(c)
            if c == 58 { output.append(32) }
            last = c
        }
        guard !quoted, stack.isEmpty, output.count <= limit else { return nil }
        return String(decoding: output, as: UTF8.self)
    }
}

/// JSON and draft text must keep literal quotes and dashes. Undo belongs
/// to this editor, so another document can't recover a discarded draft.
struct NetworkBodyEditor: View {
    @Binding var text: String
    @State private var pageIndex = 0
    @State private var needle = ""
    @State private var selection: NetworkTextMatch?
    @State private var ranges: [NSRange] = []
    @State private var position = 0
    @State private var indexing = false
    @State private var step = 0
    @FocusState private var findFocused: Bool
    @State private var lastEdit: Edit?
    private struct Edit {
        let value: String
        let range: NSRange
    }

    private var search: BodyFind { .init(needle: needle, text: needle.isEmpty ? "" : text) }

    private func select(_ index: Int) {
        guard !ranges.isEmpty else { return }
        position = (index + ranges.count) % ranges.count
        step &+= 1
        let match = ranges[position]
        pageIndex = match.location / BodyPage.length
        selection = .init(range: match, revision: step)
    }

    var body: some View {
        let original = text
        let page = BodyPage(text, page: pageIndex, selected: selection,
                            editedRange: lastEdit?.value == text ? lastEdit?.range : nil)
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(VolyTheme.dim)
                TextField("Find in draft", text: $needle).textFieldStyle(.plain).focused($findFocused)
                    .onSubmit { select(position + 1) }.onExitCommand { needle = "" }
                if !needle.isEmpty {
                    Text(indexing ? "…" : ranges.isEmpty ? "0" : "\(position + 1)/\(ranges.count)\(ranges.count == BodyFind.maximum ? "+" : "")")
                        .font(VolyTheme.code(10)).fixedSize()
                    Group {
                        Button { select(position - 1) } label: { Image(systemName: "chevron.up") }.help("Previous match")
                        Button { select(position + 1) } label: { Image(systemName: "chevron.down") }.help("Next match")
                    }.disabled(ranges.isEmpty || indexing)
                    Button { needle = "" } label: { Image(systemName: "xmark") }.help("Clear draft search")
                }
                if page.count > 1 {
                    BodyPager(page: page) { pageIndex = $0; selection = nil; lastEdit = nil }.fixedSize()
                }
            }.font(VolyTheme.small)
            NetworkCodeView(text: page.text, json: false, selection: page.match, accessibilityTitle: "Draft body",
                            editable: Binding(get: { page.text }, set: { replacement in
                // Guard against a late field editor callback after a capture was erased.
                // AppKit can send multiple edits before the next SwiftUI render.
                // Each replacement describes this whole page, not just a diff.
                guard text == original || (text == lastEdit?.value && lastEdit?.range.location == page.range.location)
                    else { return }
                let updated = (original as NSString).replacingCharacters(in: page.range, with: replacement)
                selection = nil
                lastEdit = Edit(value: updated, range: NSRange(location: page.range.location, length: replacement.utf16.count))
                text = updated
            }))
            .id(page.number)
        }
        .task(id: search) {
            let query = search
            ranges = []
            position = 0
            guard !query.needle.isEmpty else { indexing = false; selection = nil; return }
            indexing = true
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            let found = await query.search()
            guard !Task.isCancelled else { return }
            ranges = found
            indexing = false
            if findFocused { select(0) }
        }
    }
}

private struct NetworkCodeView: NSViewRepresentable {
    let text: String
    let json: Bool
    let selection: NetworkTextMatch?
    var accessibilityTitle = "Body"
    var editable: Binding<String>?

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var editable: Binding<String>?
        private let undo = UndoManager()
        func undoManager(for view: NSTextView) -> UndoManager? { undo }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let editable else { return }
            // The binding getter may still contain the pre-keystroke page.
            // Always forward undo and a second keystroke in the same run loop.
            editable.wrappedValue = view.string
        }
        func forgetEdits() {
            undo.removeAllActions()
            editable = nil
        }

        var lastText = ""
        var isJSON = false
        var match: NetworkTextMatch?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isRichText = false
        view.isEditable = editable != nil
        view.allowsUndo = editable != nil
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        view.textColor = NSColor(VolyTheme.text)
        view.delegate = context.coordinator
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 4, height: 7)
        view.textContainer?.widthTracksTextView = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.usesFindPanel = false
        view.setAccessibilityLabel(accessibilityTitle)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let state = context.coordinator
        if let editable {
            if view.string != text {
                state.forgetEdits()
                view.string = text
                view.scrollToBeginningOfDocument(nil)
            }
            state.editable = editable
            // Ordinary keystrokes keep their insertion point. Only an explicit
            // search jump should select a range in an editable page.
            guard let selection, selection.fits(text) else { state.match = nil; return }
            guard state.match != selection else { return }
            state.match = selection
            view.setSelectedRange(selection.range)
            view.scrollRangeToVisible(selection.range)
            return
        }
        let changed = state.lastText != text || state.isJSON != json
        if changed {
            state.lastText = text
            state.isJSON = json
            state.match = nil
            view.textStorage?.setAttributedString(Self.style(text, json: json))
            view.scrollToBeginningOfDocument(nil)
        }
        guard changed || selection != state.match else { return }
        if let old = state.match {
            view.layoutManager?.setTemporaryAttributes([:], forCharacterRange: old.range)
        }
        state.match = nil
        guard let selection, selection.fits(text) else {
            view.setSelectedRange(NSRange(location: 0, length: 0))
            return
        }
        state.match = selection
        let range = selection.range
        // Keep the occurrence visible while the caret remains in the global search field.
        view.layoutManager?.setTemporaryAttributes([
            .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.24),
            .foregroundColor: NSColor.systemYellow,
            .underlineStyle: NSUnderlineStyle.thick.rawValue,
            .underlineColor: NSColor.systemYellow
        ], forCharacterRange: range)
        view.setSelectedRange(range)
        view.scrollRangeToVisible(range)
        Task { @MainActor [weak view, weak state] in
            // The first update can run before SwiftUI has assigned the wrapping width.
            guard let view, state?.match == selection else { return }
            view.enclosingScrollView?.layoutSubtreeIfNeeded()
            view.scrollRangeToVisible(range)
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.forgetEdits()
        (scroll.documentView as? NSTextView)?.delegate = nil
        (scroll.documentView as? NSTextView)?.string = ""
        coordinator.lastText = ""
        coordinator.match = nil
    }

    /// Apply syntax colours only to short JSON documents.
    private static func style(_ source: String, json: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString(string: source, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: NSColor(VolyTheme.text)
        ])
        guard json, text.length < 16 * 1024,
              let tokens = try? NSRegularExpression(pattern: #""(?:\\.|[^"\\])*"(\s*:)?|\b(true|false|null)\b|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?"#)
        else { return text }
        tokens.enumerateMatches(in: source, range: NSRange(location: 0, length: text.length)) { match, _, _ in
            guard let match else { return }
            let key = match.range(at: 1).location != NSNotFound
            let string = (source as NSString).character(at: match.range.location) == 34
            let color = key ? VolyTheme.selection : string ? VolyTheme.ok : VolyTheme.warning
            text.addAttribute(.foregroundColor, value: NSColor(color), range: match.range)
        }
        return text
    }
}
