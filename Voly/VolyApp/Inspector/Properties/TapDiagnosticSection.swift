import SwiftUI
import VolyHost
import VolyModels

/// An explicit query for the current target. No input event is sent.
struct TapDiagnosticSection: View {
    @Bindable var session: InspectorSession
    let id: ObjectID
    @State private var report: TapDiagnosis?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VolySection("Touch delivery") {
            if loading {
                ProgressView().controlSize(.small)
            } else {
                if report != nil || error != nil {
                    Button("Close") { report = nil; error = nil }
                        .buttonStyle(.plain).foregroundStyle(VolyTheme.dim)
                }
                Button {
                    Task { await check() }
                } label: {
                    Label(report == nil ? "Diagnose tap" : "Check again", systemImage: "hand.tap")
                }
                .buttonStyle(VolyTextButtonStyle())
                .help("Probe this view without sending a tap")
            }
        } content: {
            if let error {
                Text(error).foregroundStyle(VolyTheme.warning).volyCard()
            } else if let report {
                VStack(alignment: .leading, spacing: 7) {
                    if session.state.pickModeActive, report.method == .androidGeometry {
                        Text("Pick mode intercepts touches. Press Esc before tapping in the app.")
                            .foregroundStyle(VolyTheme.warning)
                    }
                    ForEach(report.findings, id: \.self) { finding in
                        Text(finding).foregroundStyle(VolyTheme.warning)
                    }
                    Text(report.summary).fontWeight(.medium)
                    if !report.samples.isEmpty {
                        HStack(spacing: 12) {
                            pointMap(report)
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(report.samples, id: \.position) { sample in
                                    HStack(spacing: 6) {
                                        Text(sample.position.capitalized).frame(width: 70, alignment: .leading)
                                            .foregroundStyle(VolyTheme.dim)
                                        if let other = sample.candidateID {
                                            Button {
                                                Task { await session.select(other) }
                                            } label: {
                                                Text("\(sample.candidateClass ?? "View") #\(other)")
                                                    .lineLimit(1).truncationMode(.middle)
                                                    .foregroundStyle(sample.insideTarget ? VolyTheme.selection : VolyTheme.warning)
                                            }
                                            .buttonStyle(.plain)
                                            .help("Inspect \(sample.candidateClass ?? "view") #\(other)")
                                        } else {
                                            Text("No candidate").foregroundStyle(VolyTheme.dim)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Text(report.limitation).foregroundStyle(VolyTheme.dim)
                }
                .font(VolyTheme.small)
                .fixedSize(horizontal: false, vertical: true)
                .volyCard()
            }
        }
    }

    private func pointMap(_ report: TapDiagnosis) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(VolyTheme.field)
            ForEach(report.samples, id: \.position) { sample in
                Circle()
                    .fill(sample.insideTarget ? VolyTheme.selection : VolyTheme.warning)
                    .frame(width: 8, height: 8)
                    .offset(x: sample.position.hasSuffix("left") ? -24 : sample.position.hasSuffix("right") ? 24 : 0,
                            y: sample.position.hasPrefix("top") ? -21 : sample.position.hasPrefix("bottom") ? 21 : 0)
            }
        }
        .frame(width: 74, height: 65)
        .accessibilityHidden(true)
    }

    private func check() async {
        guard !loading, session.state.selectedViewID == id else { return }
        loading = true
        defer { loading = false }
        error = nil
        do {
            let result = try await session.runInspectorTool("diagnose_tap", ["view": .string(String(id))])
            guard session.state.selectedViewID == id else { return }
            guard let data = result.structuredContent else {
                throw InspectorError.unavailable(result.text)
            }
            report = try JSONDecoder().decode(TapDiagnosis.self, from: data.encoded())
        } catch {
            self.error = (error as? InspectorError)?.humanDescription ?? error.localizedDescription
        }
    }
}
