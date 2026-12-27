import SwiftUI

struct ShellCommands: View {
    let session: InspectorSession
    @Bindable var pane: InspectorPane
    @Binding var network: NetworkPage
    @Binding var studio: StudioPage
    @Binding var showing: Bool
    @State private var query = ""
    @State private var highlight = 0
    @FocusState private var focused: Bool

    struct Command {
        let title: String
        let symbol: String
        let perform: () -> Void
        init(_ title: String, _ symbol: String, _ perform: @escaping () -> Void) {
            self.title = title; self.symbol = symbol; self.perform = perform
        }
    }

    private var matches: [Command] {
        var commands = DetailTab.allCases.filter { !$0.requiresSelection || session.state.selectedViewID != nil }.map { tab in
            Command(tab.title, tab.symbol) { pane.currentTab = tab }
        }
        commands += NetworkPage.allCases.map { page in
            Command("Network · \(page.rawValue)", "network") { network = page; pane.currentTab = .network }
        }
        commands += StudioPage.allCases.map { page in
            Command("Studio · \(page.rawValue)", "waveform.path.ecg") { studio = page; pane.currentTab = .studio }
        }
        commands.append(Command("Refresh view tree", "arrow.clockwise") { Task { await session.refreshHierarchy() } })
        commands.append(Command("Pick view on screen", "scope") { pane.currentTab = .hierarchy; Task { await session.enterPickMode() } })
        commands.append(Command("Device · Location, GPX, push, permissions, video", "iphone") { pane.currentTab = .device })
        return commands.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.47).onTapGesture { showing = false }
            VStack(spacing: 6) {
                HStack {
                    Image(systemName: "magnifyingglass")
                    TextField("Find a command…", text: $query).textFieldStyle(.plain).focused($focused)
                        .onSubmit { if matches.indices.contains(highlight) { choose(matches[highlight]) } }
                        .onChange(of: query) { _, _ in highlight = 0 }
                    Button("esc") { showing = false }.keyboardShortcut(.cancelAction).buttonStyle(VolyTextButtonStyle())
                }.padding(6)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        let list = matches
                        if list.isEmpty { Text("No commands found").foregroundStyle(VolyTheme.dim).padding() }
                        ForEach(list.indices, id: \.self) { i in
                            let command = list[i]
                            Button { choose(command) } label: {
                                Label(command.title, systemImage: command.symbol)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(7)
                                    .background(i == highlight ? VolyTheme.selection.opacity(0.24) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(i)
                        }
                    }.frame(maxHeight: 320)
                    .onChange(of: highlight) { _, i in proxy.scrollTo(i) }
                }
            }.volyCard().shadow(radius: 15).padding(.horizontal, 14).padding(.top, 34)
                .onKeyPress(.downArrow) { highlight = min(max(0, matches.count-1), highlight+1); return .handled }
                .onKeyPress(.upArrow) { highlight = max(0, highlight-1); return .handled }
        }.onAppear { focused = true }
    }

    private func choose(_ command: Command) { showing = false; command.perform() }
}
