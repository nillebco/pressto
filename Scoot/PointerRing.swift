import Cocoa

/// Finds the pointer with the keyboard: a short-lived, pulsing ring drawn
/// around a point — `NSEvent.mouseLocation` for the pointer — on a
/// click-through overlay that floats above every Space of the display holding
/// the point. Nothing is moved, clicked or scrolled; the overlay only draws.
///
/// The same overlay highlights a frame (`show(around:)`): the shape a later
/// `point_at(id)` MCP tool will draw around an element's bounds right before
/// pressing it. Both entry points take plain coordinates and a colour, so the
/// drawing code has no dependency on the palette or the accessibility tree
/// and stays reusable.
enum PointerRing {

    // MARK: Spec

    /// Everything about how the ring is drawn, kept as data so the pulse and
    /// the geometry can be unit-tested without putting a window on screen.
    struct Spec: Equatable {

        /// How long the ring stays on screen.
        var duration: TimeInterval = 1.5

        /// The ring's radius at the smallest and largest point of the pulse.
        var minimumRadius: CGFloat = 24
        var maximumRadius: CGFloat = 44

        /// How long one full grow-and-rest pulse cycle takes.
        var pulsePeriod: TimeInterval = 0.75

        /// Ring stroke width; the halo behind it is drawn wider (see `RingView`).
        var lineWidth: CGFloat = 6

        /// How long the (animated) ring takes to appear and to disappear.
        var fadeInDuration: TimeInterval = 0.12
        var fadeOutDuration: TimeInterval = 0.3

        /// Distance from a highlighted frame to the ring drawn around it.
        var framePadding: CGFloat = 5

        /// How far a highlighted frame's pulse expands past its padding.
        var framePulse: CGFloat = 10

        /// Empty space kept between the ring at its widest and the edge of
        /// the overlay window.
        var overlayMargin: CGFloat = 12
    }

    static let `default` = Spec()

    /// The colour drawn when none is given: the app's primary colour, which
    /// the asset catalogue defines for both appearances, with the system
    /// accent colour as a fallback (a host-less test bundle has no assets).
    static var defaultRingColor: NSColor {
        NSColor(named: "PrimaryColor") ?? .controlAccentColor
    }

    /// Stroke behind the ring that keeps it readable over any content: black
    /// in a light appearance, white in a dark one, resolved while drawing.
    static var haloColor: NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.name {
            case .aqua, .vibrantLight,
                 .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight:
                return .black
            default:
                return .white
            }
        }
    }

    // MARK: Pulse (pure; unit-tested in PointerRingTests)

    /// Ring radius `seconds` after it appeared. The pulse starts small and
    /// grows outwards — a radar ping — then rests at the minimum before the
    /// next cycle. With reduced motion the ring is static, halfway between
    /// the extremes.
    static func radius(at seconds: TimeInterval,
                       spec: Spec = `default`,
                       reducedMotion: Bool = false) -> CGFloat {
        guard !reducedMotion else {
            return (spec.minimumRadius + spec.maximumRadius) / 2
        }

        let ping = min(1, max(0, sin(2 * .pi * seconds / spec.pulsePeriod)))
        return spec.minimumRadius + (spec.maximumRadius - spec.minimumRadius) * ping
    }

    /// How far the ring around a highlighted frame expands past the frame's
    /// padding, `seconds` in: the same ping, mapped onto the padding range.
    /// With reduced motion the frame is held at its padding, without pulsing.
    static func frameExpansion(at seconds: TimeInterval,
                               spec: Spec = `default`,
                               reducedMotion: Bool = false) -> CGFloat {
        guard !reducedMotion else {
            return 0
        }

        return spec.framePulse * min(1, max(0, sin(2 * .pi * seconds / spec.pulsePeriod)))
    }

    /// Ring opacity `seconds` after it appeared: fade in, hold, fade out.
    /// Returns nil once the ring should no longer be drawn at all. With
    /// reduced motion the ring is simply there for the whole duration —
    /// fades are motion too, so it appears and disappears without them.
    static func opacity(at seconds: TimeInterval,
                        spec: Spec = `default`,
                        reducedMotion: Bool = false) -> CGFloat? {
        guard seconds >= 0, seconds <= spec.duration else {
            return nil
        }

        guard !reducedMotion else {
            return 1
        }

        if seconds < spec.fadeInDuration {
            return seconds / spec.fadeInDuration
        }

        let remaining = spec.duration - seconds
        if remaining < spec.fadeOutDuration {
            return remaining / spec.fadeOutDuration
        }

        return 1
    }

    // MARK: Geometry (pure; unit-tested in PointerRingTests)

    /// The frame of the overlay window that draws a ring centered on `point`
    /// (global Cocoa screen coordinates): a square big enough for the ring at
    /// its widest, plus the halo behind it. Pure geometry — clamping to the
    /// screen that will hold the window happens at show time, in
    /// `clampedOverlayFrame(centeredOn:in:spec:)`.
    static func overlayFrame(centeredOn point: NSPoint, spec: Spec = `default`) -> CGRect {
        let side = 2 * (spec.maximumRadius + spec.overlayMargin)
        return CGRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)
    }

    /// The point overlay's frame intersected with the frame of the screen
    /// holding the point: with "Displays have separate Spaces" on, a window
    /// straddling a display edge appears only on the display holding most of
    /// it, hiding the ring from the display the pointer is actually on — the
    /// clamp keeps the window on the pointer's own display. The intersection
    /// may shrink the window (clipping the ring at the display edge), but the
    /// ring stays exactly centered on the point: `RingView` draws it relative
    /// to wherever the window actually ended up. With no screen containing
    /// the point (`screenFrame` nil) there is nothing to clamp to, and the
    /// frame is returned as-is.
    static func clampedOverlayFrame(centeredOn point: NSPoint,
                                    in screenFrame: CGRect?,
                                    spec: Spec = `default`) -> CGRect {
        let frame = overlayFrame(centeredOn: point, spec: spec)
        guard let screenFrame else {
            return frame
        }
        return frame.intersection(screenFrame)
    }

    /// The frame, among `screenFrames`, of the screen holding `point`.
    ///
    /// `NSMouseInRect` rather than `CGRect.contains`: on the top pixel row
    /// (the menu bar) `NSEvent.mouseLocation.y` equals the screen's `maxY`,
    /// which `contains` treats as outside, so no screen matched and the ring
    /// went unclamped.
    static func screenFrame(containing point: NSPoint, in screenFrames: [CGRect]) -> CGRect? {
        screenFrames.first { NSMouseInRect(point, $0, false) }
    }

    /// The frame of the overlay window that highlights `frame` (global Cocoa
    /// screen coordinates): the frame grown by its padding, the pulse at its
    /// widest, and the margin.
    static func overlayFrame(around frame: CGRect, spec: Spec = `default`) -> CGRect {
        let growth = spec.framePadding + spec.framePulse + spec.overlayMargin
        return frame.insetBy(dx: -growth, dy: -growth)
    }

    // MARK: Showing

    /// Draws a pulsing ring around `point` (global Cocoa screen coordinates —
    /// `NSEvent.mouseLocation` for the pointer) for about `spec.duration`, on
    /// whichever display holds the point, across Spaces. Click-through: the
    /// overlay never takes events, so nothing under it changes.
    @MainActor
    static func show(at point: NSPoint,
                     color: NSColor? = nil,
                     spec: Spec = `default`,
                     reducedMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        RingOverlay.shared.show(.point(point),
                                color: color ?? defaultRingColor,
                                spec: spec,
                                reducedMotion: reducedMotion)
    }

    /// Draws a pulsing rounded rectangle around `frame` (global Cocoa screen
    /// coordinates): the highlight a later `point_at(id)` tool will draw
    /// around an element's bounds before pressing it.
    @MainActor
    static func show(around frame: CGRect,
                     color: NSColor? = nil,
                     spec: Spec = `default`,
                     reducedMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        RingOverlay.shared.show(.frame(frame),
                                color: color ?? defaultRingColor,
                                spec: spec,
                                reducedMotion: reducedMotion)
    }

}

/// Draws one ring — around the pointer, or around an element's frame — at
/// whatever point in time each `draw(_:)` lands on: the view keeps no
/// animation state of its own, it samples the pure `PointerRing` pulse
/// functions, so redrawing is the only animation primitive.
@MainActor
final class RingView: NSView {

    /// What to highlight, in global (Cocoa) screen coordinates: the pointer,
    /// or the frame of the element about to be pressed (`point_at(id)`).
    enum Target {
        case point(NSPoint)
        case frame(CGRect)
    }

    var target: Target?
    var color: NSColor = PointerRing.defaultRingColor
    var spec: PointerRing.Spec = PointerRing.`default`
    var reducedMotion = false

    private var appearedAt: CFTimeInterval?

    /// Re-aims the view and restarts the pulse from zero.
    func update(target: Target, color: NSColor, spec: PointerRing.Spec, reducedMotion: Bool) {
        self.target = target
        self.color = color
        self.spec = spec
        self.reducedMotion = reducedMotion

        appearedAt = CACurrentMediaTime()
        needsDisplay = true
    }

    /// Fired by `RingOverlay`'s timer while the pulse runs.
    @objc func tick() {
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        guard let ctx = NSGraphicsContext.current,
              let target,
              let appearedAt else {
            return
        }

        let elapsed = CACurrentMediaTime() - appearedAt
        guard let opacity = PointerRing.opacity(at: elapsed, spec: spec, reducedMotion: reducedMotion),
              opacity > 0 else {
            return
        }

        // Where the window actually ended up: AppKit may have constrained the
        // requested frame, and the ring must still land exactly on the point.
        let origin = window?.frame.origin ?? .zero

        switch target {
        case .point(let global):
            let center = NSPoint(x: global.x - origin.x, y: global.y - origin.y)
            let radius = PointerRing.radius(at: elapsed, spec: spec, reducedMotion: reducedMotion)
            let rect = NSRect(x: center.x - radius,
                              y: center.y - radius,
                              width: 2 * radius,
                              height: 2 * radius)
            stroke(rect, cornerRadius: nil, lineWidth: spec.lineWidth,
                   color: color, opacity: opacity, in: ctx)

        case .frame(let global):
            let expansion = spec.framePadding
                + PointerRing.frameExpansion(at: elapsed, spec: spec, reducedMotion: reducedMotion)
            let rect = global
                .insetBy(dx: -expansion, dy: -expansion)
                .offsetBy(dx: -origin.x, dy: -origin.y)
            stroke(rect, cornerRadius: min(10, min(rect.width, rect.height) / 4),
                   lineWidth: spec.lineWidth, color: color, opacity: opacity, in: ctx)
        }
    }

    /// The ring plus the contrasting halo behind it: the halo is a wider,
    /// translucent stroke in a colour that flips with the effective
    /// appearance, so the ring reads over light and dark content alike.
    private func stroke(_ rect: NSRect,
                        cornerRadius: CGFloat?,
                        lineWidth: CGFloat,
                        color: NSColor,
                        opacity: CGFloat,
                        in ctx: NSGraphicsContext) {
        let cg = ctx.cgContext

        cg.setStrokeColor(PointerRing.haloColor.withAlphaComponent(0.55 * opacity).cgColor)
        cg.setLineWidth(lineWidth * 2.4)
        addPath(for: rect, cornerRadius: cornerRadius, to: cg)
        cg.strokePath()

        cg.setStrokeColor(color.withAlphaComponent(opacity).cgColor)
        cg.setLineWidth(lineWidth)
        addPath(for: rect, cornerRadius: cornerRadius, to: cg)
        cg.strokePath()
    }

    private func addPath(for rect: NSRect, cornerRadius: CGFloat?, to cg: CGContext) {
        if let cornerRadius {
            cg.addPath(CGPath(roundedRect: rect,
                              cornerWidth: cornerRadius,
                              cornerHeight: cornerRadius,
                              transform: nil))
        } else {
            cg.addEllipse(in: rect)
        }
    }

}

/// Owns the single overlay window every `PointerRing.show` reuses: showing
/// again re-aims the existing window and restarts the pulse instead of
/// stacking windows.
///
/// The window is a `TransparentWindow` — the codebase's click-through,
/// all-Spaces overlay — with `canHide` turned off, so it stays visible even
/// while `NSApp.hide` runs (the palette hides Pressto before performing a
/// chosen command, and "Show pointer" must survive that).
@MainActor
final class RingOverlay {

    static let shared = RingOverlay()

    private let window: TransparentWindow
    private let ringView = RingView(frame: .zero)

    private var timer: Timer?
    private var dismissal: DispatchWorkItem?

    private init() {
        window = TransparentWindow(contentRect: .zero,
                                   styleMask: .borderless,
                                   backing: .buffered,
                                   defer: false)
        window.configureWindow()
        window.level = .screenSaver
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.canHide = false
        window.contentView = ringView
    }

    func show(_ target: RingView.Target,
              color: NSColor,
              spec: PointerRing.Spec,
              reducedMotion: Bool) {
        let frame: CGRect
        switch target {
        case .point(let point):
            // Clamp to the frame of the screen holding the pointer: a window
            // straddling two displays appears on only one of them when
            // Spaces are separate, and the ring must stay on the display the
            // pointer is on. `RingView` draws relative to the window's actual
            // origin, so the ring still lands exactly on the point — only
            // the part beyond the display edge is clipped.
            let screenFrame = PointerRing.screenFrame(containing: point, in: NSScreen.screens.map(\.frame))
            frame = PointerRing.clampedOverlayFrame(centeredOn: point, in: screenFrame, spec: spec)
        case .frame(let rect):
            frame = PointerRing.overlayFrame(around: rect, spec: spec)
        }

        stop()

        window.setFrame(frame, display: false)
        ringView.update(target: target, color: color, spec: spec, reducedMotion: reducedMotion)

        // `orderFrontRegardless`: the shortcut fires while Pressto is a
        // background app, and the overlay must never be deferred until the
        // app happens to become active.
        window.orderFrontRegardless()

        guard !reducedMotion else {
            // A static ring changes nothing between draws; only its removal
            // needs scheduling.
            scheduleDismissal(after: spec.duration)
            return
        }

        // Redraw at display cadence while the pulse runs; each draw samples
        // the pulse functions at the current time.
        timer = Timer(timeInterval: 1 / 60,
                      target: ringView,
                      selector: #selector(RingView.tick),
                      userInfo: nil,
                      repeats: true)
        RunLoop.main.add(timer!, forMode: .common)
        scheduleDismissal(after: spec.duration)
    }

    private func scheduleDismissal(after duration: TimeInterval) {
        let dismissal = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.stop()
                self?.window.orderOut(nil)
            }
        }
        self.dismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: dismissal)
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        dismissal?.cancel()
        dismissal = nil
    }

}
