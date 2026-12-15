import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: one audited mapper for AppKit / Quartz / Vision / pixel coordinates across displays.
final class CoordinateMapperTests: XCTestCase {
    func testAppKitToQuartzOnPrimary() {
        let appKit = CGRect(x: 100, y: 700, width: 400, height: 200)
        let quartz = CoordinateMapper.quartzRect(fromAppKitRect: appKit, primaryDisplayHeight: 1080)
        XCTAssertEqual(quartz, CGRect(x: 100, y: 180, width: 400, height: 200))
        XCTAssertEqual(CoordinateMapper.appKitRect(fromQuartzRect: quartz, primaryDisplayHeight: 1080), appKit)
    }

    func testSecondaryDisplayLeftAndAbove() {
        // A display to the left of and above the primary: negative x, AppKit y above the primary's height.
        let appKit = CGRect(x: -1440, y: 1200, width: 300, height: 100)
        let quartz = CoordinateMapper.quartzRect(fromAppKitRect: appKit, primaryDisplayHeight: 900)
        XCTAssertEqual(quartz.origin.x, -1440)
        XCTAssertEqual(quartz.origin.y, -400, "above the primary display means negative Quartz y")
        let point = CoordinateMapper.quartzPoint(fromAppKitPoint: CGPoint(x: -100, y: -50), primaryDisplayHeight: 900)
        XCTAssertEqual(point, CGPoint(x: -100, y: 950), "below the primary display means Quartz y past its height")
    }

    func testVisionToTopLeftClamps() {
        let rect = CoordinateMapper.topLeftNormalizedRect(fromVisionNormalizedRect: CGRect(x: 0.1, y: 0.7, width: 0.3, height: 0.2))
        XCTAssertEqual(rect.minX, 0.1, accuracy: 1e-9)
        XCTAssertEqual(rect.minY, 0.1, accuracy: 1e-9)
        XCTAssertEqual(rect.height, 0.2, accuracy: 1e-9)
        let clamped = CoordinateMapper.topLeftNormalizedRect(fromVisionNormalizedRect: CGRect(x: -0.2, y: 0.9, width: 0.5, height: 0.4))
        XCTAssertEqual(clamped.minX, 0)
        XCTAssertEqual(clamped.minY, 0)
    }

    func testNormalizedRoundTripInsideFrame() {
        let frame = CGRect(x: -1200, y: 40, width: 800, height: 600)
        let point = CoordinateMapper.quartzPoint(normalized: CGPoint(x: 0.25, y: 0.5), inQuartzFrame: frame)
        XCTAssertEqual(point, CGPoint(x: -1000, y: 340))
        XCTAssertEqual(CoordinateMapper.normalizedPoint(quartz: point, inQuartzFrame: frame), CGPoint(x: 0.25, y: 0.5))
        XCTAssertNil(CoordinateMapper.normalizedPoint(quartz: CGPoint(x: 0, y: 0), inQuartzFrame: frame))
    }

    func testRetinaAndStandardScale() {
        XCTAssertEqual(CoordinateMapper.framePoint(fromPixel: CGPoint(x: 200, y: 100), scale: 2), CGPoint(x: 100, y: 50))
        XCTAssertEqual(CoordinateMapper.framePoint(fromPixel: CGPoint(x: 200, y: 100), scale: 1), CGPoint(x: 200, y: 100))
        XCTAssertEqual(CoordinateMapper.pixel(fromFramePoint: CGPoint(x: 10, y: 20), scale: 2), CGPoint(x: 20, y: 40))
        XCTAssertEqual(CoordinateMapper.effectiveScale(pixelSize: CGSize(width: 1600, height: 1000), pointSize: CGSize(width: 800, height: 500)), 2)
        XCTAssertEqual(CoordinateMapper.effectiveScale(pixelSize: CGSize(width: 800, height: 500), pointSize: CGSize(width: 800, height: 500)), 1)
    }

    func testClicksAreClampedOntoADisplay() {
        let displays = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: -200, width: 1920, height: 1080)]
        // In the gap below the right display's top but beyond the left display's bottom.
        let gap = CGPoint(x: 1000, y: 950)
        let clamped = CoordinateMapper.clampToDisplays(gap, displays: displays)
        XCTAssertTrue(displays.contains { $0.contains(clamped) })
        let inside = CGPoint(x: 2000, y: -100)
        XCTAssertEqual(CoordinateMapper.clampToDisplays(inside, displays: displays), inside)
    }
}
