// SPDX-License-Identifier: GPL-3.0-or-later

import UIKit

/// An answer's Markdown, as `Markdown.render` made it: text in selectable text views, each code
/// block in a card of its own between them. Used by the transcript and by `CompareView`.
///
/// While a reply streams it's given the whole text again a few times a second: a piece that hasn't
/// changed is left alone, so a selection, a scrolled code block or a "Copied" stays put.
final class AnswerView: UIStackView {
    /// Of the text views (`textView(_:editMenuForTextIn:…)`, links).
    weak var textDelegate: UITextViewDelegate? {
        didSet { arrangedSubviews.forEach { ($0 as? UITextView)?.delegate = textDelegate } }
    }

    private enum Piece {
        case text(NSAttributedString)
        case code(CodeBlock, NSAttributedString)
    }

    private var shown: [NSAttributedString] = []

    init() {
        super.init(frame: .zero)
        axis = .vertical
        spacing = 12
    }

    required init(coder: NSCoder) { fatalError() }

    func show(_ answer: NSAttributedString) {
        let pieces = Self.pieces(of: answer)
        for (i, piece) in pieces.enumerated() {
            let old = i < arrangedSubviews.count ? arrangedSubviews[i] : nil
            switch piece {
            case .text(let text):
                let view = old as? AnswerTextView ?? place(AnswerTextView(), at: i)
                if !(i < shown.count && old === view && shown[i].isEqual(to: text)) { view.attributedText = text }
                view.delegate = textDelegate
                mark(view)
            case .code(let block, let text):
                let view = old as? CodeBlockView ?? place(CodeBlockView(), at: i)
                if !(i < shown.count && old === view && shown[i].string == text.string && view.title == block.title && view.font == text.font) {
                    view.show(block, text: text)
                }
            }
        }
        while arrangedSubviews.count > pieces.count { arrangedSubviews.last?.removeFromSuperview() }
        shown = pieces.map { switch $0 { case .text(let t): t; case .code(_, let t): t } }
    }

    /// Whether VoiceOver should expect the text to keep changing (it's being written).
    var isUpdating = false {
        didSet {
            for case let view as UITextView in arrangedSubviews { mark(view) }
        }
    }

    private func mark(_ view: UITextView) {
        if isUpdating { view.accessibilityTraits.insert(.updatesFrequently) } else { view.accessibilityTraits.remove(.updatesFrequently) }
    }

    /// For a reused cell: nothing still says "Copied" or is scrolled sideways.
    func reset() {
        for case let view as CodeBlockView in arrangedSubviews { view.reset() }
    }

    /// The height it needs at `width`, for SwiftUI.
    func height(forWidth width: CGFloat) -> CGFloat {
        let views = arrangedSubviews
        return views.reduce(0) { $0 + ceil($1.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height) }
            + spacing * CGFloat(max(0, views.count - 1))
    }

    private func place<V: UIView>(_ view: V, at index: Int) -> V {
        if index < arrangedSubviews.count { arrangedSubviews[index].removeFromSuperview() }
        insertArrangedSubview(view, at: index)
        return view
    }

    /// The text before, between and after the code blocks, without the line breaks at the joins.
    private static func pieces(of answer: NSAttributedString) -> [Piece] {
        var pieces: [Piece] = []
        let string = answer.string as NSString
        answer.enumerateAttribute(.lanternCode, in: NSRange(location: 0, length: answer.length)) { value, range, _ in
            if let block = value as? CodeBlock {
                pieces.append(.code(block, answer.attributedSubstring(from: range)))
                return
            }
            var range = range
            while range.length > 0, string.character(at: range.location) == 10 {
                range = NSRange(location: range.location + 1, length: range.length - 1)
            }
            while range.length > 0, string.character(at: NSMaxRange(range) - 1) == 10 { range.length -= 1 }
            guard range.length > 0 else { return }
            let text = NSMutableAttributedString(attributedString: answer.attributedSubstring(from: range))
            Markdown.padBlocksAtEdges(text)
            pieces.append(.text(text))
        }
        return pieces
    }
}

private extension NSAttributedString {
    var font: UIFont? { length > 0 ? attribute(.font, at: 0, effectiveRange: nil) as? UIFont : nil }
}

/// A piece of an answer's text, on TextKit 1 with `BlockLayoutManager` so tables, quotes and rules
/// are drawn behind it.
private final class AnswerTextView: UITextView {
    private let storage = NSTextStorage()  // the text view doesn't keep its own storage alive

    init() {
        let layout = BlockLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        styleReadOnly(self, style: .body, color: .label)
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// A code block: its language and a Copy button over the code, which scrolls sideways when its
/// lines are longer than the card is wide.
private final class CodeBlockView: UIView {
    private(set) var title = ""
    var font: UIFont? { code.font }
    private var block: CodeBlock?
    private let label = UILabel()
    private let copyButton = HitButton(configuration: .plain())
    private let scroll = UIScrollView()
    private let code = UITextView(usingTextLayoutManager: false)
    private var width: NSLayoutConstraint!
    private var height: NSLayoutConstraint!
    private var copied: Task<Void, Never>?
    private static let inset: CGFloat = 16
    /// Around the language, and so the header's height: it grows with the text.
    private static let headerInsets: (top: CGFloat, bottom: CGFloat) = (14, 10)

    init() {
        super.init(frame: .zero)
        backgroundColor = .card
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        clipsToBounds = true

        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .quietLabel
        styleCopy(done: false)
        copyButton.isPointerInteractionEnabled = true
        copyButton.tintColor = .quietLabel  // the Mac's symbols take the tint
        copyButton.showsHover()
        copyButton.addAction(UIAction { [weak self] _ in self?.copyCode() }, for: .primaryActionTriggered)

        styleReadOnly(code, style: .body, color: .label)
        code.dataDetectorTypes = []
        code.textContainer.widthTracksTextView = false
        code.textContainer.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        code.textContainer.lineBreakMode = .byClipping
        scroll.alwaysBounceHorizontal = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never

        scroll.addSubview(code)
        [label, copyButton, scroll].forEach(addSubview)
        [label, copyButton, scroll, code].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        width = code.widthAnchor.constraint(equalToConstant: 10)
        height = scroll.heightAnchor.constraint(equalToConstant: 20)
        let bottom = scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14)
        bottom.priority = .required - 1
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            label.topAnchor.constraint(equalTo: topAnchor, constant: Self.headerInsets.top),
            label.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -8),
            copyButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            copyButton.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            copyButton.heightAnchor.constraint(equalToConstant: 32),
            copyButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            scroll.topAnchor.constraint(equalTo: label.bottomAnchor, constant: Self.headerInsets.bottom),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottom, width, height,
            code.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            code.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            code.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: Self.inset),
            code.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -Self.inset),
            code.heightAnchor.constraint(equalTo: scroll.heightAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ block: CodeBlock, text: NSAttributedString) {
        self.block = block
        title = block.title
        label.text = block.title
        copyButton.accessibilityLabel = "Copy \(block.title) code"
        code.attributedText = text
        code.accessibilityLabel = "\(block.title) code"
        code.accessibilityValue = block.code
        // Not the layout manager's `usedRect`: on the Mac it's as wide as the container, ten million
        // points, and a view that wide draws nothing.
        let size = text.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).size
        width.constant = ceil(size.width) + 2
        height.constant = ceil(size.height) + 2
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: Self.headerInsets.top + ceil(label.intrinsicContentSize.height) + Self.headerInsets.bottom + height.constant + 14)
    }

    func reset() {
        copied?.cancel()
        styleCopy(done: false)
        scroll.contentOffset = .zero
    }

    private func styleCopy(done: Bool) {
        copyButton.configuration?.image = UIImage(systemName: done ? "checkmark" : "square.on.square")
        copyButton.configuration?.preferredSymbolConfigurationForImage = .init(textStyle: .footnote)
        copyButton.configuration?.baseForegroundColor = .quietLabel
        copyButton.configuration?.contentInsets = .zero
    }

    private func copyCode() {
        guard let block else { return }
        UIPasteboard.general.string = block.code
        UIAccessibility.post(notification: .announcement, argument: "Code copied")
        styleCopy(done: true)
        copied?.cancel()
        copied = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self?.styleCopy(done: false) }
        }
    }
}

/// Makes `view` a non-scrolling, selectable piece of text: partial selection, Copy, Look Up, and
/// tappable phone numbers, addresses and links.
func styleReadOnly(_ view: UITextView, style: UIFont.TextStyle, color: UIColor) {
    view.isEditable = false
    view.isScrollEnabled = false
    view.backgroundColor = .clear
    view.textContainerInset = .zero
    view.textContainer.lineFragmentPadding = 0
    view.font = .preferredFont(forTextStyle: style)
    view.textColor = color
    view.adjustsFontForContentSizeCategory = true
    view.dataDetectorTypes = [.phoneNumber, .address, .link]
}
