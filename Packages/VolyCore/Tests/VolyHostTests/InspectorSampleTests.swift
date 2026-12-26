import XCTest
import VolyHost

final class InspectorSampleTests: XCTestCase {
    func testSampleScanFixVerifyAndUndo() throws {
        var sample = InspectorSample()
        let initial = sample.scan()
        XCTAssertEqual(initial.warnings, 2)
        XCTAssertEqual(initial.findings.compactMap(\.identifier), ["product_title", "add_to_cart"])
        XCTAssertEqual(initial.findings.map(\.rule), ["truncated", "smallTarget"])
        try sample.toggleCheck(.title)
        try sample.toggleCheck(.button)
        XCTAssertEqual(sample.verify().violations, 2)
        sample.toggleFix(.title)
        XCTAssertEqual(sample.verify().violations, 1)
        XCTAssertEqual(sample.scan().warnings, 1)
        sample.toggleFix(.button)
        XCTAssertEqual(sample.scan().warnings, 0)
        XCTAssertEqual(sample.verify().passed, 2)
        sample.toggleFix(.button)
        XCTAssertEqual(sample.verify().violations, 1)
        try sample.toggleCheck(.button)
        XCTAssertEqual(sample.verify().violations, 0)
        XCTAssertEqual(sample.verify().passed, 1)
        XCTAssertTrue(InspectorSample().checks.isEmpty)
    }
}
