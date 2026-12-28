import AppKit
import SwiftUI
import VolyHost

/// SwiftUI can dispatch an unshifted shortcut to either button when the
/// same letter has both ⌘ and ⇧⌘ actions. Match the shifted form in this window.
struct NetworkShiftShortcut: NSViewRepresentable {
    let key: String
    let action: () -> Void

    final class Handler: NSView {
        var shortcut: NetworkShiftShortcut?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard let shortcut,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == shortcut.key else { return false }
            shortcut.action()
            return true
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Handler { Handler() }

    func updateNSView(_ view: Handler, context: Context) {
        view.shortcut = context.environment.isEnabled ? self : nil
    }
}

/// Only filters explicitly saved in the library persist. The live query,
/// popover drafts, and any unsaved conditions stay in this panel.
struct NetworkFilterBar<Accessory: View>: View {
    @Binding var filter: NetworkFilter
    @Binding var presets: [NetworkFilterPreset]
    let count: Int
    let total: Int
    let compact: Bool
    let problem: String?
    let captureActive: Bool
    var reviewSearch: ((NetworkSearch) -> Void)? = nil
    @ViewBuilder let accessory: Accessory

    @FocusState private var focused: Bool
    @State private var picker: String?
    @State private var builder = false
    @State private var library = false
    @State private var edit: PresetAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                search
                Button { builder = true } label: {
                    Image(systemName: filter.rules.isEmpty ? "slider.horizontal.3" : "line.3.horizontal.decrease.circle.fill")
                }
                .buttonStyle(VolyIconButtonStyle(isOn: !filter.rules.isEmpty))
                .accessibilityLabel("Advanced filters")
                .help("Combine conditions with AND or OR")
                .popover(isPresented: $builder) {
                    NetworkFilterBuilder(filter: $filter, captureActive: captureActive) { builder = false }
                }
                Button { manage(nil) } label: {
                    Image(systemName: presets.contains { $0.filter == filter } ? "bookmark.fill" : "bookmark")
                }
                .buttonStyle(VolyIconButtonStyle(isOn: presets.contains { $0.filter == filter }))
                .accessibilityLabel("Save and manage filters")
                .help("Save, apply and manage named filters")
                .popover(isPresented: $library) {
                    NetworkPresetPopover(filter: $filter, presets: $presets, edit: $edit) { library = false }
                }
                accessory
            }
            if !compact || !filter.schemes.isEmpty || !filter.statuses.isEmpty || !filter.methods.isEmpty
                || !filter.flags.isEmpty || !filter.types.isEmpty { primary }
            if filter.find != nil || !filter.rules.isEmpty || (!compact && presets.contains(where: \.pinned)) { shortcuts }
            if let problem, !problem.isEmpty {
                Text(problem).font(VolyTheme.small).foregroundStyle(VolyTheme.warning).lineLimit(2).help(problem)
            } else if filter.requiresDetails && !captureActive {
                Text("Some filters need Request & response capture. Choose Capture… and repeat the request.")
                    .foregroundStyle(VolyTheme.warning).font(VolyTheme.small).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var search: some View {
        HStack(spacing: 5) {
            Button { focused = true } label: {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(VolyTheme.dim)
            }
            .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command)
            .help("Focus the request filter (⌘F)")
            TextField("Host, path, method:POST…", text: $filter.query)
                .textFieldStyle(.plain).focused($focused)
                .onExitCommand {
                    if filter.query.isEmpty { focused = false } else { filter.query = "" }
                }
                .help("Try status:4xx -path:health or slow:>500ms | mocked:true")
                .accessibilityLabel("Filter requests")
            Text("\(count)/\(total)").font(VolyTheme.code(10)).foregroundStyle(VolyTheme.dim)
                .fixedSize().help("\(count) of \(total) requests")
            if !filter.isEmpty {
                Button {
                    if !filter.query.isEmpty { filter.query = "" }
                    else { filter = NetworkFilter() }
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(VolyTheme.dim)
                }
                .buttonStyle(.plain)
                .help(filter.query.isEmpty ? "Reset all filters" : "Clear route text")
            }
        }
        .volyField()
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(focused ? VolyTheme.selection : .clear))
    }

    private var primary: some View {
        HStack(spacing: 4) {
            Button("All") { filter = NetworkFilter() }
                .buttonStyle(FilterButton(active: filter.isEmpty)).help("Reset all filters")
            selector("Status", selected: filter.statuses.sorted().map { "\($0)xx" }) {
                ForEach(1...5, id: \.self) { family in
                    Toggle("\(family)xx", isOn: included(family, in: $filter.statuses))
                }
            }
            selector("Method", selected: filter.methods.sorted()) {
                ForEach(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "OTHER"], id: \.self) { method in
                    Toggle(method, isOn: included(method, in: $filter.methods))
                }
            }
            selector("Type", selected: (filter.schemes.sorted() + filter.types.sorted()).map { $0.uppercased() }) {
                HStack(spacing: 12) {
                    ForEach(["http", "https"], id: \.self) { scheme in
                        Toggle(scheme.uppercased(), isOn: included(scheme, in: $filter.schemes))
                    }
                }
                Divider()
                ForEach(["JSON", "GraphQL", "Form", "Text", "XML", "HTML", "JS", "CSS", "Media", "Other"], id: \.self) { type in
                    Toggle(type, isOn: included(type.lowercased(), in: $filter.types))
                }
            }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                flags(false).fixedSize()
                flags(true).fixedSize()
                selector("Quick", selected: filter.flags.sorted()) {
                    Toggle("Errors", isOn: included("failed", in: $filter.flags))
                    Toggle("Slow · over 500 ms", isOn: included("slow", in: $filter.flags))
                    Toggle("Mocked", isOn: included("mocked", in: $filter.flags))
                    Toggle("Bookmarked", isOn: included("marked", in: $filter.flags))
                }
            }
        }
        .controlSize(.small)
    }

    private func included<T: Hashable>(_ value: T, in items: Binding<Set<T>>) -> Binding<Bool> {
        Binding(get: { items.wrappedValue.contains(value) }, set: { on in
            if on { items.wrappedValue.insert(value) } else { items.wrappedValue.remove(value) }
        })
    }

    private func selector<Items: View>(_ title: String, selected: [String], @ViewBuilder items: @escaping () -> Items) -> some View {
        Button { picker = title } label: {
            HStack(spacing: 3) {
                if title == "Quick" {
                    Image(systemName: "bolt.fill")
                } else {
                    if title == "Status" && selected.count == 2 {
                        Text(selected.joined(separator: " · "))
                    } else {
                        Text(selected.count == 1 ? selected[0] : title)
                        if selected.count > 1 { Text("(\(selected.count))").monospacedDigit() }
                    }
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .fixedSize()
            .modifier(FilterSurface(active: !selected.isEmpty))
        }
        .buttonStyle(.plain).fixedSize()
        .popover(isPresented: Binding(get: { picker == title }, set: { if !$0 && picker == title { picker = nil } })) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title).font(VolyTheme.title)
                    Spacer()
                    Button("Reset") {
                        switch title {
                        case "Status": filter.statuses.removeAll()
                        case "Method": filter.methods.removeAll()
                        case "Quick": filter.flags.removeAll()
                        default: filter.types.removeAll(); filter.schemes.removeAll()
                        }
                    }.disabled(selected.isEmpty)
                }
                items()
            }
            .frame(width: 154)
            .toggleStyle(.checkbox).controlSize(.small).font(VolyTheme.body)
            .padding(12).background(VolyTheme.panel)
        }
        .help(selected.isEmpty ? "Filter by \(title.lowercased())" : selected.joined(separator: ", "))
    }

    private func flags(_ iconsOnly: Bool) -> some View {
        HStack(spacing: 4) {
            flag("failed", "Errors", "exclamationmark.triangle", iconsOnly)
            flag("slow", "Slow", "timer", iconsOnly)
            flag("mocked", "Mocked", "wand.and.stars", iconsOnly)
            flag("marked", "Bookmarked", "star.fill", true)
        }
    }

    private func flag(_ key: String, _ title: String, _ symbol: String, _ iconOnly: Bool) -> some View {
        let isOn = included(key, in: $filter.flags)
        return Button { isOn.wrappedValue.toggle() } label: {
            if iconOnly { Image(systemName: symbol) } else { Text(title) }
        }
        .buttonStyle(FilterButton(active: isOn.wrappedValue))
        .accessibilityLabel(title)
        .help(key == "slow" ? "Over 500 ms" : title)
    }

    private var shortcuts: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                if let search = filter.find {
                    HStack(spacing: 4) {
                        Button { reviewSearch?(search) } label: {
                            Label(search.text, systemImage: "magnifyingglass").lineLimit(1).frame(maxWidth: 156)
                        }.buttonStyle(.plain).help("Find these matches in the filtered requests")
                        Button { filter.find = nil } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                        }.buttonStyle(.plain).help("Remove search filter")
                    }
                    .modifier(FilterSurface(active: true))
                    .help(([search.mode.title, search.fields.isEmpty ? "All fields" : search.fields.map(\.title).sorted().joined(separator: ", ")]
                        + [search.caseSensitive ? "Match case" : nil, search.wholeWord ? "Whole words" : nil].compactMap { $0 }).joined(separator: " · "))
                }
                if filter.rules.count > 1 {
                    Button(filter.matchAny ? "OR" : "AND") { filter.matchAny.toggle() }
                        .buttonStyle(FilterButton(active: true)).help("Switch between matching any or all conditions")
                }
                ForEach(filter.rules) { rule in
                    HStack(spacing: 4) {
                        Button { builder = true } label: {
                            Text("\(rule.field.title) \(rule.op.title.lowercased()) \(rule.value)")
                                .lineLimit(1).frame(maxWidth: 175).strikethrough(!rule.enabled)
                        }
                        .help("Edit conditions")
                        Button { filter.rules.removeAll { $0.id == rule.id } } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                        }.help("Remove this condition")
                    }
                    .buttonStyle(.plain)
                    .modifier(FilterSurface(active: rule.enabled))
                    .contextMenu {
                        Button(rule.enabled ? "Disable" : "Enable") {
                            if let index = filter.rules.firstIndex(where: { $0.id == rule.id }) {
                                filter.rules[index].enabled.toggle()
                            }
                        }
                        Button("Edit conditions…") { builder = true }
                    }
                }
                if !compact {
                    ForEach(presets.filter(\.pinned)) { item in
                        Button { filter = item.filter } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bookmark.fill").font(.system(size: 9))
                                Text(item.name).lineLimit(1).frame(maxWidth: 140)
                            }
                        }
                        .buttonStyle(FilterButton(active: item.filter == filter))
                        .help("Apply \(item.name). Right-click to manage.")
                        .contextMenu {
                            Button("Update with current filters…") { manage(.update(item.id)) }
                                .disabled(item.filter == filter || filter.isEmpty)
                            Button("Rename…") { manage(.rename(item.id)) }
                            Button("Unpin") { togglePin(item.id) }
                            Button("Delete…", role: .destructive) { manage(.delete(item.id)) }
                        }
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func togglePin(_ id: UUID) {
        if let index = presets.firstIndex(where: { $0.id == id }) { presets[index].pinned.toggle() }
    }

    private func manage(_ action: PresetAction?) {
        edit = action
        library = true
    }
}

private struct FilterButton: ButtonStyle {
    let active: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(FilterSurface(active: active))
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

private struct FilterSurface: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        content.font(.system(size: 11, weight: .medium))
            .foregroundStyle(active ? VolyTheme.selection : VolyTheme.text.opacity(0.85))
            .padding(.horizontal, 6).frame(height: 20)
            .background(active ? VolyTheme.selection.opacity(0.16) : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Draft changes are isolated from the live table until Apply. Cancelling,
/// clicking away or pressing Escape never changes the running filter.
struct NetworkFilterBuilder: View {
    @Binding private var filter: NetworkFilter
    private let captureActive: Bool
    private let dismiss: () -> Void
    @State private var draft: NetworkFilter
    @FocusState private var focused: UUID?
    @State private var selected: UUID?

    init(filter: Binding<NetworkFilter>, captureActive: Bool, dismiss: @escaping () -> Void) {
        self._filter = filter
        self.captureActive = captureActive
        self.dismiss = dismiss
        var initial = filter.wrappedValue
        if initial.rules.isEmpty { initial.rules.append(NetworkFilterRule()) }
        self._draft = State(initialValue: initial)
    }

    private var current: Int? {
        draft.rules.firstIndex { $0.id == (focused ?? selected) } ?? draft.rules.indices.last
    }

    private var problem: String? {
        guard !draft.rules.contains(where: { $0.enabled && $0.value.isEmpty }) else {
            return "Enter a value or turn off the empty condition."
        }
        do { try draft.validate(); return nil } catch { return error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Advanced filters").font(VolyTheme.title)
                Spacer()
                Picker("Match", selection: $draft.matchAny) {
                    Text("All · AND").tag(false)
                    Text("Any · OR").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(draft.rules) { rule in
                            condition(binding(for: rule)).id(rule.id)
                        }
                    }
                }
                .frame(height: CGFloat(min(4, draft.rules.count)) * 74)
                .onChange(of: focused) {
                    guard let focused else { return }
                    selected = focused
                    proxy.scrollTo(focused)
                }
            }
            HStack(spacing: 8) {
                Button { add() } label: { Label("Add condition", systemImage: "plus") }
                    .disabled(draft.rules.count >= 10)
                Text("\(draft.rules.count)/10").font(VolyTheme.code(10)).foregroundStyle(VolyTheme.dim)
                Spacer()
                Button("Clear conditions") { draft.rules.removeAll(); draft.matchAny = false }
                    .disabled(draft.rules.isEmpty)
            }
            if draft.rules.count == 1, draft.rules.first?.value.isEmpty == true {
                Text("Choose a field, a comparison and a value. Use ⌘N to duplicate the current condition.")
                    .foregroundStyle(VolyTheme.dim)
            } else if let problem {
                Text(problem).foregroundStyle(VolyTheme.warning)
            } else if draft.requiresDetails && !captureActive {
                Text("Choose Capture… → Request & response to match detailed fields.")
                    .foregroundStyle(VolyTheme.warning)
            } else {
                Text("Quick filters apply too. Use ⌘↑ or ⌘↓ to move between rules.")
                    .foregroundStyle(VolyTheme.dim)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button("Apply") { filter = draft; dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(problem != nil)
            }
        }
        .frame(width: 374)
        .font(VolyTheme.small).controlSize(.small).padding(12)
        .background(VolyTheme.panel)
        .onAppear { focused = draft.rules.last?.id }
        .background { keyboardCommands }
        .background(NetworkShiftShortcut(key: "n") {
            if let current { remove(draft.rules[current].id) }
        })
    }

    // AppKit may finish editing a field after its rule has been removed.
    // Resolve by identity so an old field can never write into a different row.
    private func binding(for rule: NetworkFilterRule) -> Binding<NetworkFilterRule> {
        Binding(get: {
            draft.rules.first(where: { $0.id == rule.id }) ?? rule
        }, set: { next in
            guard let index = draft.rules.firstIndex(where: { $0.id == rule.id }) else { return }
            draft.rules[index] = next
        })
    }

    private func condition(_ binding: Binding<NetworkFilterRule>) -> some View {
        let rule = binding.wrappedValue
        return VStack(spacing: 6) {
            HStack(spacing: 4) {
                Toggle("Enabled", isOn: binding.enabled).labelsHidden().toggleStyle(.checkbox)
                    .help("Keep this condition without applying it")
                Picker("Field", selection: Binding(get: { rule.field }, set: { field in
                    var updated = binding.wrappedValue
                    updated.field = field
                    if !operations(for: field).contains(updated.op) { updated.op = field.isNumeric ? .equals : .contains }
                    if field.isNumeric { updated.caseSensitive = false }
                    binding.wrappedValue = updated
                    focused = rule.id
                })) {
                    ForEach(NetworkField.allCases) { field in Text(field.title).tag(field) }
                }
                .labelsHidden()
                Picker("Operator", selection: binding.op) {
                    ForEach(operations(for: rule.field)) { op in Text(op.title).tag(op) }
                }
                .labelsHidden().frame(width: 118)
                Button { add(copying: rule) } label: { Image(systemName: "plus.square.on.square") }
                    .buttonStyle(VolyIconButtonStyle()).disabled(draft.rules.count >= 10)
                    .help("Duplicate condition (⌘N)")
                Button { remove(rule.id) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(VolyIconButtonStyle()).help("Remove condition (⇧⌘N)")
            }
            HStack(spacing: 4) {
                TextField(placeholder(rule), text: binding.value)
                    .accessibilityLabel("\(rule.field.title) value")
                    .focused($focused, equals: rule.id)
                if !rule.field.isNumeric {
                    Button { binding.caseSensitive.wrappedValue.toggle() } label: {
                        Text("Aa").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(rule.caseSensitive ? VolyTheme.selection : VolyTheme.dim)
                    }
                    .buttonStyle(.plain).help("Match case")
                    .accessibilityLabel("Match case")
                    .accessibilityAddTraits(rule.caseSensitive ? .isSelected : [])
                }
            }
            .volyField()
        }
        .volyCard(padding: 7)
        .frame(height: 68)
        .opacity(rule.enabled ? 1 : 0.6)
    }

    private func operations(for field: NetworkField) -> [NetworkOperator] {
        if field.isNumeric { return [.equals, .notEquals, .less, .lessOrEqual, .greater, .greaterOrEqual] }
        return [.contains, .notContains, .startsWith, .endsWith, .equals, .notEquals, .wildcard, .notWildcard, .regex, .notRegex]
    }

    private func placeholder(_ rule: NetworkFilterRule) -> String {
        switch rule.op {
        case .wildcard, .notWildcard: return "e.g. *orders*"
        case .regex, .notRegex: return "Regular expression"
        default: break
        }
        switch rule.field {
        case .status: return "e.g. 400"
        case .duration: return "e.g. 500 ms or 1.5 s"
        case .requestSize, .responseSize: return "e.g. 512 B, 10 KB or 1 MB"
        case .port: return "e.g. 443"
        case .httpVersion: return "h1, h2, h3 · where reported"
        case .host: return "api.example.com"
        case .operation: return "e.g. CreateOrder"
        case .query: return "e.g. store=34"
        case .requestHeaders, .responseHeaders: return "Header name or value"
        case .color: return "red, orange, yellow, green, blue, purple"
        default: return rule.field.title + " value"
        }
    }

    private var keyboardCommands: some View {
        Group {
            Button("Duplicate condition") { add(copying: current.map { draft.rules[$0] }) }
                .keyboardShortcut("n", modifiers: .command)
            Button("Previous condition") { move(-1) }.keyboardShortcut(.upArrow, modifiers: .command)
            Button("Next condition") { move(1) }.keyboardShortcut(.downArrow, modifiers: .command)
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }

    private func add(copying source: NetworkFilterRule? = nil) {
        guard draft.rules.count < 10 else { return }
        var new = source ?? NetworkFilterRule()
        new.id = UUID()
        let index = source.flatMap { item in draft.rules.firstIndex(where: { $0.id == item.id }) }
        draft.rules.insert(new, at: index.map { $0 + 1 } ?? draft.rules.count)
        focused = new.id
    }

    private func remove(_ id: UUID) {
        guard let index = draft.rules.firstIndex(where: { $0.id == id }) else { return }
        draft.rules.remove(at: index)
        focused = draft.rules.isEmpty ? nil : draft.rules[min(index, draft.rules.count - 1)].id
    }

    private func move(_ offset: Int) {
        guard let current else { return }
        let count = draft.rules.count
        focused = draft.rules[(current + offset + count) % count].id
    }
}

private enum PresetAction: Equatable {
    case rename(UUID), update(UUID), delete(UUID)

    var id: UUID {
        switch self {
        case let .rename(id), let .update(id), let .delete(id): id
        }
    }
}

private struct NetworkPresetPopover: View {
    @Binding var filter: NetworkFilter
    @Binding var presets: [NetworkFilterPreset]
    @Binding var edit: PresetAction?
    let dismiss: () -> Void
    @State private var name = ""
    @FocusState private var focused: Bool

    private var clean: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !filter.isEmpty && (try? filter.validate()) != nil }

    private var nameError: String? {
        if clean.count > 64 || clean.rangeOfCharacter(from: .controlCharacters) != nil {
            return "Use a single line of up to 64 characters."
        }
        if presets.contains(where: { $0.id != edit?.id && $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            return "That name is in use. Choose another name or update the existing filter."
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Saved filters").font(VolyTheme.title)
                Spacer()
                Text("\(presets.count)/40").font(VolyTheme.code()).foregroundStyle(VolyTheme.dim)
            }
            if let edit, let item = presets.first(where: { $0.id == edit.id }) {
                confirm(edit, item)
            } else {
                if canSave && presets.count < 40 {
                    nameEditor(title: "Save new") {
                        presets.insert(NetworkFilterPreset(name: clean, filter: filter), at: 0)
                        dismiss()
                    }
                } else if presets.count >= 40 {
                    Text("Update or remove a filter before saving another.").foregroundStyle(VolyTheme.dim)
                } else {
                    Text("Choose filters in the bar to save a new preset.").foregroundStyle(VolyTheme.dim)
                }
                if !presets.isEmpty {
                    Divider()
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(presets) { item in presetRow(item) }
                        }
                    }.frame(height: CGFloat(min(presets.count, 8)) * 30)
                }
            }
            Text("Pinned filters appear in the bar. Names and conditions are saved on this Mac. Omit private values.")
                .font(VolyTheme.small).foregroundStyle(VolyTheme.dim).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 320, alignment: .leading)
        .controlSize(.small).font(VolyTheme.body).padding(12)
        .background(VolyTheme.panel)
        .onChange(of: edit, initial: true) {
            name = ""
            if case .rename(let id) = edit { name = presets.first { $0.id == id }?.name ?? "" }
            focused = true
        }
    }

    private func nameEditor(title: String, save: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("Filter name", text: $name).volyField().focused($focused)
                Button(title, action: save).buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction).disabled(clean.isEmpty || nameError != nil)
            }
            if let nameError { Text(nameError).font(VolyTheme.small).foregroundStyle(VolyTheme.warning) }
        }
    }

    private func presetRow(_ item: NetworkFilterPreset) -> some View {
        HStack(spacing: 6) {
            Button {
                if let index = presets.firstIndex(where: { $0.id == item.id }) { presets[index].pinned.toggle() }
            } label: {
                Image(systemName: item.pinned ? "pin.fill" : "pin")
            }
            .buttonStyle(VolyIconButtonStyle(isOn: item.pinned))
            .help(item.pinned ? "Unpin from bar" : "Pin to bar")
            Button {
                filter = item.filter
                dismiss()
            } label: {
                HStack {
                    Text(item.name).lineLimit(1)
                    Spacer()
                    if filter == item.filter {
                        Image(systemName: "checkmark").foregroundStyle(VolyTheme.selection)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Apply \(item.name)")
            Menu {
                Button("Rename…") { edit = .rename(item.id) }
                Button("Update with current filters…") { edit = .update(item.id) }
                    .disabled(!canSave || filter == item.filter)
                Divider()
                Button("Move to top") {
                    guard let index = presets.firstIndex(where: { $0.id == item.id }) else { return }
                    var updated = presets
                    let current = updated.remove(at: index)
                    updated.insert(current, at: 0)
                    presets = updated
                }.disabled(presets.first?.id == item.id)
                Button("Delete…", role: .destructive) { edit = .delete(item.id) }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Manage \(item.name)")
        }
        .frame(height: 28)
    }

    @ViewBuilder private func confirm(_ action: PresetAction, _ item: NetworkFilterPreset) -> some View {
        switch action {
        case .rename:
            nameEditor(title: "Rename") {
                guard let index = presets.firstIndex(where: { $0.id == item.id }) else { return }
                presets[index].name = clean
                edit = nil
            }
        case .update:
            Text("Replace the conditions in “\(item.name)” with the current filters?")
        case .delete:
            Text("Delete “\(item.name)” from saved filters?")
        }
        HStack {
            Button("Cancel") { edit = nil }.keyboardShortcut(.cancelAction)
            Spacer()
            switch action {
            case .update:
                Button("Update") {
                    guard let index = presets.firstIndex(where: { $0.id == item.id }) else { return }
                    presets[index].filter = filter
                    edit = nil
                }
                    .buttonStyle(.borderedProminent).disabled(!canSave)
            case .delete:
                Button("Delete", role: .destructive) {
                    presets.removeAll { $0.id == item.id }
                    edit = nil
                }
            case .rename: EmptyView()
            }
        }
    }
}
