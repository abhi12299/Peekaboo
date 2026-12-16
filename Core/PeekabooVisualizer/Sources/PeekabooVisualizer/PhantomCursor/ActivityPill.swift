import AppKit
import PeekabooFoundation
import QuartzCore

/// Where the pill is drawn. The real surface is a click-through overlay panel; tests use a fake.
@MainActor
protocol ActivityPillSurface: AnyObject {
    func show(text: String)
    /// Animated: the pill leaves with its exit animation. Not animated: the window leaves the screen now.
    func hide(animated: Bool)
}

/// Shows "Peekaboo is active" while any action runs and hides it `linger` seconds after the last one ends.
/// Each action has an ID: an end closes only its own action, and each action has its own watchdog, so an action
/// that never reports its end (the server was killed mid-action) expires alone. The text names the app of the
/// most recent running action that has one.
@MainActor
final class ActivityPillController {
    static let linger: TimeInterval = 1.5
    static let watchdog: TimeInterval = 120
    static let title = "Peekaboo is active"
    /// How soon a hidden pill tries again to appear while a capture holds the lock.
    static let showRetry: TimeInterval = 0.02

    /// Runs `show` only while holding the overlay capture lock exclusively; false while a capture runs.
    typealias ShowGate = @MainActor (() -> Void) -> Bool

    static let captureLockGate: ShowGate = { show in
        guard let lock = OverlayCaptureLock.tryBeginShowing() else { return false }
        defer { OverlayCaptureLock.end(lock) }
        show()
        return true
    }

    final class Cancellation {
        private(set) var isCancelled = false
        func cancel() {
            self.isCancelled = true
        }
    }

    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Cancellation

    private struct Action {
        let order: Int
        let label: String?
        let watchdog: Cancellation
    }

    private let surface: any ActivityPillSurface
    private let schedule: Schedule
    private let gate: ShowGate
    private var isShown = false
    private var showRetryWork: Cancellation?
    private var suppression: Cancellation?
    /// True from the last action's end until the linger hides the pill: the pill still shows then.
    private var lingering = false
    private var lastText = ActivityPillController.title

    private var shouldShow: Bool {
        self.isRunning || self.lingering
    }

    private var actions: [String: Action] = [:]
    private var nextOrder = 0
    private var hideWork: Cancellation?

    var isRunning: Bool {
        !self.actions.isEmpty
    }

    init(
        surface: any ActivityPillSurface,
        schedule: @escaping Schedule,
        gate: @escaping ShowGate = ActivityPillController.captureLockGate)
    {
        self.surface = surface
        self.schedule = schedule
        self.gate = gate
    }

    /// Starts action `id`, or refreshes its watchdog when it is already running.
    func begin(id: String, label: String?) {
        self.hideWork?.cancel()
        self.hideWork = nil
        self.lingering = false
        let previous = self.actions[id]
        previous?.watchdog.cancel()
        let watchdog = self.schedule(Self.watchdog) { [weak self] in
            self?.finish(id)
        }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nextOrder += 1
        self.actions[id] = Action(
            order: previous?.order ?? self.nextOrder,
            label: trimmed.flatMap { $0.isEmpty ? nil : String($0.prefix(48)) },
            watchdog: watchdog)
        self.present()
    }

    /// Shows the current text. A pill on screen updates at once; a hidden one appears only under the capture lock
    /// (never during a capture) and tries again shortly while a capture runs.
    private func present() {
        guard self.suppression == nil else { return }
        if self.isRunning { self.lastText = self.text }
        guard !self.isShown else {
            self.surface.show(text: self.lastText)
            return
        }
        self.showRetryWork?.cancel()
        self.showRetryWork = nil
        let shown = self.gate { [self] in
            self.surface.show(text: self.lastText)
        }
        if shown {
            self.isShown = true
        } else {
            self.showRetryWork = self.schedule(Self.showRetry) { [weak self] in
                guard let self, self.shouldShow else { return }
                self.present()
            }
        }
    }

    /// Hides the pill at once for a capture that cannot exclude windows, for at most `lease` seconds; it stays
    /// hidden until ``release()`` or the lease ends, then comes back if actions still run.
    func suppress(for lease: TimeInterval) {
        self.suppression?.cancel()
        self.suppression = self.schedule(lease) { [weak self] in
            self?.release()
        }
        self.showRetryWork?.cancel()
        self.showRetryWork = nil
        // Always, not only while shown: a pill still playing its exit animation is on screen too.
        self.isShown = false
        self.surface.hide(animated: false)
    }

    func release() {
        guard let suppression else { return }
        suppression.cancel()
        self.suppression = nil
        if self.shouldShow { self.present() }
    }

    /// Ends action `id`; an unknown or already expired ID changes nothing.
    func end(id: String) {
        self.finish(id)
    }

    private func finish(_ id: String) {
        guard let action = self.actions.removeValue(forKey: id) else { return }
        action.watchdog.cancel()
        if self.actions.isEmpty {
            self.hideWork?.cancel()
            self.lingering = true
            self.hideWork = self.schedule(Self.linger) { [weak self] in
                guard let self, self.actions.isEmpty else { return }
                self.lingering = false
                self.showRetryWork?.cancel()
                self.isShown = false
                self.surface.hide(animated: true)
            }
        } else {
            self.present()
        }
    }

    private var text: String {
        let label = self.actions.values.filter { $0.label != nil }.max { $0.order < $1.order }?.label
        return label.map { "\(Self.title) · \($0)" } ?? Self.title
    }

    static func dispatchSchedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Cancellation {
        let token = Cancellation()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated {
                guard !token.isCancelled else { return }
                work()
            }
        }
        return token
    }
}

/// The pill on screen: a click-through, never-activating panel at the top centre of the menu-bar screen. It
/// shares the overlay window title, so Peekaboo's captures exclude it, and it is shown on every Space and over
/// full-screen apps.
///
/// It is a small piece of Liquid Glass (a tinted HUD material before macOS 26) with a pair of eyes that peek, blink
/// and glance about while Peekaboo works. It drops in from the top with a springy, droplet-like stretch and a
/// glint, morphs its width when the label changes, and shrinks up and away when it leaves. With Reduce Motion it
/// only fades. Every animation runs in the render server and only while the pill is on screen; a hide that is not
/// animated (a capture asks for it) takes the window off the screen at once.
@MainActor
final class ActivityPillPanelSurface: ActivityPillSurface {
    enum Metrics {
        static let height: CGFloat = 30
        static let padding: CGFloat = 13
        static let topGap: CGFloat = 6
        /// Clear room around the pill inside the panel for the spring's overshoot.
        static let margin: CGFloat = 12
        static let eye: CGFloat = 8
        static let eyeSpacing: CGFloat = 4.5
        static let eyes = CGSize(width: eye * 2 + eyeSpacing, height: eye)
        static let eyeGap: CGFloat = 7
    }

    let panel = ActivityPillPanelSurface.makePanel()
    /// Scales and fades the pill as one piece.
    private let container = NSView()
    private let glass: NSView
    private let content = NSView()
    /// Layers, not views: they add no accessibility element (the cursor's label is drawn the same way).
    private let text = CATextLayer()
    private let eyes = CALayer()
    private let leftEye = PillEye()
    private let rightEye = PillEye()
    private let glint = CAGradientLayer()
    private let font: NSFont
    /// The pill's width while it is up; nil while hidden or leaving.
    private var shownWidth: CGFloat?
    /// Bumped by every show and hide, so a finished exit or morph from before does not act on a newer state.
    private var generation = 0
    /// Checks the user's real pointer 10 times a second, only while the pill is up.
    private var dodgeTimer: Timer?

    /// How clear the pill gets while the user's pointer is near, and how near counts.
    nonisolated static let dodgedAlpha: CGFloat = 0.12
    nonisolated static let dodgeDistance: CGFloat = 40

    /// The pill's opacity for a pointer position: almost clear on the pill or within ``dodgeDistance`` of it.
    nonisolated static func alpha(pointer: CGPoint, pill: CGRect) -> CGFloat {
        let dx = max(pill.minX - pointer.x, 0, pointer.x - pill.maxX)
        let dy = max(pill.minY - pointer.y, 0, pointer.y - pill.maxY)
        return hypot(dx, dy) <= self.dodgeDistance ? self.dodgedAlpha : 1
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    init() {
        let base = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        self.font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 12.5) } ?? base
        self.glass = Self.makeGlass(cornerRadius: Metrics.height / 2)

        self.container.wantsLayer = true
        self.content.wantsLayer = true
        if #available(macOS 26.0, *), let glass = self.glass as? NSGlassEffectView {
            glass.contentView = self.content
        } else {
            self.content.autoresizingMask = [.width, .height]
            self.glass.addSubview(self.content)
        }
        self.container.addSubview(self.glass)
        self.panel.contentView?.addSubview(self.container)
        for view in [self.container, self.glass, self.content] {
            view.setAccessibilityElement(false)
        }

        if let layer = self.content.layer {
            layer.cornerRadius = Metrics.height / 2
            layer.masksToBounds = true
            layer.borderWidth = 0.75
            layer.borderColor = PhantomCursorRenderer.Palette.accent.withAlphaComponent(0.55).cgColor
            layer.addSublayer(self.glint)
            layer.addSublayer(self.eyes)
            layer.addSublayer(self.text)
        }
        self.text.font = self.font
        self.text.fontSize = self.font.pointSize
        self.text.foregroundColor = NSColor(white: 1, alpha: 0.96).cgColor
        self.text.alignmentMode = .left
        self.text.truncationMode = .end
        for (eye, x) in [(self.leftEye, 0), (self.rightEye, Metrics.eyes.width - Metrics.eye)] {
            eye.root.frame = CGRect(x: x, y: 0, width: Metrics.eye, height: Metrics.eye)
            self.eyes.addSublayer(eye.root)
        }
        self.glint.colors = [0, 0.42, 0].map { NSColor(white: 1, alpha: $0).cgColor }
        self.glint.startPoint = CGPoint(x: 0, y: 0.2)
        self.glint.endPoint = CGPoint(x: 1, y: 0.8)
        self.glint.opacity = 0
    }

    static func makePanel() -> PhantomCursorPanel {
        let panel = PhantomCursorPanel(
            frame: NSRect(x: 0, y: 0, width: 10, height: Metrics.height),
            level: NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1))
        panel.sharingType = .none
        return panel
    }

    private static func makeGlass(cornerRadius: CGFloat) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.style = .regular
            // A dark tint keeps the white text readable over any background.
            glass.tintColor = NSColor(white: 0.05, alpha: 0.45)
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.masksToBounds = true
        return effect
    }

    func show(text: String) {
        guard let screen = NSScreen.screens.first else { return }
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: self.font]).width)
        let width = Metrics.padding * 2 + Metrics.eyes.width + Metrics.eyeGap + textWidth
        let appearing = self.shownWidth == nil
        let previous = self.shownWidth ?? width
        self.generation += 1
        self.shownWidth = width

        let size = CGSize(width: max(width, previous) + Metrics.margin * 2, height: Metrics.height + Metrics.margin * 2)
        let frame = NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.visibleFrame.maxY - Metrics.height - Metrics.topGap - Metrics.margin,
            width: size.width,
            height: size.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if appearing {
            self.stopAnimations()
            self.panel.alphaValue = 1
        }
        self.text.contentsScale = screen.backingScaleFactor
        self.panel.setFrame(frame, display: false)
        self.container.frame = NSRect(origin: .zero, size: size)
        self.glass.frame = self.pillFrame(width: previous, in: size)
        self.layoutContent(textWidth: textWidth)
        if !appearing, self.text.string as? String != text, !self.reduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.18
            self.text.add(fade, forKey: "text")
        }
        self.text.string = text
        CATransaction.commit()
        self.panel.orderFrontRegardless()

        if appearing {
            self.playEntrance()
            self.startIdle()
            self.startDodging()
        } else if width != previous {
            self.morph(to: width, in: size)
            self.peek()
        }
    }

    func hide(animated: Bool) {
        self.generation += 1
        self.shownWidth = nil
        self.dodgeTimer?.invalidate()
        self.dodgeTimer = nil
        guard animated, self.panel.isVisible else {
            self.stopAnimations()
            self.panel.orderOut(nil)
            return
        }
        let token = self.generation
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.stopAnimations()
                self.panel.orderOut(nil)
            }
        }
        self.playExit()
        CATransaction.commit()
    }

    // MARK: Layout

    private func pillFrame(width: CGFloat, in size: CGSize) -> NSRect {
        NSRect(x: (size.width - width) / 2, y: Metrics.margin, width: width, height: Metrics.height)
    }

    private func layoutContent(textWidth: CGFloat) {
        let textHeight = ceil(self.font.ascender - self.font.descender)
        self.eyes.frame = CGRect(
            x: Metrics.padding,
            y: (Metrics.height - Metrics.eyes.height) / 2,
            width: Metrics.eyes.width,
            height: Metrics.eyes.height)
        self.text.frame = CGRect(
            x: Metrics.padding + Metrics.eyes.width + Metrics.eyeGap,
            y: (Metrics.height - textHeight) / 2,
            width: textWidth,
            height: textHeight)
        self.glint.frame = CGRect(x: -70, y: 0, width: 70, height: Metrics.height)
    }

    /// The label changed width: the glass stretches or shrinks to it with a little overshoot.
    private func morph(to width: CGFloat, in size: CGSize) {
        let target = self.pillFrame(width: width, in: size)
        guard !self.reduceMotion else {
            self.glass.frame = target
            return
        }
        let token = self.generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.42
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 1.45, 0.55, 1)
            context.allowsImplicitAnimation = true
            self.glass.animator().frame = target
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Once the glass has its new width, the panel drops the room it kept for the wider one.
                guard let self, self.generation == token, let screen = NSScreen.screens.first else { return }
                let size = CGSize(width: width + Metrics.margin * 2, height: Metrics.height + Metrics.margin * 2)
                var frame = self.panel.frame
                frame.origin.x = screen.frame.midX - size.width / 2
                frame.size = size
                self.panel.setFrame(frame, display: false)
                self.container.frame = NSRect(origin: .zero, size: size)
                self.glass.frame = self.pillFrame(width: width, in: size)
            }
        }
    }

    // MARK: Motion

    /// Drops in from the top: it stretches out like a droplet on a spring, fades in and catches a glint.
    private func playEntrance() {
        guard let layer = self.container.layer else { return }
        layer.add(Self.basic("opacity", from: 0, to: 1, duration: self.reduceMotion ? 0.2 : 0.16), forKey: "in.opacity")
        guard !self.reduceMotion else { return }
        let center = CGPoint(x: self.container.bounds.midX, y: self.container.bounds.midY)
        // Scale keeps the pill's centre fixed: translation = centre × (1 − scale), on the same spring as the scale.
        for (axis, from, damping, drop) in [("x", 0.42, 11.0, 0.0), ("y", 0.72, 14.0, 9.0)] {
            let c = axis == "x" ? center.x : center.y
            layer.add(Self.spring("transform.scale.\(axis)", from: from, damping: damping), forKey: "in.scale.\(axis)")
            let shift = Self.spring("transform.translation.\(axis)", from: c * (1 - from) + drop, damping: damping)
            shift.toValue = 0
            layer.add(shift, forKey: "in.translation.\(axis)")
        }
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -35
        sweep.toValue = (self.shownWidth ?? 120) + 35
        sweep.beginTime = CACurrentMediaTime() + 0.12
        sweep.duration = 0.85
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.fillMode = .backwards
        self.glint.add(sweep, forKey: "glint.move")
        let shine = CAKeyframeAnimation(keyPath: "opacity")
        shine.values = [0, 1, 1, 0]
        shine.keyTimes = [0, 0.2, 0.7, 1]
        shine.beginTime = sweep.beginTime
        shine.duration = sweep.duration
        self.glint.add(shine, forKey: "glint.opacity")
    }

    /// Shrinks up and away into the top of the screen, then the window leaves.
    private func playExit() {
        guard let layer = self.container.layer else { return }
        let fade = Self.basic("opacity", from: 1, to: 0, duration: self.reduceMotion ? 0.2 : 0.26)
        Self.hold(fade)
        layer.add(fade, forKey: "out.opacity")
        guard !self.reduceMotion else { return }
        let center = CGPoint(x: self.container.bounds.midX, y: self.container.bounds.midY)
        for (axis, to, rise) in [("x", 0.5, 0.0), ("y", 0.7, 8.0)] {
            let c = axis == "x" ? center.x : center.y
            for (key, from, value) in [("scale", 1.0, to), ("translation", 0.0, c * (1 - to) + rise)] {
                let animation = Self.basic("transform.\(key).\(axis)", from: from, to: value, duration: 0.28)
                animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.85, 0.3)
                Self.hold(animation)
                layer.add(animation, forKey: "out.\(key).\(axis)")
            }
        }
    }

    /// The eyes blink now and then and glance from side to side while the pill is up.
    private func startIdle() {
        guard !self.reduceMotion else { return }
        // A blink squeezes the open eye shut and shows its closed lid, a small arc; once, then twice quickly.
        let times: [NSNumber] = [0, 0.40, 0.43, 0.47, 0.50, 0.84, 0.86, 0.88, 0.90, 0.92, 0.94, 1]
        let shut: [Bool] = [false, false, true, true, false, false, true, false, false, true, false, false]
        func blink(_ keyPath: String, open: Double, closed: Double) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = shut.map { $0 ? closed : open }
            animation.keyTimes = times
            animation.duration = 4.6
            animation.repeatCount = .infinity
            return animation
        }
        let glance = CAKeyframeAnimation(keyPath: "transform.translation.x")
        glance.values = [0, 0, -1.6, -1.6, 1.6, 1.6, 0, 0]
        glance.keyTimes = [0, 0.18, 0.24, 0.44, 0.52, 0.72, 0.78, 1]
        glance.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 7)
        glance.duration = 7
        glance.repeatCount = .infinity
        for eye in [self.leftEye, self.rightEye] {
            eye.open.add(blink("transform.scale.y", open: 1, closed: 0.12), forKey: "blink.squeeze")
            eye.open.add(blink("opacity", open: 1, closed: 0), forKey: "blink.open")
            eye.lid.add(blink("opacity", open: 0, closed: 1), forKey: "blink.lid")
            eye.pupil.add(glance, forKey: "glance")
        }
    }

    /// Fades the pill while the user's real pointer is near, so it never hides what they look at or aim for.
    private func startDodging() {
        guard self.dodgeTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dodge() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.dodgeTimer = timer
    }

    private func dodge() {
        guard self.shownWidth != nil else { return }
        let pill = self.glass.frame.offsetBy(dx: self.panel.frame.minX, dy: self.panel.frame.minY)
        let alpha = Self.alpha(pointer: NSEvent.mouseLocation, pill: pill)
        guard abs(self.panel.alphaValue - alpha) > 0.01 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            self.panel.animator().alphaValue = alpha
        }
    }

    /// A new label: the eyes pop wide for a moment, as if they spotted something.
    private func peek() {
        guard !self.reduceMotion else { return }
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [1, 1.35, 0.92, 1]
        pop.keyTimes = [0, 0.35, 0.7, 1]
        pop.duration = 0.38
        self.eyes.add(pop, forKey: "peek")
    }

    private func stopAnimations() {
        let eyeLayers = [self.leftEye, self.rightEye].flatMap { [$0.open, $0.pupil, $0.lid] }
        for layer in [self.container.layer, self.eyes, self.glint, self.text] + eyeLayers {
            layer?.removeAllAnimations()
        }
    }

    private static func basic(_ keyPath: String, from: Double, to: Double, duration: TimeInterval) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        return animation
    }

    private static func spring(_ keyPath: String, from: Double, damping: Double) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.fromValue = from
        spring.toValue = 1
        spring.mass = 1
        spring.stiffness = 240
        spring.damping = damping
        spring.duration = spring.settlingDuration
        return spring
    }

    /// Keeps an exit animation's last frame until the window is ordered out.
    private static func hold(_ animation: CAAnimation) {
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
    }
}

/// One of the pill's eyes: a white circle with a dark pupil that glances about, and a closed lid (a small arc, like
/// a shut eye) that shows while it blinks.
@MainActor
private final class PillEye {
    let root = CALayer()
    /// The open eye (white and pupil); a blink squeezes it shut.
    let open = CALayer()
    let pupil = CAShapeLayer()
    let lid = CAShapeLayer()

    init() {
        let size = ActivityPillPanelSurface.Metrics.eye
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        self.open.frame = bounds
        let white = CAShapeLayer()
        white.path = CGPath(ellipseIn: bounds, transform: nil)
        white.fillColor = NSColor(white: 0.98, alpha: 1).cgColor
        white.shadowColor = PhantomCursorRenderer.Palette.accent.cgColor
        white.shadowOpacity = 0.8
        white.shadowRadius = 2
        white.shadowOffset = .zero
        let pupilSize: CGFloat = 3.8
        self.pupil.path = CGPath(
            ellipseIn: CGRect(x: (size - pupilSize) / 2, y: size * 0.24, width: pupilSize, height: pupilSize),
            transform: nil)
        self.pupil.fillColor = NSColor(srgbRed: 0.07, green: 0.08, blue: 0.12, alpha: 1).cgColor
        self.open.addSublayer(white)
        self.open.addSublayer(self.pupil)

        // The lower half of a circle (y grows upward here), drawn as a stroke: a shut eye.
        let arc = CGMutablePath()
        arc.addArc(
            center: CGPoint(x: size / 2, y: size * 0.6),
            radius: size * 0.42,
            startAngle: .pi,
            endAngle: 2 * .pi,
            clockwise: false)
        self.lid.path = arc
        self.lid.strokeColor = NSColor(white: 0.98, alpha: 1).cgColor
        self.lid.fillColor = nil
        self.lid.lineWidth = 1.6
        self.lid.lineCap = .round
        self.lid.opacity = 0

        self.root.addSublayer(self.open)
        self.root.addSublayer(self.lid)
    }
}
