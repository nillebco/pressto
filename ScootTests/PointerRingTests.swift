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
        // The pure frame is geometry only: off-screen points keep a frame
        // centered on them; `RingOverlay.show` does the clamping against
        // the screen that holds the point (see the clamped tests below).
        let point = NSPoint(x: -600, y: -50)
        let frame = PointerRing.overlayFrame(centeredOn: point, spec: spec)

        XCTAssertEqual(frame.midX, -600)
        XCTAssertEqual(frame.midY, -50)
    }

    func testClampedPointOverlayFrameStaysOnThePointersDisplay() {
        // A point just inside a display's left edge: the intersection keeps
        // the overlay window on that display — a window straddling the edge
        // would appear on only one of two displays when Spaces are separate
        // — at the cost of clipping the ring beyond the edge.
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let point = NSPoint(x: 10, y: 400)

        let frame = PointerRing.clampedOverlayFrame(centeredOn: point, in: screen, spec: spec)

        // The unclamped frame spans x −24…44; only 0…44 fits the display.
        XCTAssertEqual(frame, CGRect(x: 0, y: 366, width: 44, height: 68))
        XCTAssertTrue(screen.contains(frame))
    }

    func testClampedPointOverlayFrameStillContainsThePoint() {
        // However the clamp shrinks the window, the point stays inside it:
        // `RingView` draws the ring relative to the window's actual origin,
        // so it still lands exactly on the point.
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)

        for point in [NSPoint(x: 0, y: 0), NSPoint(x: 0, y: 400),
                      NSPoint(x: 10, y: 400), NSPoint(x: 999, y: 799)] {
            let frame = PointerRing.clampedOverlayFrame(centeredOn: point, in: screen, spec: spec)
            XCTAssertTrue(frame.contains(point), "lost \(point) from \(frame)")
        }
    }

    func testPointOverlayFrameIsUnclampedWhenNoScreenContainsThePoint() {
        // Nothing to clamp to: the frame keeps its full, point-centered size.
        let point = NSPoint(x: -600, y: -50)

        XCTAssertEqual(PointerRing.clampedOverlayFrame(centeredOn: point, in: nil, spec: spec),
                       PointerRing.overlayFrame(centeredOn: point, spec: spec))
    }

    func testScreenLookupIncludesTheTopPixelRow() {
        // The menu bar row: mouseLocation.y == maxY must still find the screen.
        let lower = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let upper = CGRect(x: 0, y: 800, width: 1000, height: 800)

        XCTAssertEqual(PointerRing.screenFrame(containing: NSPoint(x: 500, y: 800), in: [lower]), lower)
        XCTAssertEqual(PointerRing.screenFrame(containing: NSPoint(x: 500, y: 1600), in: [lower, upper]), upper)
        XCTAssertNil(PointerRing.screenFrame(containing: NSPoint(x: -600, y: -50), in: [lower, upper]))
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
