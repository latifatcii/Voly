import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
import VolyCodables
import VolyModels
@testable import VolyHost

final class SmartScreenshotMaskTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 120, height: 80)
    private let outside = CGRect(x: 180, y: 20, width: 40, height: 20)
    private let visible = CGRect(x: 10, y: 10, width: 20, height: 10)

    private func view(_ frame: CGRect, id: ObjectID = 2) -> ViewDescription {
        ViewDescription(id: id, className: "UIView", frame: CGRectCodable(frame),
                        isHidden: false, alpha: 1, clipsToBounds: false)
    }

    private func bitmap() throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: 240, height: 160, bitsPerComponent: 8, bytesPerRow: 240 * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
    }

    // Inspect the actual baked image in the exported HTML, including clipping,
    // window-to-subtree translation, points-to-pixels scaling and the Y flip.
    private func assertMasks(_ child: ViewDescription, at points: [CGPoint], maskText: Bool = true,
                             masks: Set<ObjectID> = [], origin: CGPoint? = nil) throws {
        var root = view(CGRect(origin: origin ?? .zero, size: bounds.size), id: 1)
        root.children = [child]
        let screen = ScreenDescription(appName: "Fixture", bundleIdentifier: nil,
                                       screenSize: CGSizeCodable(bounds.size), scale: 2,
                                       orientation: .landscapeLeft, appearance: "dark", contentSizeCategory: "L",
                                       topViewController: nil, roots: [root], viewCount: 2, isTruncated: false)
        let original = try bitmap()
        original.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        let pixels = CGRect(x: 0, y: 0, width: 240, height: 160)
        original.fill(pixels)
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(original.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let shot = ScreenshotImage(png: data as Data, pixelWidth: 240, pixelHeight: 160, scale: 2, orientation: .landscapeLeft)
        let result = try SmartScreenshot.make(screen, shot: shot, selected: origin == nil ? nil : root.id,
                                              maskText: maskText, masks: masks, unit: "pt")
        XCTAssertEqual(result.maskCount, points.count)
        XCTAssertFalse(result.html.contains("Private sample"))
        let encoded = try XCTUnwrap(result.html.components(separatedBy: "data:image/png;base64,").last?.split(separator: "\"").first)
        let bytes = try XCTUnwrap(Data(base64Encoded: String(encoded)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let rendered = try bitmap()
        rendered.draw(image, in: pixels)
        let colors = try XCTUnwrap(rendered.data).assumingMemoryBound(to: UInt8.self)
        withExtendedLifetime(rendered) {
            for point in points {
                let x = Int(point.x * 2), y = Int(point.y * 2)
                XCTAssertLessThan(colors[(y * 240 + x) * 4], 128, "Unmasked pixel at \(point)")
            }
            XCTAssertGreaterThan(colors[(130 * 240 + 200) * 4], 230, "Unrelated pixels must stay visible")
        }
    }

    func testOffscreenModelStillMasksVisiblePresentation() throws {
        var label = view(outside)
        label.text = "Private sample"
        label.presentationFrame = CGRectCodable(visible)
        try assertMasks(label, at: [CGPoint(x: 20, y: 15)])
    }

    func testAccessibilityFramesAreClippedIndependentlyOfHostAndDeduplicated() throws {
        var host = view(.zero)
        host.accessibilityElements = [
            AccessibilityElementDescription(id: 3, label: "Private sample", value: nil, traits: ["staticText"],
                                            frame: CGRectCodable(visible)),
            AccessibilityElementDescription(label: nil, value: "Private sample", traits: ["staticText"],
                                            frame: CGRectCodable(x: -10, y: 40, width: 20, height: 20))
        ]
        try assertMasks(host, at: [CGPoint(x: 20, y: 15), CGPoint(x: 5, y: 50)])
    }

    func testSecureAndExplicitMasksApplyWhenTextMaskingIsOff() throws {
        var field = view(outside)
        field.presentationFrame = CGRectCodable(visible)
        field.state = ["secure"]
        try assertMasks(field, at: [CGPoint(x: 20, y: 15)], maskText: false)
        field.state = []
        try assertMasks(field, at: [CGPoint(x: 20, y: 15)], maskText: false, masks: [field.id])
    }

    func testLabelOnlyControlMasksBothPositionsWithinSelectedSubtree() throws {
        let origin = CGPoint(x: 34, y: 90)
        var item = view(visible.offsetBy(dx: origin.x, dy: origin.y))
        item.accessibilityLabel = "Private sample"
        item.presentationFrame = CGRectCodable(visible.offsetBy(dx: origin.x + 45, dy: origin.y + 30))
        try assertMasks(item, at: [CGPoint(x: 20, y: 15), CGPoint(x: 65, y: 45)], origin: origin)
    }
}
