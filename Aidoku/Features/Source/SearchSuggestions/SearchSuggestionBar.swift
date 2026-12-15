import Combine
import UIKit

/// Suggestions as one row of chips above the keyboard, so the search results below stay visible.
/// The row goes away with the keyboard.
@MainActor
final class SearchSuggestionBar: UIInputView {
    let viewModel: SearchSuggestionsViewModel
    var onSelect: ((SearchSuggestionQuery, SearchSuggestion) -> Void)?
    private var observation: AnyCancellable?
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var rowHeight: CGFloat = 0

    init(viewModel: SearchSuggestionsViewModel) {
        self.viewModel = viewModel
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 0), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleHeight
        accessibilityLabel = NSLocalizedString("SEARCH_SUGGESTIONS", comment: "")
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        for view in [scrollView, stack] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(scrollView)
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])
        observation = viewModel.$suggestions.sink { [weak self] in self?.show($0) }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: rowHeight)
    }

    func attach(to field: UITextField) {
        field.inputAccessoryView = self
    }

    private func show(_ entries: [SearchSuggestion]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for entry in entries {
            stack.addArrangedSubview(chip(for: entry))
        }
        scrollView.setContentOffset(.zero, animated: false)
        let height: CGFloat = entries.isEmpty ? 0 : max(44, UIFont.preferredFont(forTextStyle: .subheadline).lineHeight + 22)
        guard height != rowHeight else { return }
        rowHeight = height
        invalidateIntrinsicContentSize()
    }

    private func chip(for entry: SearchSuggestion) -> UIButton {
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let secondary: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.secondaryLabel]
        let title = NSMutableAttributedString()
        if let namespace = entry.namespace, !namespace.isEmpty {
            title.append(NSAttributedString(string: namespace + " · ", attributes: secondary))
        }
        title.append(NSAttributedString(string: entry.text, attributes: [.font: font, .foregroundColor: UIColor.label]))
        if let count = entry.count, count >= 0 {
            title.append(NSAttributedString(string: "  " + count.formatted(.number.notation(.compactName)), attributes: secondary))
        }
        var configuration = UIButton.Configuration.gray()
        configuration.baseBackgroundColor = .systemGray4
        configuration.cornerStyle = .capsule
        configuration.attributedTitle = AttributedString(title)
        configuration.titleLineBreakMode = .byTruncatingTail
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            guard let self, let query = self.viewModel.query else { return }
            self.viewModel.dismiss()
            self.onSelect?(query, entry)
        })
        button.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        button.accessibilityLabel = title.string
        return button
    }
}
