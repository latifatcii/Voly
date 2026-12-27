import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import VolyModels
import VolyProtocol

extension MCPToolbox {
    static func escapeReport(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    func issueReport(_ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        var input = args.raw.filter { ["steps","mask_ids","config","snapshot"].contains($0.key) }
        input["app"] = .string(app.id)
        input["mask_text"] = true
        input["view"] = nil
        let request = Arguments(.object(input))
        let audit = try await runAuditTool("audit_screen", request)
        guard let report = audit.structuredContent else { throw ToolError(audit.text) }
        return try await issueReportHTML(request, app, report: report)
    }

    func issueReportHTML(_ args: Arguments, _ app: MCPApp, report: JSONValue) async throws -> MCPToolResult {
        let request = args
        let rows = (report["findings"]?.arrayValue ?? []).map { finding in
            ["status", "rule", "viewID", "expected", "observed", "unit"].compactMap { field -> String? in
                guard let value = finding[field], value != .null else { return nil }
                // Avoid exporting the contents of text controls in audit results.
                if (field == "expected" || field == "observed") && (value.stringValue != nil || value.objectValue != nil || value.arrayValue != nil) {
                    return "\(field) [masked]"
                }
                return "\(field) \(value.stringValue ?? String(decoding: value.encoded(), as: UTF8.self))"
            }.joined(separator: " · ")
        }
        var comparison = ""
        if args.string("snapshot") != nil {
            let diff = try await runLabTool("diff_screen", request)
            guard !diff.isError else { throw ToolError(diff.text) }
            comparison = "\nLayout comparison\n" + diff.text.components(separatedBy: "\n").prefix(1).joined()
        }
        let capture = try await smartScreenshot(request, app)
        guard var data = capture.structuredContent?.objectValue, let html = data["html"]?.stringValue,
              await inspector.allowsReports else { throw ToolError("Issue report unavailable.") }
        let info = [app.name, app.bundleIdentifier, app.platform.rawValue, app.simulatorName, Date().ISO8601Format()]
            .compactMap { $0 }.joined(separator: " · ")
        let steps = String((args.string("steps") ?? "").prefix(8000))
        let heading = report["incomplete"]?.boolValue == true ? "Incomplete audit" : "Checks and warnings"
        let screen = report["screen"]?.stringValue ?? "Current screen"
        let counts = report["summary"]?.stringValue ?? ""
        let section = """
        <section style="overflow-wrap:anywhere"><h2>Voly issue</h2><p>\(Self.escapeReport(info))</p>
        <h3>Reproduce</h3><div style="white-space:pre-wrap">\(Self.escapeReport(steps))</div>
        <h3>\(heading)</h3><p>\(Self.escapeReport(screen)) · \(Self.escapeReport(counts))</p><div style="white-space:pre-wrap">\(Self.escapeReport((rows.isEmpty ? "No findings recorded." : rows.joined(separator: "\n")) + comparison))</div>
        <p>Inspect custom drawings and photos before sharing. Screens and checks are sampled sequentially.</p></section>
        """
        data["html"] = .string(html.replacingOccurrences(of: "aside{position:sticky;", with: "aside{position:sticky;max-height:95vh;overflow:auto;").replacingOccurrences(of: "</aside>", with: section + "</aside>"))
        data["finding_count"] = .int(Int64(rows.count))
        return .report("Local report · \(rows.count) findings. Review images and notes before sharing.", data: .object(data))
    }

    func designDiff(_ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        guard let encoded = args.string("png"), encoded.utf8.count <= 5_592_408, let reference = Data(base64Encoded: encoded),
              reference.count <= 4_194_304, case .screenshot(let shot) = try await send(.captureScreenshot(.application), to: app)
        else { throw ToolError("Supply a reference PNG up to 4 MiB and connect the app.") }
        let diff = try PixelDifference.compare(reference, shot.png, tolerance: args.int("tolerance") ?? 16,
                                               top: args.int("skip_top") ?? 0, bottom: args.int("skip_bottom") ?? 0)
        var data: [String: JSONValue] = ["changed": .int(Int64(diff.count)), "pixels": .int(Int64(diff.total)), "percent": .double(diff.percent)]
        if let point = diff.point, let screen = try? await describeScreen(.init(), in: app) {
            let p = CGPoint(x: screen.screenSize.cg.width * point.x, y: screen.screenSize.cg.height * point.y)
            if let node = screen.labViews.last(where: { $0.frame.cg.contains(p) }) {
                data["view"] = .int(Int64(node.id))
                data["class"] = .string(node.className)
            }
        }
        guard await inspector.allowsReports else { throw ToolError("Report permission revoked.") }
        var result = MCPToolResult.report(String(format: "%.2f%% changed · %d of %d pixels", diff.percent, diff.count, diff.total), data: .object(data))
        result.content.append(.image(base64: diff.image.base64EncodedString(), mimeType: "image/png"))
        if args.bool("include_capture") == true { result.content.append(.image(base64: shot.png.base64EncodedString(), mimeType: "image/png")) }
        return result
    }
}

struct PixelDifference {
    let count: Int
    let total: Int
    let image: Data
    let point: CGPoint?
    var percent: Double { 100 * Double(count) / Double(total) }

    static func compare(_ reference: Data, _ current: Data, tolerance: Int, top: Int, bottom: Int) throws -> Self {
        guard (0...255).contains(tolerance), (0...90).contains(top), (0...90).contains(bottom), top + bottom < 100 else {
            throw ToolError("Check tolerance and excluded percentages.")
        }
        func decode(_ data: Data) throws -> CGImage {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
                  (1...8192).contains(w), (1...8192).contains(h), w*h <= 32_000_000,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1600
                  ] as CFDictionary) else { throw ToolError("Invalid PNG or image dimensions too large.") }
            return image
        }
        let a = try decode(reference), b = try decode(current)
        let w = b.width, h = b.height, size = w*h
        guard abs(Double(a.width*h) / Double(a.height*w) - 1) < 0.005 else { throw ToolError("Use the same aspect ratio as the application.") }
        func render(_ image: CGImage) throws -> CGContext {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw ToolError("Cannot create image buffer.") }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return ctx
        }
        let left = try render(a), right = try render(b)
        defer { withExtendedLifetime((left, right)) {} }
        guard let x = left.data?.assumingMemoryBound(to: UInt8.self), let y = right.data?.assumingMemoryBound(to: UInt8.self)
        else { throw ToolError("Missing image buffer.") }
        var count = 0, total = 0
        var point: CGPoint?
        for i in 0..<size {
            let j = 4*i
            let include = i/w >= top*h/100 && i/w < h - bottom*h/100
            if include { total += 1 }
            if include && (0..<4).contains(where: { abs(Int(x[j+$0]) - Int(y[j+$0])) > tolerance }) {
                count += 1
                if point == nil { point = CGPoint(x: (Double(i%w)+0.5)/Double(w), y: (Double(i/w)+0.5)/Double(h)) }
                x[j] = 255; x[j+1] = 60; x[j+2] = 110
            } else {
                let luma = UInt8((Int(y[j]) + Int(y[j+1]) + Int(y[j+2])) / (include ? 6 : 15))
                x[j] = luma; x[j+1] = luma; x[j+2] = luma
            }
            x[j+3] = 255
        }
        let data = NSMutableData()
        guard let image = left.makeImage(), let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw ToolError("Image export failed.") }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("PNG encoding failed.") }
        return Self(count: count, total: total, image: data as Data, point: point)
    }
}
