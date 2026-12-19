import AppKit
import QuartzCore

/// GPU-composited, immediately interruptible 135ms smooth caret overlay for TextKit 2 surfaces.
/// Automatically deactivates and falls back to native instant caret when disabled or when Reduce Motion is enabled.
@MainActor
final class SmoothCaretController {
    private static let moveAnimationKey = "leaf.smoothCaret.move"
    private static let blinkAnimationKey = "leaf.smoothCaret.blink"
    private static let caretWidth: CGFloat = 2.0

    let caretLayer = CALayer()

    private(set) var isActive: Bool = false
    private(set) var currentFrame: CGRect = .zero
    private(set) var lastMoveUsedAnimation: Bool = false
    private(set) var lastMoveDuration: TimeInterval = 0

    private weak var hostView: NSView?
    private var blinkTask: Task<Void, Never>?

    init() {
        caretLayer.cornerRadius = Self.caretWidth / 2.0
        caretLayer.zPosition = 50
        caretLayer.isHidden = true
        caretLayer.actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "opacity": NSNull(),
            "hidden": NSNull(),
            "backgroundColor": NSNull()
        ]
    }

    deinit {
        blinkTask?.cancel()
    }

    func attach(to view: NSView) {
        hostView = view
        view.wantsLayer = true
        if caretLayer.superlayer !== view.layer {
            view.layer?.addSublayer(caretLayer)
        }
    }

    /// Updates caret visibility and position. Returns `true` when the smooth caret overlay is actively rendering
    /// and the host NSTextView should suppress its native insertion point to avoid a double caret.
    @discardableResult
    func update(
        enabled: Bool,
        reduceMotion: Bool,
        isFocused: Bool,
        hasMarkedText: Bool,
        selectedRange: NSRange,
        caretColor: NSColor,
        animated: Bool,
        targetRectProvider: () -> CGRect?
    ) -> Bool {
        let shouldActivate = enabled && !reduceMotion && isFocused && !hasMarkedText && selectedRange.length == 0
        guard shouldActivate, let rawRect = targetRectProvider() else {
            deactivate(resetMetrics: !enabled || reduceMotion)
            return false
        }

        if let hostView, caretLayer.superlayer !== hostView.layer {
            hostView.wantsLayer = true
            hostView.layer?.addSublayer(caretLayer)
        }

        let targetRect = CGRect(
            x: floor(rawRect.minX),
            y: floor(rawRect.minY),
            width: Self.caretWidth,
            height: max(14.0, ceil(rawRect.height))
        )

        caretLayer.backgroundColor = caretColor.cgColor

        if !isActive {
            caretLayer.removeAllAnimations()
            caretLayer.frame = targetRect
            caretLayer.opacity = 1.0
            caretLayer.isHidden = false
            isActive = true
            currentFrame = targetRect
            lastMoveUsedAnimation = false
            lastMoveDuration = 0
            scheduleIdleBlink()
            return true
        }

        let moved = abs(targetRect.minX - currentFrame.minX) > 0.5
            || abs(targetRect.minY - currentFrame.minY) > 0.5
            || abs(targetRect.height - currentFrame.height) > 0.5

        guard moved else {
            caretLayer.isHidden = false
            if !animated {
                scheduleIdleBlink()
            }
            return true
        }

        if animated {
            let startFrame = caretLayer.presentation()?.frame ?? currentFrame
            let startPosition = CGPoint(x: startFrame.midX, y: startFrame.midY)
            let targetPosition = CGPoint(x: targetRect.midX, y: targetRect.midY)

            // Update model layer immediately so rapid consecutive keystrokes never queue or lag.
            caretLayer.frame = targetRect
            caretLayer.opacity = 1.0
            caretLayer.removeAnimation(forKey: Self.blinkAnimationKey)

            let positionAnim = CABasicAnimation(keyPath: "position")
            positionAnim.fromValue = NSValue(point: startPosition)
            positionAnim.toValue = NSValue(point: targetPosition)

            let sizeAnim = CABasicAnimation(keyPath: "bounds.size")
            sizeAnim.fromValue = NSValue(size: startFrame.size)
            sizeAnim.toValue = NSValue(size: targetRect.size)

            let group = CAAnimationGroup()
            group.animations = [positionAnim, sizeAnim]
            group.duration = LeafMotion.caretDuration
            group.timingFunction = LeafMotion.easeOutTimingFunction
            group.isRemovedOnCompletion = true

            caretLayer.add(group, forKey: Self.moveAnimationKey)
            lastMoveUsedAnimation = true
            lastMoveDuration = LeafMotion.caretDuration
        } else {
            caretLayer.removeAnimation(forKey: Self.moveAnimationKey)
            caretLayer.frame = targetRect
            caretLayer.opacity = 1.0
            lastMoveUsedAnimation = false
            lastMoveDuration = 0
        }

        currentFrame = targetRect
        caretLayer.isHidden = false
        scheduleIdleBlink()
        return true
    }

    func deactivate(resetMetrics: Bool = false) {
        blinkTask?.cancel()
        blinkTask = nil
        caretLayer.removeAllAnimations()
        caretLayer.isHidden = true
        isActive = false
        if resetMetrics {
            lastMoveUsedAnimation = false
            lastMoveDuration = 0
        }
    }

    private func scheduleIdleBlink() {
        blinkTask?.cancel()
        caretLayer.removeAnimation(forKey: Self.blinkAnimationKey)
        caretLayer.opacity = 1.0

        blinkTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled, let self, self.isActive, !self.caretLayer.isHidden else { return }
            let blink = CAKeyframeAnimation(keyPath: "opacity")
            blink.values = [1.0, 1.0, 0.0, 0.0, 1.0]
            blink.keyTimes = [0.0, 0.45, 0.52, 0.92, 1.0]
            blink.duration = 1.06
            blink.repeatCount = .infinity
            self.caretLayer.add(blink, forKey: Self.blinkAnimationKey)
        }
    }
}
