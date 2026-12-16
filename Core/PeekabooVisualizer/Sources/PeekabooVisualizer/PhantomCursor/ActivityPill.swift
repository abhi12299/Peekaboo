import AppKit
import PeekabooFoundation
import QuartzCore

/// Where the pill is drawn. The real surface is a click-through overlay panel; tests use a fake.
@MainActor
protocol ActivityPillSurface: AnyObject {
    /// Shows or updates the pill; false when it could not be drawn (no screen), so it does not count as shown.
    @discardableResult
    func show(text: String) -> Bool
    /// Animated: the pill leaves with its exit animation. Not animated: the window leaves the screen now.
    func hide(animated: Bool)
    /// The last action ended: the pill looks pleased until it hides or new work begins.
    func showDone()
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
        // Send the show to the window server before the lock is let go, so a capture that takes the lock next
        // finds the pill in the window list (and suppresses it) instead of missing it.
        CATransaction.flush()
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
            // A pill that could no longer be drawn (its screen went away) is not shown: the next show takes the lock.
            self.isShown = self.surface.show(text: self.lastText)
            if self.isShown, self.lingering { self.surface.showDone() }
            return
        }
        self.showRetryWork?.cancel()
        self.showRetryWork = nil
        var drawn = false
        let gateOpen = self.gate { [self] in
            drawn = self.surface.show(text: self.lastText)
        }
        if gateOpen {
            // Not drawn (no screen): stays not shown; the next begin or refresh tries again through the lock.
            self.isShown = drawn
            if drawn, self.lingering { self.surface.showDone() }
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
            if self.isShown { self.surface.showDone() }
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
/// It is a small piece of Liquid Glass (a tinted HUD material before macOS 26) with a face: two round eyes with
/// brows that blink, glance about and look up when something new comes along. It drops in from the top with a
/// springy, droplet-like stretch and a glint, morphs its width when the label changes, and shrinks up and away when
/// it leaves. After a capture held it back it comes back with a short fade only. While the user's real pointer is
/// near, it fades almost clear. With Reduce Motion, or before macOS 26, it only fades. Every animation is short and
/// runs only while the pill is on screen; a hide that is not animated (a capture asks for it) takes the window off
/// the screen at once.
@MainActor
final class ActivityPillPanelSurface: ActivityPillSurface {
    enum Metrics {
        static let height: CGFloat = 30
        static let padding: CGFloat = 13
        static let topGap: CGFloat = 6
        /// Clear room above and below the pill inside the panel for the drop and the spring.
        static let verticalMargin: CGFloat = 12
        static let eye: CGFloat = 8
        static let eyeSpacing: CGFloat = 2
        static let eyes = CGSize(width: eye * 2 + eyeSpacing, height: eye)
        static let eyeGap: CGFloat = 7

        /// Clear room on each side for the entrance spring's widest moment (its first overshoot), plus a little.
        nonisolated static func horizontalMargin(forWidth width: CGFloat) -> CGFloat {
            let spring = ActivityPillPanelSurface.entranceSpringX
            let ratio = spring.damping / (2 * (spring.stiffness * spring.mass).squareRoot())
            let overshoot = (1 - spring.from) * exp(-ratio * .pi / (1 - ratio * ratio).squareRoot())
            return ceil(width * CGFloat(overshoot) / 2) + 4
        }
    }

    struct Spring: Sendable {
        let from: Double
        let stiffness: Double
        let damping: Double
        let mass: Double
    }

    /// The entrance: a wide droplet stretch (x) and a smaller squash (y), on springs that settle with a bounce.
    nonisolated static let entranceSpringX = Spring(from: 0.42, stiffness: 240, damping: 14, mass: 1)
    nonisolated static let entranceSpringY = Spring(from: 0.72, stiffness: 240, damping: 15, mass: 1)

    /// How clear the pill gets while the user's pointer is near, and how near counts.
    nonisolated static let dodgedAlpha: CGFloat = 0.12
    nonisolated static let dodgeDistance: CGFloat = 40

    /// The pill's opacity for a pointer position: almost clear on the pill or within ``dodgeDistance`` of it.
    nonisolated static func alpha(pointer: CGPoint, pill: CGRect) -> CGFloat {
        let dx = max(pill.minX - pointer.x, 0, pointer.x - pill.maxX)
        let dy = max(pill.minY - pointer.y, 0, pointer.y - pill.maxY)
        return hypot(dx, dy) <= self.dodgeDistance ? self.dodgedAlpha : 1
    }

    let panel = ActivityPillPanelSurface.makePanel()
    /// Scales and fades the pill as one piece.
    private let container = NSView()
    private let glass: NSView
    private let isGlass: Bool
    private let content = NSView()
    /// Layers, not views: they add no accessibility element (the cursor's label is drawn the same way).
    private let text = CATextLayer()
    private let eyes = CALayer()
    private let leftEye = PillEye(side: .left)
    private let rightEye = PillEye(side: .right)
    private let glint = CAGradientLayer()
    private let font: NSFont
    /// The width the pill has or is morphing to while it is up; nil while hidden or leaving.
    private var shownWidth: CGFloat?
    /// Bumped by every appearance, width change and hide, so a finished exit or morph from before does nothing.
    private var generation = 0
    /// Until when the next appearance is a return after a capture held the pill back: a short fade, no entrance.
    private var quietReturnUntil: Date?
    /// Runs 10 times a second only while the pill is up: the pointer check, and now and then a blink or a glance.
    private var ticker: Timer?
    private var ticks = 0
    private var nextBlink = 0
    private var nextGlance = 0
    private var face = PillFace.calm
    /// When a passing look (surprise, curiosity) goes back to calm.
    private var calmAt: Int?

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Spring, stretch and shrink only on Liquid Glass; the older material does not follow layer transforms.
    private var fullMotion: Bool {
        self.isGlass && !self.reduceMotion
    }

    init() {
        let base = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        self.font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 12.5) } ?? base
        self.glass = Self.makeGlass(cornerRadius: Metrics.height / 2)

        self.container.wantsLayer = true
        self.content.wantsLayer = true
        if #available(macOS 26.0, *), let glass = self.glass as? NSGlassEffectView {
            glass.contentView = self.content
            self.isGlass = true
        } else {
            self.content.autoresizingMask = [.width, .height]
            self.glass.addSubview(self.content)
            self.isGlass = false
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
        // The window server draws this material from the view's mask, not its layer: round it with a mask image.
        let side = cornerRadius * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        mask.resizingMode = .stretch
        effect.maskImage = mask
        return effect
    }

    @discardableResult
    func show(text: String) -> Bool {
        guard let screen = NSScreen.screens.first else { return false }
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: self.font]).width)
        let width = Metrics.padding * 2 + Metrics.eyes.width + Metrics.eyeGap + textWidth
        if let shown = self.shownWidth {
            self.update(text: text, textWidth: textWidth, width: width, from: shown, screen: screen)
        } else {
            self.appear(text: text, textWidth: textWidth, width: width, screen: screen)
        }
        return true
    }

    func hide(animated: Bool) {
        let wasUp = self.panel.isVisible
        self.generation += 1
        self.shownWidth = nil
        self.stopTicking()
        guard animated, wasUp else {
            // A capture held the pill back: when it comes back right after, it fades in without the entrance.
            if wasUp { self.quietReturnUntil = Date().addingTimeInterval(6) }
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

    func showDone() {
        guard self.shownWidth != nil else { return }
        self.setFace(.pleased, animated: true)
    }

    // MARK: Showing and updating

    private func appear(text: String, textWidth: CGFloat, width: CGFloat, screen: NSScreen) {
        self.generation += 1
        self.shownWidth = width
        let quiet = self.quietReturnUntil.map { Date() < $0 } ?? false
        self.quietReturnUntil = nil
        let size = self.panelSize(forWidth: width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.stopAnimations()
        self.panel.alphaValue = 1
        self.text.contentsScale = screen.backingScaleFactor
        self.panel.setFrame(self.panelFrame(size: size, on: screen), display: false)
        self.container.frame = NSRect(origin: .zero, size: size)
        self.glass.frame = self.pillFrame(width: width, in: size)
        self.layoutContent(textWidth: textWidth)
        self.text.string = text
        CATransaction.commit()
        self.panel.orderFrontRegardless()
        self.startTicking()
        self.setFace(quiet || self.reduceMotion ? .calm : .surprised, animated: false, for: 7)
        self.playEntrance(quiet: quiet)
    }

    /// A pill that is up gets new text. Only a new width moves the glass; the same width leaves a running morph
    /// alone.
    private func update(text: String, textWidth: CGFloat, width: CGFloat, from target: CGFloat, screen: NSScreen) {
        if self.face == .pleased { self.setFace(.calm, animated: true) }
        if self.text.string as? String != text {
            self.setFace(.curious(raised: Bool.random() ? .left : .right), animated: true, for: 12)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if !self.reduceMotion {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.18
                self.text.add(fade, forKey: "text")
            }
            self.layoutContent(textWidth: textWidth)
            self.text.string = text
            CATransaction.commit()
        }
        guard width != target else { return }

        self.generation += 1
        self.shownWidth = width
        // Start from where the glass is on screen now, also partway through an earlier morph.
        let visual = self.glass.layer?.presentation()?.frame.width ?? target
        let size = self.panelSize(forWidth: max(width, visual, target))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.glass.layer?.removeAllAnimations()
        self.panel.setFrame(self.panelFrame(size: size, on: screen), display: false)
        self.container.frame = NSRect(origin: .zero, size: size)
        self.glass.frame = self.pillFrame(width: visual, in: size)
        CATransaction.commit()
        self.morph(to: width, in: size)
        self.lookUp()
    }

    // MARK: Layout

    private func panelSize(forWidth width: CGFloat) -> CGSize {
        CGSize(
            width: width + Metrics.horizontalMargin(forWidth: width) * 2,
            height: Metrics.height + Metrics.verticalMargin * 2)
    }

    private func panelFrame(size: CGSize, on screen: NSScreen) -> NSRect {
        NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.visibleFrame.maxY - Metrics.height - Metrics.topGap - Metrics.verticalMargin,
            width: size.width,
            height: size.height)
    }

    private func pillFrame(width: CGFloat, in size: CGSize) -> NSRect {
        NSRect(x: (size.width - width) / 2, y: Metrics.verticalMargin, width: width, height: Metrics.height)
    }

    private func layoutContent(textWidth: CGFloat) {
        let textHeight = ceil(self.font.ascender - self.font.descender)
        // The eyes sit a little low, so eyes and brows together are centred.
        self.eyes.frame = CGRect(
            x: Metrics.padding,
            y: (Metrics.height - Metrics.eyes.height) / 2 - 1.5,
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
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 1.3, 0.55, 1)
            context.allowsImplicitAnimation = true
            self.glass.animator().frame = target
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Once the glass has its new width, the panel drops the room it kept for the wider one.
                guard let self, self.generation == token, let screen = NSScreen.screens.first else { return }
                let size = self.panelSize(forWidth: width)
                self.panel.setFrame(self.panelFrame(size: size, on: screen), display: false)
                self.container.frame = NSRect(origin: .zero, size: size)
                self.glass.frame = self.pillFrame(width: width, in: size)
            }
        }
    }

    // MARK: Motion

    /// Drops in from the top: it stretches out like a droplet on a spring, fades in and catches a glint. A quiet
    /// entrance (back after a capture, Reduce Motion, older macOS) only fades.
    private func playEntrance(quiet: Bool) {
        guard let layer = self.container.layer else { return }
        let full = self.fullMotion && !quiet
        layer.add(Self.basic("opacity", from: 0, to: 1, duration: full ? 0.16 : 0.12), forKey: "in.opacity")
        guard full else { return }
        let center = CGPoint(x: self.container.bounds.midX, y: self.container.bounds.midY)
        // Scale keeps the pill's centre fixed: translation = centre × (1 − scale), on the same spring as the scale.
        for (axis, spring, drop) in [("x", Self.entranceSpringX, 0.0), ("y", Self.entranceSpringY, 9.0)] {
            let c = Double(axis == "x" ? center.x : center.y)
            layer.add(Self.spring("transform.scale.\(axis)", spring, from: spring.from, to: 1), forKey: "in.s.\(axis)")
            let shift = Self.spring("transform.translation.\(axis)", spring, from: c * (1 - spring.from) + drop, to: 0)
            layer.add(shift, forKey: "in.t.\(axis)")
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
        self.lookUp()
    }

    /// Shrinks up and away into the top of the screen (or just fades), then the window leaves.
    private func playExit() {
        guard let layer = self.container.layer else { return }
        let fade = Self.basic("opacity", from: 1, to: 0, duration: self.fullMotion ? 0.26 : 0.2)
        Self.hold(fade)
        layer.add(fade, forKey: "out.opacity")
        guard self.fullMotion else { return }
        let center = CGPoint(x: self.container.bounds.midX, y: self.container.bounds.midY)
        for (axis, to, rise) in [("x", 0.5, 0.0), ("y", 0.7, 8.0)] {
            let c = Double(axis == "x" ? center.x : center.y)
            for (key, from, value) in [("scale", 1.0, to), ("translation", 0.0, c * (1 - to) + rise)] {
                let animation = Self.basic("transform.\(key).\(axis)", from: from, to: value, duration: 0.28)
                animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.85, 0.3)
                Self.hold(animation)
                layer.add(animation, forKey: "out.\(key).\(axis)")
            }
        }
    }

    private func startTicking() {
        guard self.ticker == nil else { return }
        self.ticks = 0
        self.nextBlink = Int.random(in: 20...35)
        self.nextGlance = Int.random(in: 40...60)
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.ticker = timer
    }

    private func stopTicking() {
        self.ticker?.invalidate()
        self.ticker = nil
    }

    private func tick() {
        guard self.shownWidth != nil else { return }
        self.dodge()
        self.ticks += 1
        if let calmAt = self.calmAt, self.ticks >= calmAt { self.setFace(.calm, animated: true) }
        guard !self.reduceMotion, self.face != .pleased else { return }
        if self.ticks >= self.nextBlink {
            self.blink(twice: Int.random(in: 0..<4) == 0)
            self.nextBlink = self.ticks + Int.random(in: 30...55)
        }
        if self.ticks >= self.nextGlance, self.face == .calm {
            self.glance(toLeft: Bool.random())
            self.nextGlance = self.ticks + Int.random(in: 45...80)
        }
    }

    /// Fades the pill while the user's real pointer is near, so it never hides what they look at or aim for.
    private func dodge() {
        let pill = self.glass.frame.offsetBy(dx: self.panel.frame.minX, dy: self.panel.frame.minY)
        let alpha = Self.alpha(pointer: NSEvent.mouseLocation, pill: pill)
        guard abs(self.panel.alphaValue - alpha) > 0.01 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            self.panel.animator().alphaValue = alpha
        }
    }

    /// Sets the face; a passing look goes back to calm after `ticks` ticks.
    private func setFace(_ face: PillFace, animated: Bool, for ticks: Int? = nil) {
        self.face = face
        self.calmAt = ticks.map { self.ticks + $0 }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated || self.reduceMotion)
        CATransaction.setAnimationDuration(0.22)
        self.leftEye.show(face)
        self.rightEye.show(face)
        CATransaction.commit()
    }

    /// The eyes shut to a small arc and open again; the brows dip with them.
    private func blink(twice: Bool) {
        for eye in [self.leftEye, self.rightEye] {
            eye.blink(at: CACurrentMediaTime())
            if twice { eye.blink(at: CACurrentMediaTime() + 0.3) }
        }
    }

    /// The eyes look to one side for a moment, with the brow on that side raised: curious.
    private func glance(toLeft: Bool) {
        for eye in [self.leftEye, self.rightEye] {
            eye.glance(by: toLeft ? -1.4 : 1.4)
        }
        self.setFace(.curious(raised: toLeft ? .left : .right), animated: true, for: 16)
    }

    /// Something new: the eyes pop wide for a moment.
    private func lookUp() {
        guard !self.reduceMotion else { return }
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [1, 1.25, 0.95, 1]
        pop.keyTimes = [0, 0.35, 0.7, 1]
        pop.duration = 0.38
        self.eyes.add(pop, forKey: "pop")
    }

    private func stopAnimations() {
        let parts = [self.leftEye, self.rightEye].flatMap(\.animatedLayers)
        for layer in [self.container.layer, self.glass.layer, self.eyes, self.glint, self.text] + parts {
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

    private static func spring(_ keyPath: String, _ spring: Spring, from: Double, to: Double) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.mass = spring.mass
        animation.stiffness = spring.stiffness
        animation.damping = spring.damping
        animation.duration = animation.settlingDuration
        return animation
    }

    /// Keeps an exit animation's last frame until the window is ordered out.
    private static func hold(_ animation: CAAnimation) {
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
    }
}

/// The pill's look. Calm while it works; surprised as it appears; curious (one brow up) when something new comes
/// along or it glances aside; pleased (eyes closed in happy arcs) once the work is done.
enum PillFace: Equatable {
    case calm
    case surprised
    case curious(raised: PillEye.Side)
    case pleased
}

/// One of the pill's eyes: a white eye with a big pupil and a catch light, a brow whose shape carries the
/// expression, a shut lid (a small arc) for blinks, and happy arcs for the pleased face. Short, one-shot animations.
@MainActor
final class PillEye {
    enum Side { case left, right }

    /// A brow as a thick, slightly curved stroke: the height of its outer and inner ends and how much it arches.
    struct Brow {
        let outer: CGFloat
        let inner: CGFloat
        let arch: CGFloat
    }

    static let calm = Brow(outer: 10.1, inner: 10.5, arch: 0.9)
    static let surprised = Brow(outer: 11.6, inner: 12, arch: 1.6)
    static let raised = Brow(outer: 11.5, inner: 11.1, arch: 1.9)
    static let flat = Brow(outer: 10, inner: 9.8, arch: 0.3)
    static let pleased = Brow(outer: 10.3, inner: 10.9, arch: 1.3)

    let side: Side
    let root = CALayer()
    /// The open eye (white, pupil, catch light); a blink squeezes it shut.
    let open = CALayer()
    /// Pupil and catch light, which glance together.
    let iris = CALayer()
    let lid = CAShapeLayer()
    let happy = CAShapeLayer()
    let brow = CAShapeLayer()

    var animatedLayers: [CALayer?] {
        [self.open, self.iris, self.lid, self.happy, self.brow]
    }

    init(side: Side) {
        self.side = side
        let size = ActivityPillPanelSurface.Metrics.eye
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let white = NSColor(white: 0.98, alpha: 1).cgColor
        self.open.frame = bounds
        let ball = CAShapeLayer()
        ball.path = CGPath(ellipseIn: bounds, transform: nil)
        ball.fillColor = white
        self.iris.frame = bounds
        let pupilSize: CGFloat = 4.6
        let pupilRect = CGRect(x: (size - pupilSize) / 2, y: size * 0.2, width: pupilSize, height: pupilSize)
        let pupil = CAShapeLayer()
        pupil.path = CGPath(ellipseIn: pupilRect, transform: nil)
        pupil.fillColor = NSColor(srgbRed: 0.09, green: 0.1, blue: 0.16, alpha: 1).cgColor
        let sparkle = CAShapeLayer()
        sparkle.path = CGPath(
            ellipseIn: CGRect(x: pupilRect.midX + 0.3, y: pupilRect.midY + 0.4, width: 1.4, height: 1.4),
            transform: nil)
        sparkle.fillColor = white
        self.iris.addSublayer(pupil)
        self.iris.addSublayer(sparkle)
        self.open.addSublayer(ball)
        self.open.addSublayer(self.iris)

        // A shut eye: the lower half of a circle (y grows upward here).
        let shut = CGMutablePath()
        shut.addArc(
            center: CGPoint(x: size / 2, y: size * 0.6),
            radius: size * 0.42,
            startAngle: .pi,
            endAngle: 2 * .pi,
            clockwise: false)
        self.lid.path = shut
        self.lid.opacity = 0
        // A happy, closed eye: the upper half of a circle, like ^.
        let smile = CGMutablePath()
        smile.addArc(
            center: CGPoint(x: size / 2, y: size * 0.32),
            radius: size * 0.4,
            startAngle: 0,
            endAngle: .pi,
            clockwise: false)
        self.happy.path = smile
        self.happy.opacity = 0
        for (stroke, width) in [(self.lid, 1.6), (self.happy, 1.8), (self.brow, 1.7)] {
            stroke.strokeColor = white
            stroke.fillColor = nil
            stroke.lineWidth = width
            stroke.lineCap = .round
        }
        self.brow.frame = bounds
        self.brow.path = self.browPath(Self.calm)

        self.root.addSublayer(self.open)
        self.root.addSublayer(self.lid)
        self.root.addSublayer(self.happy)
        self.root.addSublayer(self.brow)
    }

    /// Shows a face; inside an animating transaction the brow reshapes and the eyes cross-fade.
    func show(_ face: PillFace) {
        let brow: Brow = switch face {
        case .calm: Self.calm
        case .surprised: Self.surprised
        case let .curious(raised): raised == self.side ? Self.raised : Self.flat
        case .pleased: Self.pleased
        }
        self.brow.path = self.browPath(brow)
        self.open.opacity = face == .pleased ? 0 : 1
        self.happy.opacity = face == .pleased ? 1 : 0
    }

    /// The brow's stroke from its outer to its inner end (the inner end faces the other eye).
    private func browPath(_ brow: Brow) -> CGPath {
        let size = ActivityPillPanelSurface.Metrics.eye
        let outerX: CGFloat = self.side == .left ? 0.6 : size - 0.6
        let innerX: CGFloat = self.side == .left ? size - 0.6 : 0.6
        let path = CGMutablePath()
        path.move(to: CGPoint(x: outerX, y: brow.outer))
        path.addQuadCurve(
            to: CGPoint(x: innerX, y: brow.inner),
            control: CGPoint(x: size / 2, y: max(brow.outer, brow.inner) + brow.arch))
        return path
    }

    func blink(at time: CFTimeInterval) {
        let times: [NSNumber] = [0, 0.35, 0.6, 1]
        func step(_ keyPath: String, _ values: [Double]) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.keyTimes = times
            animation.beginTime = time
            animation.duration = 0.22
            return animation
        }
        let key = "blink.\(time)"
        self.open.add(step("transform.scale.y", [1, 0.12, 0.12, 1]), forKey: key + ".squeeze")
        self.open.add(step("opacity", [1, 0, 0, 1]), forKey: key + ".open")
        self.lid.add(step("opacity", [0, 1, 1, 0]), forKey: key + ".lid")
        self.brow.add(step("transform.translation.y", [0, -0.8, -0.8, 0]), forKey: key + ".brow")
    }

    func glance(by offset: Double) {
        let look = CAKeyframeAnimation(keyPath: "transform.translation.x")
        look.values = [0, offset, offset, 0]
        look.keyTimes = [0, 0.15, 0.8, 1]
        look.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
        look.duration = 1.6
        self.iris.add(look, forKey: "glance")
    }
}
