import SwiftUI
import VolyHost
import VolyProtocol

struct URLTesterPanel: View {
    @Bindable var session: InspectorSession
    @State private var favoriteLinks: [String] = []
    @State private var expected = ""
    @State private var input: String = ""
    @State private var lastResult: (success: Bool, message: String)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VolySection("Open a URL in the app") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            VolyTextField("yourapp://path?param=value", text: $input)
                                .onSubmit(fire)
                            Button("Open", action: fire)
                                .buttonStyle(VolyTextButtonStyle())
                                .disabled(input.isEmpty)
                        }
                        TextField("Optional destination accessibility ID", text: $expected).volyField()
                        HStack {
                            Button("Save favorite") { Task { await refreshLinks(input) } }.disabled(input.isEmpty)
                            Text("Session only · omit query and fragment").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                        }.buttonStyle(VolyTextButtonStyle())
                        if let result = lastResult {
                            Label(result.message, systemImage: result.success ? "checkmark.circle" : "exclamationmark.triangle")
                                .font(VolyTheme.small)
                                .foregroundStyle(result.success ? VolyTheme.ok : VolyTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .volyCard()
                }

                if !favoriteLinks.isEmpty {
                    VolySection("Favorites") {
                        ForEach(favoriteLinks, id: \.self) { link in
                            HStack {
                                Button(link) { input = link }.lineLimit(1).buttonStyle(.plain)
                                Spacer()
                                Button("Open") { input = link; fire() }
                                Button("Remove") { Task { await refreshLinks(link, remove: true) } }
                            }.buttonStyle(VolyTextButtonStyle()).volyCard()
                        }
                    }
                }
                if !session.state.urlHistory.isEmpty {
                    VolySection("History") {
                        VStack(spacing: 0) {
                            let history = Array(session.state.urlHistory.reversed())
                            ForEach(Array(history.enumerated()), id: \.element) { index, url in
                                if index > 0 { VolyTheme.hairline.frame(height: 1) }
                                HStack(spacing: 8) {
                                    Text(url.absoluteString)
                                        .font(VolyTheme.code())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                    Spacer(minLength: 6)
                                    Button("Open again") {
                                        Task { await fire(url: url) }
                                    }
                                    .buttonStyle(VolyTextButtonStyle())
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                            }
                        }
                        .volyCard(padding: 0)
                    }
                }
            }
            .padding(VolyTheme.gutter)
            .task { await refreshLinks() }
        }
    }

    private func refreshLinks(_ url: String? = nil, remove: Bool = false) async {
        do {
            let args: [String: JSONValue] = url.map { ["url": .string($0), "remove": .bool(remove)] } ?? [:]
            let result = try await session.runInspectorTool(url == nil ? "saved_links" : "save_link", args)
            favoriteLinks = result.structuredContent?["urls"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if url != nil { lastResult = (true, result.text) }
        } catch { if url != nil { lastResult = (false, diagnosticMessage(error)) } }
    }

    private func fire() {
        guard let url = URL(string: input) else {
            lastResult = (false, "That isn't a valid URL.")
            return
        }
        Task { await fire(url: url) }
    }

    private func fire(url: URL) async {
        if !expected.isEmpty {
            do {
                let result = try await session.runInspectorTool("open_url", ["url": .string(url.absoluteString), "accessibility_id": .string(expected)])
                lastResult = (true, result.text)
                if !session.state.urlHistory.contains(url) { session.state.urlHistory.append(url) }
            } catch { lastResult = (false, diagnosticMessage(error)) }
            return
        }
        let (success, err) = await session.openURL(url)
        lastResult = (success, success ? "Opened \(url.absoluteString)" : (err ?? "The app didn't open the URL."))
        if success, !session.state.urlHistory.contains(url) {
            session.state.urlHistory.append(url)
        }
    }
}
