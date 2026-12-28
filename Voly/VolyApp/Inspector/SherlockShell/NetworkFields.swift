import AppKit
import SwiftUI
import VolyHost

/// Preserve duplicate names and empty rows while a user is editing. Only a
/// valid set of fields can be converted to an MCP or saved scenario object.
struct NetworkFieldList: Codable {
    struct Entry: Identifiable {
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

    func problem(header: Bool, mock: Bool) -> String? {
        if rows.count > (mock ? 20 : 100) { return "Too many fields in this section." }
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
                }.disabled(mock && fields.rows.count >= 20)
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
struct NetworkTextMatch: Equatable {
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

private struct BodyFind: Equatable, Sendable {
    let needle: String
    let text: String

    /// A live response is at most 256 KiB. Keep memory bounded when browsing a much larger HAR.
    nonisolated static let maximum = 262_144

    nonisolated func occurrences() async -> [NSRange] {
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
    @State private var pretty = true
    @State private var searching = false
    @State private var needle = ""
    @State private var path = ""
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
                } else if !path.isEmpty || projected != nil {
                    TextField("$.items[0].name", text: $path)
                        .textFieldStyle(.plain).font(VolyTheme.code()).focused($focus)
                        .onSubmit(selectPath)
                        .onExitCommand { path = ""; projected = nil; copied = false }
                        .onChange(of: path) { invalidPath = false; projected = nil }
                    if invalidPath { Text("No match").font(VolyTheme.small).foregroundStyle(VolyTheme.warning) }
                    if let projected {
                        Button {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(projected, forType: .string)
                        } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                            .help("Copy result")
                    }
                    Button("Run", action: selectPath)
                    Button { path = ""; projected = nil; copied = false } label: {
                        Image(systemName: "xmark")
                    }.help("Clear JSONPath")
                } else {
                    if formatted != nil {
                        Picker("Format", selection: $pretty) {
                            Text("Pretty").tag(true)
                            Text("Raw").tag(false)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    } else {
                        Text("Text").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    }
                    Text(ByteCountFormatter.string(fromByteCount: Int64(raw.utf8.count), countStyle: .file))
                        .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    Spacer(minLength: 0)
                    if formatted != nil {
                        Button { path = "$"; focus = true } label: { Image(systemName: "point.3.connected.trianglepath.dotted") }
                            .help("Select a JSON path, e.g. $.items[0].name")
                    }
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
            NetworkCodeView(text: shown, json: formatted != nil, selection: selection)
                .background(VolyTheme.field, in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .onChange(of: raw, initial: true) {
            formatted = Self.format(raw)
            projected = nil
            copied = false
        }
        .onChange(of: pretty) { copied = false }
        .onChange(of: jump, initial: true) {
            guard jump != nil else { return }
            // Pretty JSON may reorder keys and change whitespace. Search offsets
            // refer to exactly the sanitized, unformatted text from network_details.
            closeFind()
            path = ""
            projected = nil
            pretty = false
        }
        .task(id: search) {
            let query = search
            let found = await query.occurrences()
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

    private func selectPath() {
        copied = false
        guard let value = try? NetworkArchive.select(raw, path: path) else {
            invalidPath = true
            projected = nil
            return
        }
        let text = String(decoding: value.encoded(), as: UTF8.self)
        projected = Self.format(text) ?? text
        invalidPath = false
    }

    private static func format(_ text: String) -> String? {
        // A manually opened HAR can contain entries much larger than live exchanges.
        guard text.utf8.count <= 512 * 1024, let input = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let output = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: output, as: UTF8.self)
    }
}

/// JSON and draft text must keep literal quotes and dashes. Undo belongs
/// to this editor, so another document can't recover a discarded draft.
struct NetworkBodyEditor: View {
    @Binding var text: String
    var body: some View {
        NetworkCodeView(text: text, json: false, selection: nil, editable: $text)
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
            if editable.wrappedValue != view.string { editable.wrappedValue = view.string }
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

    /// Colour only parsed JSON, and cap formatting work for very large bodies.
    private static func style(_ source: String, json: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString(string: source, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: NSColor(VolyTheme.text)
        ])
        guard json, text.length < 128 * 1024,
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
