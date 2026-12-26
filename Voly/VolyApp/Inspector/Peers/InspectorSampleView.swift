import SwiftUI
import VolyHost
import VolyModels

struct SampleEntry: View {
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "play.circle").font(.title3).foregroundStyle(VolyTheme.selection)
            VStack(alignment: .leading, spacing: 3) {
                Text("Explore Voly").font(VolyTheme.title)
                Text("Scan a sample screen and test a fix offline.")
                    .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
            }
            Spacer(minLength: 0)
            Button("Try a sample", action: open).buttonStyle(VolyTextButtonStyle())
        }
        .volyCard()
        .padding(.horizontal, VolyTheme.gutter)
        .padding(.vertical, 6)
    }
}

/// This deliberately has no InspectorSession. Every control works against
/// an in-memory example, even if a real app connects while the demo is open.
struct InspectorSampleView: View {
    let close: () -> Void
    @State private var sample = InspectorSample()
    @State private var report: AuditReport?
    @State private var selected: InspectorSample.Item?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Storefront").font(VolyTheme.title)
                VolyChip(text: "Offline sample", color: VolyTheme.selection)
                Spacer()
                Button("Reset") {
                    sample = InspectorSample()
                    report = nil
                    selected = nil
                    error = nil
                }.buttonStyle(VolyTextButtonStyle())
                Button("Close", action: close).buttonStyle(VolyTextButtonStyle())
            }
            product
            VolySection("Screen issues") {
                Button(report == nil ? "Scan issues" : "Rescan") {
                    report = sample.scan()
                    if let id = report?.findings.first?.viewID { selected = InspectorSample.Item(rawValue: id) }
                }.buttonStyle(VolyTextButtonStyle())
            } content: {
                if let report {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(InspectorSample.Item.allCases, id: \.self) { item in
                            let finding = report.findings.first { $0.viewID == item.rawValue }
                            Button {
                                selected = item
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: finding == nil ? "checkmark.circle" : "exclamationmark.triangle")
                                        .foregroundStyle(finding == nil ? VolyTheme.ok : VolyTheme.warning)
                                    Text(item.identifier).font(VolyTheme.code())
                                    Spacer()
                                    Text(finding == nil ? "Resolved" : item == .title ? "Text cut off" : "Small target")
                                        .font(VolyTheme.small)
                                    Image(systemName: "chevron.right").font(.caption)
                                }
                                .padding(8)
                                .background(selected == item ? VolyTheme.selection.opacity(0.18) : VolyTheme.card,
                                            in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Text("Scan the product card to find two layout issues, then select a result to try a change.")
                        .foregroundStyle(VolyTheme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let selected, let report { detail(selected, report: report) }
            if !sample.checks.isEmpty { savedChecks }
            if let error { Text(error).foregroundStyle(VolyTheme.warning) }
            Text("This demo uses sample data. Changes and checks disappear when you leave it.")
                .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(VolyTheme.gutter)
    }

    private var product: some View {
        HStack(spacing: 12) {
            Image(systemName: "shoe.2.fill")
                .font(.system(size: 26))
                .foregroundStyle(.white)
                .rotationEffect(.degrees(-18))
                .frame(width: 55, height: 64)
                .background(LinearGradient(colors: [Color.teal, Color.indigo],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(InspectorSample.title)
                    .lineLimit(sample.fixes.contains(.title) ? 2 : 1)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: 173, alignment: .leading)
                    .overlay(highlight(.title))
                    .onTapGesture { select(.title) }
                Text("$129").font(.system(size: 13)).foregroundStyle(.black.opacity(0.65))
            }
            Spacer(minLength: 0)
            Button { select(.button) } label: {
                Text("Add").fontWeight(.semibold).foregroundStyle(.white)
                    .frame(width: 60, height: sample.fixes.contains(.button) ? 44 : 36)
                    .background(Color.indigo, in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain).overlay(highlight(.button))
            .help("Inspect the Add button")
        }
        .foregroundStyle(.black)
        .padding(14).frame(maxWidth: .infinity, minHeight: 96)
        .background(.white, in: RoundedRectangle(cornerRadius: 12))
    }

    private func highlight(_ item: InspectorSample.Item) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .stroke(selected == item ? VolyTheme.selection : .clear, lineWidth: 2)
            .padding(-3)
            .allowsHitTesting(false)
    }

    private func select(_ item: InspectorSample.Item) {
        if report == nil { report = sample.scan() }
        selected = item
    }

    private func detail(_ item: InspectorSample.Item, report: AuditReport) -> some View {
        let fixed = sample.fixes.contains(item)
        let saved = sample.checks.contains { $0.id == item.identifier }
        let warning = report.findings.first { $0.viewID == item.rawValue }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item == .title ? "UILabel" : "UIButton").font(VolyTheme.code())
                Text("#\(item.rawValue)").foregroundStyle(VolyTheme.dim)
                Spacer()
                VolyChip(text: item == .title ? "173 pt · \(fixed ? 2 : 1) line limit" : "60 × \(fixed ? 44 : 36) pt")
            }
            Text(warning?.message ?? (item == .title ? "The title now fits on two lines." : "The button is now 44 pt tall."))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(fixed ? "Undo fix" : item == .title ? "Allow two lines" : "Set height to 44 pt") {
                    sample.toggleFix(item)
                    self.report = sample.scan()
                }.buttonStyle(VolyTextButtonStyle())
                Button(saved ? "Remove check" : "Save check") {
                    do { try sample.toggleCheck(item); error = nil }
                    catch { self.error = error.localizedDescription }
                }.buttonStyle(VolyTextButtonStyle())
            }
        }
        .volyCard()
    }

    private var savedChecks: some View {
        let verified = sample.verify()
        return VolySection("Saved checks · verified after each change") {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(verified.findings, id: \.identifier) { check in
                    let item = check.viewID.flatMap(InspectorSample.Item.init(rawValue:))
                    HStack {
                        Text(item?.checkName ?? check.rule)
                        Spacer()
                        VolyChip(text: check.status.capitalized,
                                 color: check.status == "passed" ? VolyTheme.ok : VolyTheme.warning)
                    }
                    Text(check.message).font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                }
            }.volyCard()
        }
    }
}
