import SwiftUI
import VolyModels
import VolyCodables
import VolyProtocol

struct UserDefaultsPanel: View {
    @Bindable var session: InspectorSession
    @State private var suite = ""
    @State private var newKey = ""
    @State private var newValue = ""

    @State private var search = ""
    @State private var type = ValueType.string
    @State private var saving = false
    @State private var pendingDelete: UserDefaultsItem?

    private enum ValueType: String, CaseIterable { case string, int, double, bool }
    private var filtered: [UserDefaultsItem] {
        session.state.userDefaults.filter { search.isEmpty || $0.key.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VolySection("Suite") {
                        HStack(spacing: 8) {
                            VolyTextField("Standard defaults", text: $suite)
                                .onSubmit(load)
                            Button("Load", action: load)
                                .buttonStyle(VolyTextButtonStyle())
                        }
                        .volyCard()
                    }
                    VolyTextField("Search keys", text: $search)
                    VolySection("Keys") {
                        Text("\(filtered.count)")
                            .font(VolyTheme.code(10.5))
                            .foregroundStyle(VolyTheme.faint)
                    } content: {
                        if session.state.userDefaults.isEmpty {
                            Text("Load a suite to see its keys.")
                                .font(VolyTheme.small)
                                .foregroundStyle(VolyTheme.dim)
                                .volyCard()
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(filtered.enumerated()), id: \.element.id) { index, item in
                                    if index > 0 { VolyTheme.hairline.frame(height: 1) }
                                    row(item)
                                }
                            }
                            .volyCard(padding: 0)
                        }
                    }
                }
                .padding(VolyTheme.gutter)
            }
            VolyTheme.hairline.frame(height: 1)
            addRow
        }
        .disabled(saving || session.state.activePeerID == nil)
        .alert("Delete preference?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete) { item in
            Button("Delete", role: .destructive) {
                let peer = session.state.activePeerID
                Task {
                    guard session.state.activePeerID == peer else { return }
                    await session.deleteUserDefault(suite: item.suite.isEmpty ? nil : item.suite, key: item.key)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("\(item.key) · \(item.suite.isEmpty ? "Standard defaults" : item.suite)")
        }
    }

    private func row(_ item: UserDefaultsItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.key)
                    .font(VolyTheme.code())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(describe(item.value))
                    .font(VolyTheme.code(11))
                    .foregroundStyle(VolyTheme.dim)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 6)
            VolyChip(text: item.type.rawValue)
            Button(role: .destructive) {
                pendingDelete = item
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(VolyTheme.dim)
            }
            .buttonStyle(.plain)
            .help("Delete \(item.key)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var addRow: some View {
        HStack(spacing: 8) {
            Picker("Type", selection: $type) {
                ForEach(ValueType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().frame(width: 83).controlSize(.small)
            VolyTextField("Key", text: $newKey)
            VolyTextField("Value", text: $newValue).onSubmit(save)
            Button("Save", action: save)
                .buttonStyle(VolyTextButtonStyle())
                .disabled(newKey.isEmpty || typedValue == nil || saving)
                .help(typedValue == nil ? "Enter a valid \(type.rawValue)" : "Save in \(suite.isEmpty ? "standard defaults" : suite)")
        }
        .padding(VolyTheme.gutter)
        .background(VolyTheme.chrome.opacity(0.55))
    }

    private func load() {
        Task { await session.listUserDefaults(suite: suite.isEmpty ? nil : suite) }
    }

    private func save() {
        guard !newKey.isEmpty, let value = typedValue, !saving else { return }
        let peer = session.state.activePeerID
        let request = UserDefaultsSetRequest(suite: suite.isEmpty ? nil : suite, key: newKey, value: value)
        saving = true
        Task {
            defer { saving = false }
            guard session.state.activePeerID == peer, await session.setUserDefault(request) else { return }
            newKey = ""
            newValue = ""
        }
    }

    private var typedValue: PropValue? {
        switch type {
        case .string: return .string(newValue)
        case .bool: return Bool(newValue.lowercased()).map(PropValue.bool)
        case .int: return Int64(newValue).map(PropValue.int)
        case .double:
            guard let d = Double(newValue), d.isFinite else { return nil }
            return .double(d)
        }
    }

    private func describe(_ v: PropValue) -> String {
        switch v {
        case .null: return "nil"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return "\(i)"
        case .double(let d): return "\(d)"
        case .string(let s): return "\"\(s)\""
        case .url(let u): return u.absoluteString
        case .color: return "(color)"
        case .rect(let r): return "[\(r.x), \(r.y), \(r.width), \(r.height)]"
        case .size(let s): return "(\(s.width) × \(s.height))"
        case .point(let p): return "(\(p.x), \(p.y))"
        case .arrayOf(let a): return "[\(a.count) items]"
        case .dictOf(let d): return "{\(d.count) keys}"
        }
    }
}
