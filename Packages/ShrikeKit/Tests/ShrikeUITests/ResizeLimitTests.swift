//
//  ResizeLimitTests.swift
//  ShrikeUITests
//
//  The Resize fields had no upper limit. Window-free.
//

import XCTest
@testable import ShrikeUI
@testable import ShrikeEdit

@MainActor
final class ResizeLimitTests: XCTestCase {

    private func panel(_ width: CGFloat, _ height: CGFloat, enlarge: Bool = true) -> ResizePanel {
        let panel = ResizePanel()
        panel.sourcePixelSize = CGSize(width: width, height: height)
        if enlarge { panel._preventUpscaleCheckbox.performClick(nil) }
        return panel
    }

    private func type(_ text: String, in field: NSTextField) {
        field.stringValue = text
        _ = field.sendAction(field.action, to: field.target)
    }

    func testAWidthOverTheLimitCannotBeAppliedAndSaysWhy() {
        let panel = panel(6000, 2000)
        type("30000", in: panel._widthField)
        XCTAssertEqual(panel.pendingSpec?.width, 30_000)
        XCTAssertTrue(panel._applyButton.isEnabled)
        type("30001", in: panel._widthField)
        XCTAssertNil(panel.pendingSpec)
        XCTAssertNil(panel.projectedSpec, "a save must not pick it up either")
        XCTAssertFalse(panel._applyButton.isEnabled)
        XCTAssertEqual(panel._previewLabel.stringValue, "Too large. The limit is 30000 px.")
        type("3000", in: panel._widthField)
        XCTAssertEqual(panel.pendingSpec?.width, 3000)
        XCTAssertEqual(panel._previewLabel.stringValue, "New size: 3000 × 1000 px")
    }

    func testTheOtherSideAndPercentCountToo() {
        let tall = panel(1000, 4000)
        type("8000", in: tall._widthField)   // 32000 px high
        XCTAssertNil(tall.pendingSpec)
        type("1000", in: tall._percentField)   // 40000 px high
        XCTAssertNil(tall.pendingSpec)
    }

    /// "Don't enlarge" already keeps the photo's own size: no message.
    func testDontEnlargeIsNotTooLarge() {
        let panel = panel(6000, 4000, enlarge: false)
        type("40000", in: panel._widthField)
        XCTAssertEqual(panel._previewLabel.stringValue, "Same size as the current photo.")
    }

    func testAPhotoAlreadyOverTheLimitCanStillGetSmaller() {
        let panel = panel(40_000, 1000)
        type("35000", in: panel._widthField)
        XCTAssertEqual(panel.pendingSpec?.width, 35_000)
        type("41000", in: panel._widthField)
        XCTAssertNil(panel.pendingSpec)
        XCTAssertEqual(panel._previewLabel.stringValue, "Too large. The limit is 40000 px.")
    }

    /// Both sides are allowed, the whole is not: 625 megapixels.
    func testTooManyPixelsAreRefusedBeforeAnythingStarts() {
        let square = panel(5000, 5000)
        type("20000", in: square._widthField)   // 400 megapixels
        XCTAssertEqual(square.pendingSpec?.width, 20_000)
        type("25000", in: square._widthField)
        XCTAssertNil(square.pendingSpec)
        XCTAssertNil(square.projectedSpec)
        XCTAssertFalse(square._applyButton.isEnabled)
        XCTAssertEqual(square._previewLabel.stringValue, "Too large. The limit is 400 megapixels.")
        // A photo that already has more may get smaller.
        let huge = panel(30_000, 20_000)
        type("29000", in: huge._widthField)
        XCTAssertEqual(huge.pendingSpec?.width, 29_000)
    }

    func testTheMessageFitsTheColumn() {
        let label = NSTextField(labelWithString: ResizeLimit.text(CGSize(width: 25_000, height: 25_000), source: .zero))
        label.font = ChromeTypography.font(12)
        XCTAssertLessThanOrEqual(label.intrinsicContentSize.width, EditParameterPanel.panelWidth - 32)
    }
}
