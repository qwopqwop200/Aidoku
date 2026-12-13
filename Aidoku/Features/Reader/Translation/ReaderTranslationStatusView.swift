import UIKit

/// When the reader's waiting pill shows: once a visible page has waited `delay` for its translation, so cached
/// and fast pages never flash it; once shown it stays at least `minimumShown`, so a page finishing just after it
/// appears does not blink it. Stage changes while waiting keep the clock; a new wait restarts it (or, while the
/// pill still shows, keeps it up).
struct ReaderTranslationStatusSchedule: Equatable {
    static let delay: TimeInterval = 1.0
    static let minimumShown: TimeInterval = 0.4
    private(set) var stage: PipelinePageStage?
    private(set) var waitingSince: TimeInterval?
    /// After the wait ended: the pill that appeared stays until then.
    private(set) var lingersUntil: TimeInterval?

    mutating func update(_ stage: PipelinePageStage?, now: TimeInterval) {
        let shown = isShown(at: now)
        self.stage = stage
        if stage == nil {
            if let waitingSince, now >= waitingSince + Self.delay {
                let until = waitingSince + Self.delay + Self.minimumShown
                lingersUntil = until > now ? until : nil
            }
            waitingSince = nil
        } else if waitingSince == nil {
            // A new wait while the pill still lingers keeps it up instead of hiding and re-showing it.
            waitingSince = shown ? now - Self.delay : now
            lingersUntil = nil
        }
    }

    func isShown(at now: TimeInterval) -> Bool {
        if stage == nil { return lingersUntil.map { now < $0 } ?? false }
        guard let waitingSince else { return false }
        return now - waitingSince >= Self.delay
    }

    /// When a still-waiting pill appears.
    var appearsAt: TimeInterval? { stage == nil ? nil : waitingSince.map { $0 + Self.delay } }
    /// When a pill kept up after its wait ended hides.
    var hidesAt: TimeInterval? { stage == nil ? lingersUntil : nil }
}

/// The reader's pill while the visible page waits for its translation: a spinner and the current stage. It
/// never takes touches.
@MainActor
final class ReaderTranslationStatusView: UIView {
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let label = UILabel()
    private var schedule = ReaderTranslationStatusSchedule()
    private var appearTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        accessibilityIdentifier = "reader.translation.status"
        isAccessibilityElement = true
        accessibilityTraits = .updatesFrequently
        backgroundColor = UIColor.black.withAlphaComponent(0.7)
        layer.cornerCurve = .continuous
        spinner.color = .white
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        let stack = UIStackView(arrangedSubviews: [spinner, label])
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    static func text(_ stage: PipelinePageStage) -> String {
        switch stage {
        case .recognizing: NSLocalizedString("TRANSLATION_STATUS_RECOGNIZING")
        case .translating: NSLocalizedString("TRANSLATION_STATUS_TRANSLATING")
        case .painting: NSLocalizedString("TRANSLATION_STATUS_PAINTING")
        }
    }

    func update(_ stage: PipelinePageStage?) {
        let now = ProcessInfo.processInfo.systemUptime
        schedule.update(stage, now: now)
        appearTask?.cancel()
        appearTask = nil
        if let stage {
            label.text = Self.text(stage)
            accessibilityLabel = label.text
        }
        present(schedule.isShown(at: now))
        // The next change on its own: a waiting pill appearing, or a lingering one hiding.
        guard let at = schedule.isShown(at: now) ? schedule.hidesAt : schedule.appearsAt else { return }
        appearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, at - now) * 1_000_000_000))
            // Any update cancels this task.
            guard let self, !Task.isCancelled else { return }
            present(schedule.isShown(at: ProcessInfo.processInfo.systemUptime))
        }
    }

    private func present(_ shown: Bool) {
        guard shown == isHidden else { return }
        isHidden = !shown
        if shown {
            superview?.bringSubviewToFront(self)
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
    }
}
