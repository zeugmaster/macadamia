@testable import macadamia
import XCTest

final class AdaptiveLayoutTests: XCTestCase {
    func testPhoneWidthsKeepSystemMarginsAndScannerSize() {
        for size in [CGSize(width: 320, height: 568), CGSize(width: 393, height: 852), CGSize(width: 440, height: 956)] {
            XCTAssertNil(AdaptiveLayout.sideMargin(for: size.width))
            XCTAssertEqual(AdaptiveLayout.scannerSide(in: size), size.width * 0.9, accuracy: 0.001)
        }
    }

    func testWideWindowsCentreAReadableColumn() {
        XCTAssertNil(AdaptiveLayout.sideMargin(for: 660)) // never tighter than the system margin
        XCTAssertEqual(AdaptiveLayout.sideMargin(for: 1024), 192)
    }

    func testScannerFitsLandscapeWindows() {
        XCTAssertEqual(AdaptiveLayout.scannerSide(in: CGSize(width: 1366, height: 1024)), 480)
        XCTAssertEqual(AdaptiveLayout.scannerSide(in: CGSize(width: 1024, height: 400)), 360, accuracy: 0.001)
    }
}
