import UIKit

/// The reader's quiet progress ring, shown whenever the visible page is being translated: a tiny bare ring in the
/// screen's bottom corner, no text. Stages fill it in order and each creeps on while it runs. It fades in, and fades
/// out only after a short grace, so turning to a page that is still translating keeps it up (the ring just eases
/// back) instead of blinking. One size, never takes touches; VoiceOver reads the stage.
@MainActor
final class ReaderTranslationStatusView: UIView {
    /// How far a stage fills the ring when it starts, where it creeps to, and how long the creep takes.
    private static func span(_ stage: PipelinePageStage) -> (start: CGFloat, end: CGFloat, seconds: TimeInterval) {
        switch stage {
        case .recognizing: (0.08, 0.3, 1.5)
        case .translating: (0.35, 0.85, 6)
        case .painting: (0.9, 0.97, 1)
        }
    }
    static let side: CGFloat = 11
    private static let shownAlpha: CGFloat = 0.7
    /// How long the ring stays after the wait ends, in case the next page starts waiting.
    private static let hideGrace: TimeInterval = 0.8

    private let track = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let failureIcon: UIImageView = {
        let view = UIImageView(image: UIImage(systemName: "exclamationmark.circle"))
        view.tintColor = UIColor.systemRed.withAlphaComponent(0.45)
        view.contentMode = .scaleAspectFit
        view.isHidden = true
        return view
    }()
    private var shownStage: PipelinePageStage?
    private var shownFailed = false
    private var wantsShown = false
    private var hideTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        alpha = 0
        accessibilityIdentifier = "reader.translation.status"
        isAccessibilityElement = true
        accessibilityTraits = .updatesFrequently
        // Bare ring in the reader's own tones (no plate), so it reads as part of the chrome on light or dark.
        for layer in [track, ring] {
            layer.fillColor = UIColor.clear.cgColor
            layer.lineWidth = 1.5
            layer.lineCap = .round
            self.layer.addSublayer(layer)
        }
        ring.strokeEnd = 0
        addSubview(failureIcon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        track.strokeColor = UIColor.tertiaryLabel.resolvedColor(with: traitCollection).cgColor
        ring.strokeColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
        let inset = bounds.insetBy(dx: 1, dy: 1)
        let path = UIBezierPath(arcCenter: CGPoint(x: inset.midX, y: inset.midY), radius: inset.width / 2,
                                startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
        for layer in [track, ring] {
            layer.frame = bounds
            layer.path = path
        }
        failureIcon.frame = bounds
    }

    static func text(_ stage: PipelinePageStage) -> String {
        switch stage {
        case .recognizing: NSLocalizedString("TRANSLATION_STATUS_RECOGNIZING")
        case .translating: NSLocalizedString("TRANSLATION_STATUS_TRANSLATING")
        case .painting: NSLocalizedString("TRANSLATION_STATUS_PAINTING")
        }
    }

    func update(_ stage: PipelinePageStage?, failed: Bool = false, failureMessage: String? = nil) {
        if let stage {
            shownFailed = false
            failureIcon.isHidden = true
            track.isHidden = false
            ring.isHidden = false
            advance(to: stage)
            present(true)
        } else if failed {
            shownStage = nil
            shownFailed = true
            track.isHidden = true
            ring.isHidden = true
            failureIcon.isHidden = false
            accessibilityLabel = failureMessage.map { NSLocalizedString("TRANSLATION_TITLE") + ": " + $0 } ?? NSLocalizedString("TRANSLATION_TITLE")
            present(true)
        } else {
            if shownFailed {
                shownFailed = false
                failureIcon.isHidden = true
                track.isHidden = false
                ring.isHidden = false
            }
            advance(to: nil)
            present(false)
        }
    }

    /// A new stage jumps the ring to its start and creeps on; the end (nil) fills it. A new wait starts empty.
    private func advance(to stage: PipelinePageStage?) {
        guard let stage else {
            if shownStage != nil { animateFill(to: 1, seconds: 0.15) }
            shownStage = nil
            return
        }
        guard stage != shownStage else { return }
        let startsWait = shownStage == nil
        shownStage = stage
        accessibilityLabel = Self.text(stage)
        let span = Self.span(stage)
        if startsWait {
            // A new page: empty when nothing shows; while the ring still shows, ease back instead of jumping.
            if wantsShown { animateFill(to: span.start, seconds: 0.25) } else { setFill(span.start) }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 260_000_000)
                guard let self, shownStage == stage else { return }
                animateFill(to: span.end, seconds: span.seconds)
            }
            return
        }
        let now = ring.presentation()?.strokeEnd ?? ring.strokeEnd
        if now < span.start { setFill(span.start) }
        animateFill(to: max(now, span.end), seconds: span.seconds)
    }

    private func setFill(_ value: CGFloat) {
        ring.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.strokeEnd = value
        CATransaction.commit()
    }

    private func animateFill(to value: CGFloat, seconds: TimeInterval) {
        let from = ring.presentation()?.strokeEnd ?? ring.strokeEnd
        ring.removeAllAnimations()
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = from
        animation.toValue = value
        animation.duration = seconds
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.strokeEnd = value
        CATransaction.commit()
        ring.add(animation, forKey: "fill")
    }

    private func present(_ shown: Bool) {
        if shown {
            hideTask?.cancel()
            hideTask = nil
            guard !wantsShown else { return }
            wantsShown = true
            superview?.bringSubviewToFront(self)
            isHidden = false
            fade(to: Self.shownAlpha)
        } else {
            guard wantsShown, hideTask == nil else { return }
            hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.hideGrace * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                hideTask = nil
                wantsShown = false
                fade(to: 0)
            }
        }
    }

    private func fade(to value: CGFloat) {
        UIView.animate(withDuration: 0.35, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.alpha = value
        } completion: { _ in
            if !self.wantsShown { self.isHidden = true }
        }
    }
}
