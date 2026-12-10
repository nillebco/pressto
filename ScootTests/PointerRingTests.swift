import XCTest
import Cocoa

/// Tests the pure half of the pointer locator: the pulse (radius, opacity,
/// frame expansion) and the overlay geometry. The drawing itself is a plain
/// AppKit window, which these tests deliberately never touch.
final class PointerRingTests: XCTestCase {

    /// Numbers chosen so every phase has a distinct, checkable value.
    private var spec: PointerRing.Spec {
        PointerRing.Spec(
            duration: 2,
            minimumRadius: 10,
            maximumRadius: 30,
            pulsePeriod: 1,
            lineWidth: 6,
            fadeInDuration: 0.2,
            fadeOutDuration: 0.5,
            framePadding: 2,
            framePulse: 8,
            overlayMargin: 4
        )
    }

    // MARK: Overlay geometry

    func testPointOverlayFrameIsCenteredOnThePoint() {
        let point = NSPoint(x: 100, y: 200)
        let frame = PointerRing.overlayFrame(centeredOn: point, spec: spec)

        // The side fits the widest ring plus the margin.
        XCTAssertEqual(frame.width, 68)
        XCTAssertEqual(frame.height, 68)
        XCTAssertEqual(frame.midX, 100)
        XCTAssertEqual(frame.midY, 200)
    }

    func testPointOverlayFrameIsNotClampedToAnyScreen() {
        // Off-screen points keep a frame centered on them: at a display edge
        // the window is allowed to extend beyond the screen so the ring lands
        // exactly on the point.
        let point = NSPoint(x: -600, y: -50)
        let frame = PointerRing.overlayFrame(centeredOn: point, spec: spec)

        XCTAssertEqual(frame.midX, -600)
        XCTAssertEqual(frame.midY, -50)
    }

    func testFrameOverlayFrameGrowsByPaddingPulseAndMargin() {
        let frame = CGRect(x: 10, y: 10, width: 20, height: 40)
        let overlay = PointerRing.overlayFrame(around: frame, spec: spec)

        // 2 (padding) + 8 (pulse) + 4 (margin) = 14 on each side.
        XCTAssertEqual(overlay, CGRect(x: -4, y: -4, width: 48, height: 68))
    }

    func testFrameOverlayFrameContainsThePulsingFrame() {
        let frame = CGRect(x: 10, y: 10, width: 20, height: 40)
        let overlay = PointerRing.overlayFrame(around: frame, spec: spec)

        let widest = frame.insetBy(dx: -(spec.framePadding + spec.framePulse),
                                   dy: -(spec.framePadding + spec.framePulse))
        XCTAssertTrue(overlay.contains(widest))
    }

    /// The halo behind the ring is drawn 2.4 times the line width, so the
    /// overlay's margin must always cover its outer half — otherwise the ring
    /// would be clipped at the window's edge.
    func testHaloFitsInsideTheOverlayWindow() {
        let spec = PointerRing.`default`

        let haloHalfWidth = 1.2 * spec.lineWidth
        XCTAssertLessThanOrEqual(haloHalfWidth, spec.overlayMargin)
    }

    // MARK: Pulse

    func testRadiusPingsBetweenItsExtremes() {
        XCTAssertEqual(PointerRing.radius(at: 0, spec: spec), 10, accuracy: 0.001)
        XCTAssertEqual(PointerRing.radius(at: 0.25, spec: spec), 30, accuracy: 0.001)
        XCTAssertEqual(PointerRing.radius(at: 0.5, spec: spec), 10, accuracy: 0.001)

        // The negative half of the sine is clipped to zero: the ping rests at
        // the minimum before starting over.
        XCTAssertEqual(PointerRing.radius(at: 0.75, spec: spec), 10, accuracy: 0.001)
        XCTAssertEqual(PointerRing.radius(at: 1.25, spec: spec), 30, accuracy: 0.001)
    }

    func testRadiusNeverLeavesItsRange() {
        for hundredth in 0...200 {
            let seconds = TimeInterval(hundredth) / 100
            let radius = PointerRing.radius(at: seconds, spec: spec)

            XCTAssertGreaterThanOrEqual(radius, spec.minimumRadius)
            XCTAssertLessThanOrEqual(radius, spec.maximumRadius)
        }
    }

    func testRadiusIsStaticUnderReducedMotion() {
        for seconds in [0.0, 0.3, 1.25, 1.9] {
            XCTAssertEqual(PointerRing.radius(at: seconds, spec: spec, reducedMotion: true),
                           20,
                           accuracy: 0.001)
        }
    }

    func testFrameExpansionFollowsThePing() {
        XCTAssertEqual(PointerRing.frameExpansion(at: 0, spec: spec), 0, accuracy: 0.001)
        XCTAssertEqual(PointerRing.frameExpansion(at: 0.25, spec: spec), 8, accuracy: 0.001)
        XCTAssertEqual(PointerRing.frameExpansion(at: 0.5, spec: spec), 0, accuracy: 0.001)
        XCTAssertEqual(PointerRing.frameExpansion(at: 0.75, spec: spec), 0, accuracy: 0.001)
    }

    func testFrameExpansionIsStaticUnderReducedMotion() {
        for seconds in [0.0, 0.25, 1.25] {
            XCTAssertEqual(PointerRing.frameExpansion(at: seconds, spec: spec, reducedMotion: true),
                           0,
                           accuracy: 0.001)
        }
    }

    // MARK: Opacity

    func testOpacityFadesInHoldsAndFadesOut() {
        XCTAssertEqual(PointerRing.opacity(at: 0, spec: spec) ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(PointerRing.opacity(at: 0.1, spec: spec) ?? -1, 0.5, accuracy: 0.001)

        // The hold, well clear of both fades.
        XCTAssertEqual(PointerRing.opacity(at: 0.25, spec: spec) ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(PointerRing.opacity(at: 1, spec: spec) ?? -1, 1, accuracy: 0.001)

        // 0.5 s before the end (duration 2), the fade out is half done.
        XCTAssertEqual(PointerRing.opacity(at: 1.75, spec: spec) ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(PointerRing.opacity(at: 2, spec: spec) ?? -1, 0, accuracy: 0.001)
    }

    func testOpacityIsGoneOutsideTheDuration() {
        XCTAssertNil(PointerRing.opacity(at: -0.1, spec: spec))
        XCTAssertNil(PointerRing.opacity(at: 2.1, spec: spec))
        XCTAssertNil(PointerRing.opacity(at: 2.1, spec: spec, reducedMotion: true))
    }

    func testOpacityIsConstantUnderReducedMotion() {
        // No fades under reduced motion: the ring is simply there, then gone.
        for seconds in [0.0, 0.05, 1, 1.99] {
            XCTAssertEqual(PointerRing.opacity(at: seconds, spec: spec, reducedMotion: true) ?? -1,
                           1,
                           accuracy: 0.001)
        }
    }

}
