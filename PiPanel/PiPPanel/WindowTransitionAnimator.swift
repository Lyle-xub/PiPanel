import AppKit
import CoreImage
import QuartzCore
import ScreenCaptureKit

/// Pure geometry calculations for GPU hero transitions between a source window and its PiP panel.
enum WindowTransitionGeometry {
    static let shadowPadding: CGFloat = 40
    static let maxCanvasWidth: CGFloat = 5200
    static let maxCanvasHeight: CGFloat = 3400

    /// Returns whether a hero morph from `sourceAppKitFrame` to `targetPanelFrame` makes visual
    /// sense (source is visible on a physical screen, distinct from target, and within canvas bounds).
    static func shouldUseHeroMorph(
        sourceAppKitFrame: CGRect,
        targetPanelFrame: CGRect,
        physicalAppKitFrames: [CGRect]
    ) -> Bool {
        guard sourceAppKitFrame.width >= 60, sourceAppKitFrame.height >= 60,
              targetPanelFrame.width >= 60, targetPanelFrame.height >= 60 else {
            return false
        }
        guard physicalAppKitFrames.contains(where: { $0.intersects(sourceAppKitFrame) }) else {
            return false
        }
        let union = sourceAppKitFrame.union(targetPanelFrame).insetBy(dx: -shadowPadding, dy: -shadowPadding)
        guard union.width <= maxCanvasWidth, union.height <= maxCanvasHeight else {
            return false
        }
        let delta = abs(sourceAppKitFrame.minX - targetPanelFrame.minX)
            + abs(sourceAppKitFrame.minY - targetPanelFrame.minY)
            + abs(sourceAppKitFrame.width - targetPanelFrame.width)
            + abs(sourceAppKitFrame.height - targetPanelFrame.height)
        return delta > 24
    }

    /// Computes the transparent compositor canvas frame and canvas-local start/end rects.
    static func canvasLayout(
        from startFrame: CGRect,
        to endFrame: CGRect
    ) -> (canvasFrame: CGRect, localStart: CGRect, localEnd: CGRect) {
        let canvas = startFrame.union(endFrame)
            .insetBy(dx: -shadowPadding, dy: -shadowPadding)
            .integral
        let localStart = startFrame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
        let localEnd = endFrame.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
        return (canvas, localStart, localEnd)
    }
}

/// Coordinates 120 Hz GPU-composited CoreAnimation spring transitions when a real macOS window
/// morphs into a floating PiP panel and when closing a PiP returns it to the desktop.
///
/// Using a single transient transparent overlay NSPanel with pure CALayer `CASpringAnimation`
/// avoids WindowServer's per-tick `NSWindow.setFrame` backing-store reallocations and runs at the
/// display's full ProMotion refresh rate even while Accessibility / ScreenCaptureKit work executes
/// asynchronously in the background.
@MainActor
final class WindowTransitionAnimator {
    static let shared = WindowTransitionAnimator()

    /// Handle allowing a session to cancel an in-flight transition cleanly (e.g. if the panel is
    /// closed or capture fails mid-flight).
    @MainActor
    final class Token {
        private var cancelHandler: (() -> Void)?
        private(set) var isCancelled = false

        fileprivate init(onCancel: @escaping () -> Void) {
            cancelHandler = onCancel
        }

        func cancel() {
            guard !isCancelled else { return }
            isCancelled = true
            let handler = cancelHandler
            cancelHandler = nil
            handler?()
        }

        fileprivate func disarm() {
            cancelHandler = nil
        }
    }

    private var activeOverlays: [UUID: NSPanel] = [:]

    private init() {}

    static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    static var shouldReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Captures a crisp, fast snapshot of `scWindow` before it leaves the physical screen.
    /// Bounded by `timeoutNanoseconds` so a slow app never stalls PiP creation.
    static func captureSnapshot(
        for windowInfo: WindowInfo,
        maxLongEdge: CGFloat = 760,
        timeoutNanoseconds: UInt64 = 90_000_000
    ) async -> CGImage? {
        guard !isRunningUnitTests else { return nil }
        let sourceSize = windowInfo.frame.size
        guard sourceSize.width > 0, sourceSize.height > 0 else { return nil }

        let filter = SCContentFilter(desktopIndependentWindow: windowInfo.scWindow)
        let config = SCStreamConfiguration()
        let scale = min(maxLongEdge / max(sourceSize.width, sourceSize.height), 2.0)
        config.width = max(Int((sourceSize.width * scale).rounded()), 2)
        config.height = max(Int((sourceSize.height * scale).rounded()), 2)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true

        return await withTaskGroup(of: CGImage?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    ) { image, _ in
                        continuation.resume(returning: image)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Converts a retained `CVPixelBuffer` (the panel's latest presented video frame) into a
    /// lightweight `CGImage` for the exit morph animation, reusing the shared Metal CIContext.
    static func makeImage(from pixelBuffer: CVPixelBuffer?) -> CGImage? {
        guard let pixelBuffer else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        return SharedCIContext.shared.createCGImage(ciImage, from: extent)
    }

    /// Plays the continuous hero morph from `sourceAppKitFrame` (covering the live source window)
    /// into `targetPanelFrame`.
    ///
    /// - Parameters:
    ///   - onSourceCovered: Called synchronously right after the overlay panel is ordered onscreen
    ///     covering `sourceAppKitFrame`, so the caller can immediately move the real window onto
    ///     the virtual display behind the morphing card without any visible vanish/pop.
    ///   - onComplete: Called when the spring morph lands at `targetPanelFrame` (unless cancelled),
    ///     just before the overlay is ordered out inside the same `CATransaction`.
    @discardableResult
    func animateEnterPiP(
        from sourceAppKitFrame: CGRect,
        to targetPanelFrame: CGRect,
        snapshot: CGImage?,
        targetCornerRadius: CGFloat,
        targetOpacity: CGFloat,
        panelShadowEnabled: Bool,
        onSourceCovered: () -> Void,
        onComplete: @escaping () -> Void
    ) -> Token? {
        guard !Self.isRunningUnitTests, !Self.shouldReduceMotion else {
            onSourceCovered()
            onComplete()
            return nil
        }

        let physicalAppKitFrames = NSScreen.screens
            .filter { !VirtualDisplayHost.isManagedDisplay($0) }
            .map(\.frame)
        guard WindowTransitionGeometry.shouldUseHeroMorph(
            sourceAppKitFrame: sourceAppKitFrame,
            targetPanelFrame: targetPanelFrame,
            physicalAppKitFrames: physicalAppKitFrames
        ) else {
            onSourceCovered()
            onComplete()
            return nil
        }

        let layout = WindowTransitionGeometry.canvasLayout(from: sourceAppKitFrame, to: targetPanelFrame)
        let id = UUID()
        let (overlayPanel, shadowLayer, cardLayer, sheenLayer) = makeMorphOverlay(
            canvasFrame: layout.canvasFrame,
            initialCardRect: layout.localStart,
            snapshot: snapshot,
            initialCornerRadius: 10,
            initialOpacity: 1.0,
            shadowEnabled: panelShadowEnabled
        )

        activeOverlays[id] = overlayPanel
        overlayPanel.orderFrontRegardless()
        overlayPanel.displayIfNeeded()

        // The source window is now pixel-covered by our card; start moving the real window away
        // immediately while the GPU smoothly springs the card to the PiP corner.
        onSourceCovered()

        let startCenter = CGPoint(x: layout.localStart.midX, y: layout.localStart.midY)
        let endCenter = CGPoint(x: layout.localEnd.midX, y: layout.localEnd.midY)
        let startBounds = CGRect(origin: .zero, size: layout.localStart.size)
        let endBounds = CGRect(origin: .zero, size: layout.localEnd.size)

        let springDuration: CFTimeInterval = 0.40
        let stiffness: CGFloat = 290
        let damping: CGFloat = 30

        var finished = false
        let cleanup: () -> Void = { [weak self] in
            guard !finished else { return }
            finished = true
            if let panel = self?.activeOverlays.removeValue(forKey: id) {
                panel.contentView?.layer?.removeAllAnimations()
                panel.orderOut(nil)
            }
        }
        let token = Token(onCancel: cleanup)

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                guard !token.isCancelled else { return }
                token.disarm()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                onComplete()
                cleanup()
                CATransaction.commit()
            }
        }

        // Update model values to final targets without implicit animations.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.position = endCenter
        shadowLayer.bounds = endBounds
        shadowLayer.shadowOpacity = panelShadowEnabled ? 0.36 : 0
        shadowLayer.shadowRadius = panelShadowEnabled ? 20 : 0
        cardLayer.position = CGPoint(x: endBounds.midX, y: endBounds.midY)
        cardLayer.bounds = endBounds
        cardLayer.cornerRadius = targetCornerRadius
        shadowLayer.opacity = Float(targetOpacity)
        sheenLayer.frame = endBounds
        sheenLayer.opacity = 0
        CATransaction.commit()

        // Position & size spring on shadow host (which moves cardLayer cleanly with it).
        let posAnim = makeSpring(keyPath: "position", from: startCenter, to: endCenter, stiffness: stiffness, damping: damping)
        let boundsAnim = makeSpring(keyPath: "bounds", from: startBounds, to: endBounds, stiffness: stiffness, damping: damping)
        shadowLayer.add(posAnim, forKey: "morphPosition")
        shadowLayer.add(boundsAnim, forKey: "morphBounds")

        // Card bounds & centered position inside shadow host.
        let cardBoundsAnim = makeSpring(keyPath: "bounds", from: startBounds, to: endBounds, stiffness: stiffness, damping: damping)
        let cardPosAnim = makeSpring(
            keyPath: "position",
            from: CGPoint(x: startBounds.midX, y: startBounds.midY),
            to: CGPoint(x: endBounds.midX, y: endBounds.midY),
            stiffness: stiffness,
            damping: damping
        )
        let cornerAnim = makeSpring(keyPath: "cornerRadius", from: CGFloat(10), to: targetCornerRadius, stiffness: stiffness, damping: damping)
        cardLayer.add(cardBoundsAnim, forKey: "morphCardBounds")
        cardLayer.add(cardPosAnim, forKey: "morphCardPos")
        cardLayer.add(cornerAnim, forKey: "morphCornerRadius")

        if panelShadowEnabled {
            let shadowOp = CABasicAnimation(keyPath: "shadowOpacity")
            shadowOp.fromValue = Float(0.14)
            shadowOp.toValue = Float(0.36)
            shadowOp.duration = springDuration * 0.75
            shadowOp.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            shadowLayer.add(shadowOp, forKey: "morphShadowOpacity")

            let shadowRad = CABasicAnimation(keyPath: "shadowRadius")
            shadowRad.fromValue = CGFloat(8)
            shadowRad.toValue = CGFloat(20)
            shadowRad.duration = springDuration * 0.75
            shadowRad.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            shadowLayer.add(shadowRad, forKey: "morphShadowRadius")
        }

        if abs(targetOpacity - 1.0) > 0.01 {
            let opacityAnim = CABasicAnimation(keyPath: "opacity")
            opacityAnim.fromValue = Float(1.0)
            opacityAnim.toValue = Float(targetOpacity)
            opacityAnim.duration = springDuration * 0.8
            opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            shadowLayer.add(opacityAnim, forKey: "morphOpacity")
        }

        // Subtle glass highlight pulse mid-flight for crisp visual continuity.
        let sheenOpacity = CAKeyframeAnimation(keyPath: "opacity")
        sheenOpacity.values = [0.0, 0.22, 0.0]
        sheenOpacity.keyTimes = [0.0, 0.35, 1.0]
        sheenOpacity.duration = springDuration
        sheenOpacity.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sheenLayer.add(sheenOpacity, forKey: "morphSheen")

        CATransaction.commit()

        // Hard safety net so the transient overlay can never outlive a stalled CA completion.
        DispatchQueue.main.asyncAfter(deadline: .now() + springDuration + 0.22) {
            MainActor.assumeIsolated {
                guard !token.isCancelled, !finished else { return }
                token.disarm()
                onComplete()
                cleanup()
            }
        }

        return token
    }

    /// Plays a fast, silky GPU reverse-morph when closing a PiP panel back to its source window.
    /// Non-blocking: the real `PiPPanelController` closes immediately while this click-through
    /// overlay bridges the visual gap until the restored source window lands.
    func animateExitPiP(
        from panelAppKitFrame: CGRect,
        to destinationAppKitFrame: CGRect?,
        snapshot: CGImage?,
        sourceCornerRadius: CGFloat,
        sourceOpacity: CGFloat,
        panelShadowEnabled: Bool
    ) {
        guard !Self.isRunningUnitTests, !Self.shouldReduceMotion,
              panelAppKitFrame.width >= 60, panelAppKitFrame.height >= 60 else { return }

        let targetFrame: CGRect
        if let destinationAppKitFrame,
           destinationAppKitFrame.width >= 60, destinationAppKitFrame.height >= 60,
           panelAppKitFrame.union(destinationAppKitFrame).width <= WindowTransitionGeometry.maxCanvasWidth {
            // Glide ~65% of the way toward the restoring window while dissolving softly so the
            // handoff feels responsive and never lingers over the restored app.
            targetFrame = interpolate(from: panelAppKitFrame, to: destinationAppKitFrame, t: 0.65)
        } else {
            // Gentle in-place spring shrink & fade when destination is off-screen.
            let shrunkW = panelAppKitFrame.width * 0.86
            let shrunkH = panelAppKitFrame.height * 0.86
            targetFrame = CGRect(
                x: panelAppKitFrame.midX - shrunkW / 2,
                y: panelAppKitFrame.midY - shrunkH / 2,
                width: shrunkW,
                height: shrunkH
            )
        }

        let layout = WindowTransitionGeometry.canvasLayout(from: panelAppKitFrame, to: targetFrame)
        let id = UUID()
        let (overlayPanel, shadowLayer, cardLayer, _) = makeMorphOverlay(
            canvasFrame: layout.canvasFrame,
            initialCardRect: layout.localStart,
            snapshot: snapshot,
            initialCornerRadius: sourceCornerRadius,
            initialOpacity: sourceOpacity,
            shadowEnabled: panelShadowEnabled
        )

        activeOverlays[id] = overlayPanel
        overlayPanel.orderFrontRegardless()

        let startCenter = CGPoint(x: layout.localStart.midX, y: layout.localStart.midY)
        let endCenter = CGPoint(x: layout.localEnd.midX, y: layout.localEnd.midY)
        let startBounds = CGRect(origin: .zero, size: layout.localStart.size)
        let endBounds = CGRect(origin: .zero, size: layout.localEnd.size)
        let duration: CFTimeInterval = 0.24
        let curve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        var finished = false
        let cleanup: () -> Void = { [weak self] in
            guard !finished else { return }
            finished = true
            if let panel = self?.activeOverlays.removeValue(forKey: id) {
                panel.contentView?.layer?.removeAllAnimations()
                panel.orderOut(nil)
            }
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated { cleanup() }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.position = endCenter
        shadowLayer.bounds = endBounds
        shadowLayer.opacity = 0
        cardLayer.position = CGPoint(x: endBounds.midX, y: endBounds.midY)
        cardLayer.bounds = endBounds
        cardLayer.cornerRadius = 10
        CATransaction.commit()

        let posAnim = CABasicAnimation(keyPath: "position")
        posAnim.fromValue = startCenter
        posAnim.toValue = endCenter
        posAnim.duration = duration
        posAnim.timingFunction = curve
        shadowLayer.add(posAnim, forKey: "exitPos")

        let boundsAnim = CABasicAnimation(keyPath: "bounds")
        boundsAnim.fromValue = startBounds
        boundsAnim.toValue = endBounds
        boundsAnim.duration = duration
        boundsAnim.timingFunction = curve
        shadowLayer.add(boundsAnim, forKey: "exitBounds")

        let cardBoundsAnim = CABasicAnimation(keyPath: "bounds")
        cardBoundsAnim.fromValue = startBounds
        cardBoundsAnim.toValue = endBounds
        cardBoundsAnim.duration = duration
        cardBoundsAnim.timingFunction = curve
        cardLayer.add(cardBoundsAnim, forKey: "exitCardBounds")

        let cardPosAnim = CABasicAnimation(keyPath: "position")
        cardPosAnim.fromValue = CGPoint(x: startBounds.midX, y: startBounds.midY)
        cardPosAnim.toValue = CGPoint(x: endBounds.midX, y: endBounds.midY)
        cardPosAnim.duration = duration
        cardPosAnim.timingFunction = curve
        cardLayer.add(cardPosAnim, forKey: "exitCardPos")

        let cornerAnim = CABasicAnimation(keyPath: "cornerRadius")
        cornerAnim.fromValue = sourceCornerRadius
        cornerAnim.toValue = CGFloat(10)
        cornerAnim.duration = duration
        cornerAnim.timingFunction = curve
        cardLayer.add(cornerAnim, forKey: "exitCorner")

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = Float(sourceOpacity)
        opacityAnim.toValue = Float(0)
        opacityAnim.duration = duration
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        shadowLayer.add(opacityAnim, forKey: "exitOpacity")

        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.12) {
            MainActor.assumeIsolated { cleanup() }
        }
    }

    private func makeMorphOverlay(
        canvasFrame: CGRect,
        initialCardRect: CGRect,
        snapshot: CGImage?,
        initialCornerRadius: CGFloat,
        initialOpacity: CGFloat,
        shadowEnabled: Bool
    ) -> (NSPanel, CALayer, CALayer, CAGradientLayer) {
        let panel = NSPanel(
            contentRect: canvasFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let rootView = NSView(frame: NSRect(origin: .zero, size: canvasFrame.size))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = rootView

        let shadowLayer = CALayer()
        shadowLayer.bounds = CGRect(origin: .zero, size: initialCardRect.size)
        shadowLayer.position = CGPoint(x: initialCardRect.midX, y: initialCardRect.midY)
        shadowLayer.opacity = Float(initialOpacity)
        if shadowEnabled {
            shadowLayer.shadowColor = NSColor.black.cgColor
            shadowLayer.shadowOpacity = 0.24
            shadowLayer.shadowRadius = 14
            shadowLayer.shadowOffset = CGSize(width: 0, height: -6)
        }

        let cardLayer = CALayer()
        cardLayer.bounds = shadowLayer.bounds
        cardLayer.position = CGPoint(x: shadowLayer.bounds.midX, y: shadowLayer.bounds.midY)
        cardLayer.cornerRadius = initialCornerRadius
        cardLayer.cornerCurve = .continuous
        cardLayer.masksToBounds = true
        cardLayer.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.92).cgColor
        cardLayer.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        cardLayer.borderWidth = 0.75
        if let snapshot {
            cardLayer.contents = snapshot
            cardLayer.contentsGravity = .resizeAspectFill
            cardLayer.minificationFilter = .trilinear
            cardLayer.magnificationFilter = .linear
        }

        let sheenLayer = CAGradientLayer()
        sheenLayer.frame = cardLayer.bounds
        sheenLayer.colors = [
            NSColor.white.withAlphaComponent(0.0).cgColor,
            NSColor.white.withAlphaComponent(0.32).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor,
        ]
        sheenLayer.startPoint = CGPoint(x: 0.0, y: 1.0)
        sheenLayer.endPoint = CGPoint(x: 1.0, y: 0.0)
        sheenLayer.opacity = 0
        cardLayer.addSublayer(sheenLayer)

        shadowLayer.addSublayer(cardLayer)
        rootView.layer?.addSublayer(shadowLayer)
        return (panel, shadowLayer, cardLayer, sheenLayer)
    }

    private func makeSpring(
        keyPath: String,
        from: Any,
        to: Any,
        stiffness: CGFloat,
        damping: CGFloat
    ) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.fromValue = from
        spring.toValue = to
        spring.mass = 1.0
        spring.stiffness = stiffness
        spring.damping = damping
        spring.initialVelocity = 0
        spring.duration = min(spring.settlingDuration, 0.44)
        return spring
    }

    private func interpolate(from a: CGRect, to b: CGRect, t: CGFloat) -> CGRect {
        CGRect(
            x: a.minX + (b.minX - a.minX) * t,
            y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t,
            height: a.height + (b.height - a.height) * t
        )
    }
}
