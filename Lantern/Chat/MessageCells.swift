// SPDX-License-Identifier: GPL-3.0-or-later

import LlamaKit
import UIKit

private func makeTextView(style: UIFont.TextStyle = .body, color: UIColor = .label) -> UITextView {
    let view = UITextView()
    styleReadOnly(view, style: style, color: color)
    return view
}

final class UserCell: UICollectionViewCell {
    private let bubble = UIView()
    private let textView = makeTextView()
    private let files = UIStackView()
    private let dateLabel = UILabel()
    private var renderedFiles: [Attachment]?
    private var belowDate: NSLayoutConstraint!
    private var atTop: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.directionalLayoutMargins.leading = 0
        contentView.directionalLayoutMargins.trailing = 0  // the section's readable-width insets are the margins
        bubble.backgroundColor = .userBubble
        bubble.layer.cornerRadius = 20
        bubble.layer.cornerCurve = .continuous
        bubble.translatesAutoresizingMaskIntoConstraints = false
        // The bubble takes the touches, so long-press and right-click open the message's menu.
        textView.isUserInteractionEnabled = false
        files.axis = .vertical
        files.alignment = .leading
        files.spacing = 4
        // The date note the model was given, shown small above the bubble.
        dateLabel.font = .preferredFont(forTextStyle: .caption2)
        dateLabel.adjustsFontForContentSizeCategory = true
        dateLabel.textColor = .quietLabel  // tertiary is under 3:1 in dark mode
        dateLabel.textAlignment = .right
        let content = UIStackView(arrangedSubviews: [files, textView])
        content.axis = .vertical
        content.spacing = 8
        content.translatesAutoresizingMaskIntoConstraints = false
        dateLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(dateLabel)
        contentView.addSubview(bubble)
        bubble.addSubview(content)
        atTop = bubble.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4)
        belowDate = bubble.topAnchor.constraint(equalTo: dateLabel.bottomAnchor, constant: 3)
        NSLayoutConstraint.activate([
            atTop,
            dateLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            dateLabel.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            dateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.layoutMarginsGuide.leadingAnchor),
            bubble.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            bubble.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.layoutMarginsGuide.leadingAnchor, constant: 48),
            content.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -10),
            content.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -16),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The bubble, for the context menu's preview.
    var previewView: UIView { bubble }

    func configure(_ message: StoredMessage, editing: Bool) {
        textView.text = message.content
        textView.isHidden = message.content.isEmpty
        if renderedFiles != message.attachments {
            renderedFiles = message.attachments
            files.arrangedSubviews.forEach { $0.removeFromSuperview() }
            (message.attachments ?? []).forEach { files.addArrangedSubview(AttachmentChip($0)) }
        }
        files.isHidden = !message.hasAttachments
        dateLabel.text = message.dateNote?.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
        dateLabel.isHidden = message.dateNote == nil
        atTop.isActive = dateLabel.isHidden
        belowDate.isActive = !dateLabel.isHidden
        bubble.alpha = editing ? 0.5 : 1
        let names = (message.attachments ?? []).map(\.name).joined(separator: ", ")
        accessibilityLabel = "You: \(message.content)" + (names.isEmpty ? "" : ". Attached: \(names)")
        accessibilityValue = editing ? "Editing" : nil
    }
}

/// What an answer's cell shows.
struct AssistantContent {
    var message: StoredMessage
    /// Set while this reply is being written.
    var live: LiveReply?
    var status: ReplyStatus?
    var thinkingExpanded = false
    /// The chat's last answer, with nothing else being written: Try Again is offered.
    var canRetry = false
    /// Buttons under an error: Retry, Download, Check the Mac.
    var errorActions: [UIAction] = []
}

final class AssistantCell: UICollectionViewCell, UITextViewDelegate {
    private let glow = GlowView()
    private let status = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let thoughtTail = UILabel()
    private let thinkingButton = UIButton(configuration: .plain())
    private let thinkingText = makeTextView(style: .callout, color: .quietLabel)
    /// The thought process, set off from the answer by a bar down its leading edge.
    private let thinkingBox = UIView()
    /// "Searched for “…”", "Searched your library for “…”": its menu lists each search's sources,
    /// which open in the browser, or for the library in the article reader. A reply that only read
    /// articles doesn't have it: they're `sources`, under the answer.
    private let searchButton = UIButton(configuration: .plain())
    private var renderedSearches: ([WebSearch], [LibraryLookup])?
    private let answer = AnswerView()
    /// The library articles the answer was written from, a card each.
    private let sources = UIStackView()
    private let errorLabel = UILabel()
    private let errorRow = UIStackView()
    private let footnote = UILabel()
    private let previousButton = HitButton(configuration: .plain())
    private let nextButton = HitButton(configuration: .plain())
    private let versionLabel = UILabel()
    private let keepButton = HitButton(configuration: .plain())
    private let copyButton = HitButton(configuration: .plain())
    /// Try Again, on the chat's last answer.
    private let retryButton = HitButton(configuration: .plain())
    private let moreButton = HitButton(configuration: .plain())
    /// Opens the comparison, on an answer that has one.
    private let compareButton = HitButton(configuration: .plain())
    private lazy var statusRow = UIStackView(arrangedSubviews: [glow, status])
    private lazy var versionRow = HitStackView(arrangedSubviews: [previousButton, versionLabel, nextButton])
    private lazy var footerButtons = HitStackView(arrangedSubviews: [compareButton, keepButton, copyButton, retryButton, moreButton])
    /// Keeps the buttons at the trailing edge while the footnote is on its own line below.
    private let footerSpacer = UIView()
    /// One row, or at accessibility text sizes a column (pager, then footnote, then buttons), so the
    /// footnote never gets squeezed down to a sliver beside 44 pt buttons.
    private lazy var footerRow = UIStackView(arrangedSubviews: [versionRow, footnote, footerSpacer, footerButtons])
    private lazy var body = UIStackView(arrangedSubviews: [
        statusRow, progress, thoughtTail, thinkingButton, thinkingBox, searchButton, answer, sources, errorLabel, errorRow, footerRow,
    ])
    /// The footnote moves under the row when beside the pager and buttons it would take more than two lines.
    private var footnoteBelow = false

    var onToggleThinking: (() -> Void)?
    /// -1 for the previous answer to this question, +1 for the next.
    var onSwitchVersion: ((Int) -> Void)?
    var onCompare: (() -> Void)?
    var onRetry: (() -> Void)?
    /// Keeps the answer, or lets it go.
    var onKeep: (() -> Void)?
    var onOpenArticle: ((ArticleRequest) -> Void)?
    /// The message's actions, built when a menu opens so they're never stale.
    var menuItems: (() -> [UIMenuElement])?

    private var text = ""
    private var renderedKey: String?

    /// The answer, for the context menu's preview.
    var previewView: UIView { answer.isHidden ? contentView : answer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.directionalLayoutMargins.leading = 0
        contentView.directionalLayoutMargins.trailing = 0  // the section's readable-width insets are the margins

        status.font = .preferredFont(forTextStyle: .callout)
        status.textColor = .quietLabel
        status.adjustsFontForContentSizeCategory = true
        status.numberOfLines = 0
        statusRow.spacing = 8
        statusRow.alignment = .center
        glow.setContentHuggingPriority(.required, for: .horizontal)
        progress.trackTintColor = .tertiarySystemFill
        progress.progressTintColor = GlowView.amber
        progress.isAccessibilityElement = false  // the status line says the percentage

        thoughtTail.font = .preferredFont(forTextStyle: .footnote)
        thoughtTail.adjustsFontForContentSizeCategory = true
        thoughtTail.textColor = .quietLabel  // tertiary is too faint for text read while it streams
        thoughtTail.numberOfLines = 2
        thoughtTail.accessibilityLabel = "Latest thought"

        var config = UIButton.Configuration.plain()
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
        config.imagePlacement = .trailing
        config.imagePadding = 4
        config.baseForegroundColor = .quietLabel
        config.preferredSymbolConfigurationForImage = .init(textStyle: .caption1)
        thinkingButton.configuration = config
        thinkingButton.contentHorizontalAlignment = .leading
        thinkingButton.isPointerInteractionEnabled = true
        thinkingButton.showsHover()
        thinkingButton.addAction(UIAction { [weak self] _ in self?.onToggleThinking?() }, for: .primaryActionTriggered)

        var search = config
        search.imagePlacement = .leading
        search.imagePadding = 6
        search.image = UIImage(systemName: "magnifyingglass")
        search.titleLineBreakMode = .byTruncatingTail
        searchButton.configuration = search
        searchButton.contentHorizontalAlignment = .leading
        searchButton.isPointerInteractionEnabled = true
        searchButton.showsHover()
        searchButton.showsMenuAsPrimaryAction = true
        searchButton.isHidden = true

        let thinkingBar = UIView()
        thinkingBar.backgroundColor = .tertiaryLabel  // .separator all but vanishes in dark mode
        thinkingBar.layer.cornerRadius = 1
        thinkingBar.translatesAutoresizingMaskIntoConstraints = false
        thinkingText.translatesAutoresizingMaskIntoConstraints = false
        thinkingBox.addSubview(thinkingBar)
        thinkingBox.addSubview(thinkingText)
        NSLayoutConstraint.activate([
            thinkingBar.leadingAnchor.constraint(equalTo: thinkingBox.leadingAnchor, constant: 2),
            thinkingBar.widthAnchor.constraint(equalToConstant: 2),
            thinkingBar.topAnchor.constraint(equalTo: thinkingBox.topAnchor, constant: 2),
            thinkingBar.bottomAnchor.constraint(equalTo: thinkingBox.bottomAnchor, constant: -2),
            thinkingText.leadingAnchor.constraint(equalTo: thinkingBar.trailingAnchor, constant: 12),
            thinkingText.trailingAnchor.constraint(equalTo: thinkingBox.trailingAnchor),
            thinkingText.topAnchor.constraint(equalTo: thinkingBox.topAnchor),
            thinkingText.bottomAnchor.constraint(equalTo: thinkingBox.bottomAnchor),
        ])

        answer.textDelegate = self
        thinkingText.delegate = self
        sources.axis = .vertical
        sources.alignment = .leading
        sources.spacing = 8

        footnote.font = .preferredFont(forTextStyle: .caption2)
        footnote.textColor = .quietLabel  // tertiary is under 3:1 in dark mode
        footnote.adjustsFontForContentSizeCategory = true
        footnote.numberOfLines = 0

        for (button, symbol, label) in [(keepButton, "bookmark", "Keep"), (copyButton, "square.on.square", "Copy"),
                                        (retryButton, "arrow.clockwise", "Try Again"),
                                        (moreButton, "ellipsis", "More"),
                                        (previousButton, "chevron.left", "Previous answer"),
                                        (nextButton, "chevron.right", "Next answer")] {
            button.configuration?.image = UIImage(systemName: symbol)
            button.configuration?.contentInsets = .zero
            // Grows with the text, but not past its 44 pt target.
            button.configuration?.preferredSymbolConfigurationForImage = .init(font: UIFontMetrics(forTextStyle: .footnote)
                .scaledFont(for: .systemFont(ofSize: Device.isMac ? 11 : 13), maximumPointSize: 24))
            button.configuration?.baseForegroundColor = .quietLabel
            button.isPointerInteractionEnabled = true
            button.accessibilityLabel = label
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumTarget).isActive = true
            button.showsHover()
        }
        // The pager's frames are narrow, each with a 44 pt touch area that reaches into the space
        // beside it but never into a neighbour's: ‹ covers 0–44 (over the start of "1/2"), › starts
        // after the label and reaches into the gap before the footnote.
        for button in [previousButton, nextButton] {
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        }
        previousButton.hitOutsets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 20)
        nextButton.hitOutsets = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 16)
        for button in [keepButton, copyButton, retryButton, moreButton] {
            button.widthAnchor.constraint(equalToConstant: Device.isMac ? 30 : 44).isActive = true
        }
        copyButton.toolTip = Device.isMac ? "Copy" : nil
        retryButton.toolTip = Device.isMac ? "Try Again" : nil
        keepButton.addAction(UIAction { [weak self] _ in self?.onKeep?() }, for: .primaryActionTriggered)
        copyButton.addAction(UIAction { [weak self] _ in self?.copyAnswer() }, for: .primaryActionTriggered)
        retryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .primaryActionTriggered)
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.menuItems?() ?? [])
        }])
        #if targetEnvironment(macCatalyst)
        // Drawn by UIKit, its menu shown from it, as on the iPad. In the Mac's own style it's an
        // AppKit pull-down button whose face is its menu's first item: the uncached menu above
        // replaces that item each time it opens, and the symbol was gone once it closed.
        moreButton.preferredBehavioralStyle = .pad
        #endif
        // Its symbol in its own colour whatever the state: while its menu is up the button is
        // highlighted, and a plain button fades its symbol for that, to nothing on the Mac.
        moreButton.configurationUpdateHandler = { button in
            guard var config = button.configuration else { return }
            config.image = UIImage(systemName: "ellipsis")
            config.imageColorTransformer = UIConfigurationColorTransformer { _ in .quietLabel }
            button.configuration = config
        }
        var compare = UIButton.Configuration.plain()
        compare.title = "Compare"
        compare.image = UIImage(systemName: "rectangle.split.2x1")
        compare.imagePadding = 4
        compare.contentInsets = .zero
        compare.baseForegroundColor = .quietLabel
        compare.preferredSymbolConfigurationForImage = .init(textStyle: .caption1, scale: .small)
        compare.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .caption1)
            return attributes
        }
        compareButton.configuration = compare
        compareButton.isPointerInteractionEnabled = true
        if Device.isMac { compareButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6) }
        // On iPhone the row also holds the pager, the model and three buttons: the symbol alone.
        if UIDevice.current.userInterfaceIdiom == .phone {
            compareButton.configuration?.title = nil
            compareButton.configuration?.preferredSymbolConfigurationForImage = .init(textStyle: .footnote)
        }
        compareButton.showsHover()
        compareButton.accessibilityLabel = "Compare answers"
        compareButton.setContentHuggingPriority(.required, for: .horizontal)
        compareButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        compareButton.addAction(UIAction { [weak self] _ in self?.onCompare?() }, for: .primaryActionTriggered)
        compareButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            compareButton.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumTarget),
            compareButton.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumTarget),
        ])
        previousButton.addAction(UIAction { [weak self] _ in self?.onSwitchVersion?(-1) }, for: .primaryActionTriggered)
        nextButton.addAction(UIAction { [weak self] _ in self?.onSwitchVersion?(1) }, for: .primaryActionTriggered)
        versionLabel.font = .monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
        versionLabel.textColor = .quietLabel
        versionLabel.setContentHuggingPriority(.required, for: .horizontal)
        versionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)  // or the footnote squeezes "1/2" out
        versionRow.spacing = 4
        versionRow.alignment = .center
        footerButtons.spacing = Device.isMac ? 2 : 0
        footerButtons.setCustomSpacing(8, after: compareButton)
        // On the Mac a plain button's symbol takes the tint, not its foreground colour.
        for button in [thinkingButton, searchButton, previousButton, nextButton, compareButton, keepButton, copyButton, retryButton] {
            button.tintColor = .quietLabel
        }
        footerButtons.alignment = .center
        footerSpacer.isHidden = true
        for row in [versionRow, footerButtons] {
            row.setContentHuggingPriority(.required, for: .horizontal)
            row.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        layoutFooter()

        errorLabel.font = .preferredFont(forTextStyle: .callout)
        errorLabel.textColor = .systemRed
        errorLabel.numberOfLines = 0
        errorLabel.adjustsFontForContentSizeCategory = true
        errorRow.spacing = 8
        errorRow.alignment = .leading

        let stack = body
        stack.setCustomSpacing(-6, after: footerRow)  // a footnote moved below sits close under the 44 pt row
        stack.axis = .vertical
        stack.spacing = 8
        stack.alignment = .fill
        stack.setCustomSpacing(4, after: statusRow)
        stack.setCustomSpacing(Device.isMac ? 8 : 2, after: thinkingButton)
        stack.setCustomSpacing(14, after: thinkingBox)
        stack.setCustomSpacing(14, after: answer)
        stack.setCustomSpacing(4, after: sources)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            glow.widthAnchor.constraint(equalToConstant: 22),
            glow.heightAnchor.constraint(equalToConstant: 22),
        ])
        glow.stop()

        // Dynamic Type: render the Markdown again at the new sizes.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.renderAnswer()
            self.layoutFooter()
            self.versionLabel.font = .monospacedDigitSystemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: self.traitCollection).pointSize,
                weight: .regular)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A row beside the footnote normally; a column at accessibility text sizes.
    private func layoutFooter() {
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        footerRow.axis = large ? .vertical : .horizontal
        footerRow.alignment = large ? .leading : .center
        footerRow.spacing = large ? 4 : 10
        placeFootnote(width: body.bounds.width)
    }

    /// Beside the pager and buttons if it fits there in two lines, else on its own line under them.
    private func placeFootnote(width: CGFloat) {
        guard footerRow.axis == .horizontal, width > 0, let text = footnote.text, !text.isEmpty else {
            if footerRow.axis == .vertical || footnote.text?.isEmpty != false { moveFootnote(below: false) }
            return
        }
        var room = width
        for row in [versionRow, footerButtons] where !row.isHidden {
            room -= row.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width + footerRow.spacing
        }
        let font = footnote.font ?? .preferredFont(forTextStyle: .caption2)
        let height = room <= 40 ? .infinity : (text as NSString).boundingRect(
            with: CGSize(width: room, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
            attributes: [.font: font], context: nil).height
        moveFootnote(below: (height / font.lineHeight).rounded() > 2)
    }

    private func moveFootnote(below: Bool) {
        guard below != footnoteBelow else { return }
        footnoteBelow = below
        footnote.removeFromSuperview()
        if below, let i = body.arrangedSubviews.firstIndex(of: footerRow) {
            body.insertArrangedSubview(footnote, at: i + 1)
        } else {
            footerRow.insertArrangedSubview(footnote, at: 1)
        }
        footerSpacer.isHidden = !footnoteBelow
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize, withHorizontalFittingPriority horizontal: UILayoutPriority,
        verticalFittingPriority vertical: UILayoutPriority
    ) -> CGSize {
        placeFootnote(width: targetSize.width - contentView.layoutMargins.left - contentView.layoutMargins.right)
        return super.systemLayoutSizeFitting(targetSize, withHorizontalFittingPriority: horizontal,
                                             verticalFittingPriority: vertical)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        renderedKey = nil
        renderedSearches = nil
        answer.reset()
        copied?.cancel()
        showCopied(false)
    }

    func configure(_ content: AssistantContent) {
        let message = content.message
        let live = content.live
        let thinking = live?.thinking ?? message.thinking
        text = live?.text ?? message.content

        // While it's being written: the glow, what it's doing and for how long, and progress.
        let statusText = content.status?.text ?? (message.finished ? nil : "Interrupted: Lantern closed before this finished.")
        statusRow.isHidden = statusText == nil
        status.text = statusText
        status.accessibilityLabel = content.status?.accessibilityText
        if let s = content.status {
            glow.start()
            glow.intensity = s.intensity
        } else {
            glow.stop()
        }
        if let p = content.status?.progress {
            progress.isHidden = false
            progress.setProgress(Float(p), animated: true)
        } else {
            progress.isHidden = true
        }

        thinkingButton.isHidden = thinking.isEmpty
        let thinkingNow = live != nil && text.isEmpty
        thinkingButton.configuration?.title = thinkingNow ? "Thinking" : "Thought process"
        thinkingButton.configuration?.image = UIImage(systemName: content.thinkingExpanded ? "chevron.down" : "chevron.right")
        thinkingButton.accessibilityValue = content.thinkingExpanded ? "Shown" : "Hidden"
        thinkingBox.isHidden = thinking.isEmpty || !content.thinkingExpanded
        if !thinkingBox.isHidden, thinkingText.text != thinking { thinkingText.text = thinking }
        thoughtTail.isHidden = !(thinkingNow && !thinking.isEmpty && !content.thinkingExpanded)
        if !thoughtTail.isHidden { thoughtTail.text = Self.tail(of: thinking) }

        showSearches(live?.searches ?? message.searches ?? [], lookups: live?.lookups ?? message.lookups ?? [])

        answer.isHidden = text.isEmpty
        let before = renderedKey
        renderAnswer()
        if live != nil, renderedKey != before { glow.flicker() }
        answer.isUpdating = live != nil

        errorLabel.isHidden = message.error == nil
        errorLabel.text = message.error
        errorRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for action in live == nil ? content.errorActions : [] {
            var config = UIButton.Configuration.bordered()
            config.buttonSize = .small
            config.cornerStyle = .capsule
            config.imagePadding = 4
            let button = UIButton(configuration: config, primaryAction: action)
            button.isPointerInteractionEnabled = true
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumTarget).isActive = true
            errorRow.addArrangedSubview(button)
        }
        errorRow.addArrangedSubview(UIView())  // keeps the buttons at their natural width
        errorRow.isHidden = errorRow.arrangedSubviews.count == 1

        var notes: [String] = []
        if let f = message.footnote { notes.append(ReplyFootnote.shown(f)) }
        if UserDefaults.standard.bool(forKey: Engine.showStatsKey), let stats = message.metrics?.statsLine {
            notes.append(stats)
        }
        notes.removeAll(where: \.isEmpty)
        footnote.text = notes.joined(separator: " · ")

        let (versions, current) = message.allVersions
        versionRow.isHidden = versions.count < 2 || live != nil
        versionLabel.text = "\(current + 1)/\(versions.count)"
        previousButton.isEnabled = current > 0
        nextButton.isEnabled = current < versions.count - 1
        versionLabel.accessibilityLabel = "Answer \(current + 1) of \(versions.count)"
        previousButton.accessibilityValue = "\(current + 1) of \(versions.count)"
        nextButton.accessibilityValue = previousButton.accessibilityValue

        compareButton.isHidden = message.comparison == nil || live != nil
        copyButton.isHidden = text.isEmpty
        let isKept = message.kept != nil
        keepButton.isHidden = !message.finished || message.error != nil || text.isEmpty
        keepButton.configuration?.image = UIImage(systemName: isKept ? "bookmark.fill" : "bookmark")
        keepButton.configuration?.baseForegroundColor = isKept ? GlowView.amber : .quietLabel
        keepButton.tintColor = isKept ? GlowView.amber : .quietLabel
        keepButton.accessibilityLabel = isKept ? "Remove from Kept" : "Keep"
        keepButton.toolTip = Device.isMac ? keepButton.accessibilityLabel : nil
        retryButton.isHidden = !content.canRetry
        footerRow.isHidden = live != nil
        footnote.isHidden = live != nil  // also when it's below the row
        placeFootnote(width: body.bounds.width)
    }

    /// The articles the model read as cards under the answer, and one line over it for its web
    /// searches and for library lookups that read nothing: the sources are in its menu, a section
    /// per search or lookup, a row per page or article, or why it failed.
    private func showSearches(_ searches: [WebSearch], lookups: [LibraryLookup]) {
        if let rendered = renderedSearches, rendered.0 == searches, rendered.1 == lookups { return }
        renderedSearches = (searches, lookups)
        let read = Self.articlesRead(lookups)
        sources.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for request in read {
            sources.addArrangedSubview(SourceCard(request) { [weak self] in self?.openArticle(request) })
        }
        sources.isHidden = read.isEmpty
        // With cards, the line is only the web's.
        let lookups = read.isEmpty ? lookups : []
        searchButton.isHidden = searches.isEmpty && lookups.isEmpty
        guard !searchButton.isHidden else { return }
        let title = Self.searchTitle(searches, lookups: lookups)
        let failed = searches.allSatisfy { $0.error != nil } && lookups.allSatisfy { $0.error != nil }
        let library = searches.isEmpty
        searchButton.configuration?.title = title
        searchButton.configuration?.image = UIImage(systemName: library
            ? "books.vertical"
            : failed ? "exclamationmark.magnifyingglass" : "magnifyingglass")
        let pages = searches.reduce(0) { $0 + $1.results.count }
        let articles = lookups.reduce(0) { $0 + ($1.isRead ? ($1.error == nil ? 1 : 0) : $1.results.count) }
        var counts: [String] = []
        if pages > 0 { counts.append(pages == 1 ? "1 web page" : "\(pages) web pages") }
        if articles > 0 { counts.append(articles == 1 ? "1 article" : "\(articles) articles") }
        searchButton.accessibilityLabel = title
        searchButton.accessibilityValue = failed ? nil : counts.joined(separator: ", ")
        searchButton.accessibilityHint = "Shows the sources"
        let web: [UIMenuElement] = searches.map { search in
            let rows: [UIMenuElement] = if let error = search.error {
                [UIAction(title: error, attributes: .disabled) { _ in }]
            } else if search.results.isEmpty {
                [UIAction(title: "No results", attributes: .disabled) { _ in }]
            } else {
                search.results.compactMap { result in
                    guard let url = URL(string: result.url), Markdown.opens(url) else { return nil }
                    let site = url.host()?.replacingOccurrences(of: "www.", with: "") ?? result.url
                    return UIAction(title: result.title, subtitle: result.published.map { "\(site) · \($0)" } ?? site, image: UIImage(systemName: "safari")) { _ in
                        UIApplication.shared.open(url)
                    }
                }
            }
            return UIMenu(title: "“\(search.query)”", options: .displayInline, children: rows)
        }
        searchButton.menu = UIMenu(children: web + Self.libraryMenu(lookups) { [weak self] in self?.openArticle($0) })
    }

    /// Opens it with the answer it was read for, whose sentences the reader marks.
    private func openArticle(_ request: ArticleRequest) {
        var request = request
        request.answer = text
        onOpenArticle?(request)
    }

    /// The line's words. The web: "Searched for “…”", "Searched the web 3 times". The library, with
    /// nothing read: "Searched your library for “…”". Both: "Searched the web and your library". Or
    /// that it couldn't.
    static func searchTitle(_ searches: [WebSearch], lookups: [LibraryLookup]) -> String {
        let failed = searches.allSatisfy { $0.error != nil } && lookups.allSatisfy { $0.error != nil }
        if lookups.isEmpty {
            return failed ? "Couldn't search the web"
                : searches.count == 1 ? "Searched for “\(searches[0].query)”"
                : "Searched the web \(searches.count) times"
        }
        guard searches.isEmpty else { return failed ? "Couldn't search" : "Searched the web and your library" }
        if failed { return "Couldn't search your library" }
        let searched = lookups.filter(\.isSearch)
        switch searched.count {
        case 1: return "Searched your library for “\(searched[0].query ?? "")”"
        case 2: return "Searched your library twice"
        default: return "Searched your library \(searched.count) times"
        }
    }

    /// The articles a reply read, each once (two sections of one article are one article; the same
    /// title in two of the library's sources is two). Of the passages a search on a device brought
    /// back, the first three articles: the rest are in the answer's menu.
    static func articlesRead(_ lookups: [LibraryLookup]) -> [ArticleRequest] {
        var seen: Set<String> = []
        var read: [ArticleRequest] = []
        for lookup in lookups where lookup.error == nil {
            if lookup.isRead {
                let article = ArticleRequest(read: lookup)
                if seen.insert(article.id).inserted { read.append(article) }
            } else if lookup.passages == true {
                for result in lookup.results where read.count < 3 && seen.insert(result.id).inserted {
                    read.append(ArticleRequest(passages: result))
                }
            }
        }
        return read
    }

    /// What the library searches found and the reply didn't read, each article once, opening in the
    /// reader; and what failed.
    static func libraryMenu(_ lookups: [LibraryLookup], open: @escaping (ArticleRequest) -> Void) -> [UIMenuElement] {
        guard !lookups.isEmpty else { return [] }
        let warning = UIImage(systemName: "exclamationmark.triangle")
        var shown = Set(articlesRead(lookups).map(\.id))
        var rows: [UIMenuElement] = []
        for lookup in lookups {
            if let error = lookup.error {
                let what = lookup.isSearch ? "Couldn't search for “\(lookup.query ?? "")”" : lookup.title ?? lookup.id ?? "Article"
                rows.append(UIAction(title: what, subtitle: error, image: warning, attributes: .disabled) { _ in })
            }
            for result in lookup.results where shown.insert(result.id).inserted {
                rows.append(UIAction(title: result.title, subtitle: result.source, image: UIImage(systemName: "book.closed")) { _ in
                    open(lookup.passages == true ? ArticleRequest(passages: result)
                         : ArticleRequest(id: result.id, title: result.title, source: result.source))
                })
            }
        }
        if rows.isEmpty, shown.isEmpty { rows = [UIAction(title: "Nothing matched", attributes: .disabled) { _ in }] }
        return rows.isEmpty ? [] : [UIMenu(title: shown.isEmpty ? "" : "Found in Your Library", options: .displayInline, children: rows)]
    }

    private var copied: Task<Void, Never>?

    private func showCopied(_ done: Bool) {
        copyButton.configuration?.image = UIImage(systemName: done ? "checkmark" : "square.on.square")
    }

    private func copyAnswer() {
        UIPasteboard.general.string = text
        UIAccessibility.post(notification: .announcement, argument: "Copied")
        showCopied(true)
        copied?.cancel()
        copied = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self?.showCopied(false) }
        }
    }

    /// The last line or two of the thought stream, for under the status while it thinks.
    private static func tail(of thinking: String) -> String {
        let flat = thinking.split(whereSeparator: \.isNewline).suffix(3).joined(separator: " ")
        guard flat.count > 140 else { return flat }
        var cut = String(flat.suffix(140))
        if let space = cut.firstIndex(of: " ") { cut = String(cut[cut.index(after: space)...]) }
        return "…" + cut
    }

    private func renderAnswer() {
        let key = "\(traitCollection.preferredContentSizeCategory.rawValue)|\(text)"
        guard key != renderedKey else { return }
        renderedKey = key
        answer.show(Markdown.render(text, traits: traitCollection))
    }

    // MARK: - Links

    /// Only links that open a page, a message or a call (`Markdown.opens`), or that the system
    /// found itself (an address): the text views detect any scheme written out in the text.
    static func allows(_ item: UITextItem) -> Bool {
        guard case .link(let url) = item.content else { return true }
        return Markdown.opens(url) || url.scheme == "x-apple-data-detectors"
    }

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        Self.allows(textItem) ? defaultAction : nil
    }

    func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
        Self.allows(textItem) ? .init(menu: defaultMenu) : nil
    }

    // MARK: - The answer's own actions in its text menu

    /// Long-press or right-click on the answer's text selects it; its menu gets the answer's actions too.
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        let extra = textView === thinkingText ? [] : menuItems?() ?? []
        guard !extra.isEmpty else { return nil }
        return UIMenu(children: suggestedActions + [UIMenu(title: "Answer", options: .displayInline, children: extra)])
    }
}

/// A library article an answer was written from: a book, its title and where it's from. Opens the
/// article beside the chat (`ArticleReader`).
final class SourceCard: UIButton {
    init(_ article: ArticleRequest, open: @escaping () -> Void) {
        super.init(frame: .zero)
        var config = UIButton.Configuration.plain()
        config.background.backgroundColor = .card
        config.background.cornerRadius = 14
        config.image = Self.book(traitCollection)
        config.imagePadding = 10
        config.title = article.title
        config.subtitle = article.place
        config.titleAlignment = .leading
        config.titlePadding = 1
        config.titleLineBreakMode = .byTruncatingTail
        config.subtitleLineBreakMode = .byTruncatingTail
        config.baseForegroundColor = .label
        config.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 9, bottom: 9, trailing: 38)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .subheadline).bold()
            return attributes
        }
        config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .footnote)
            attributes.uiKit.foregroundColor = .quietLabel
            return attributes
        }
        configuration = config
        configurationUpdateHandler = { button in
            button.configuration?.background.backgroundColor = button.isHighlighted ? .tertiarySystemFill : .card
            button.configuration?.image = Self.book(button.traitCollection)  // called when they change, too
        }
        isPointerInteractionEnabled = true
        #if targetEnvironment(macCatalyst)
        preferredBehavioralStyle = .pad
        #endif
        addAction(UIAction { _ in open() }, for: .primaryActionTriggered)
        accessibilityLabel = "\(article.title), \(article.place)"
        accessibilityHint = "Opens the article"

        let chevron = UIImageView(image: UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption1).applying(UIImage.SymbolConfiguration(weight: .semibold))))
        chevron.tintColor = .quietLabel
        chevron.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)
        NSLayoutConstraint.activate([
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A dark book on an amber square.
    private static func book(_ traits: UITraitCollection) -> UIImage {
        let size = CGSize(width: 32, height: 32)
        return UIGraphicsImageRenderer(size: size).image { _ in
            GlowView.amber.resolvedColor(with: traits).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 8).fill()
            let glyph = UIImage(systemName: "book", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold))?
                .withTintColor(.black, renderingMode: .alwaysOriginal)
            guard let glyph else { return }
            glyph.draw(at: CGPoint(x: (size.width - glyph.size.width) / 2, y: (size.height - glyph.size.height) / 2))
        }
    }
}

/// The smallest a control's target gets: 44 pt for a finger, 28 for the Mac's pointer.
let minimumTarget: CGFloat = Device.isMac ? 28 : 44

extension UIView {
    /// The Mac: a faint rounded fill while the pointer is over the control, as a Mac's borderless
    /// buttons have. Nothing elsewhere, where the pointer effect does it.
    func showsHover(radius: CGFloat = 6) {
        #if targetEnvironment(macCatalyst)
        addGestureRecognizer(UIHoverGestureRecognizer(target: HoverFill.shared, action: #selector(HoverFill.hover(_:))))
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        #endif
    }
}

#if targetEnvironment(macCatalyst)
private final class HoverFill: NSObject {
    static let shared = HoverFill()

    @objc func hover(_ recognizer: UIHoverGestureRecognizer) {
        let inside = recognizer.state == .began || recognizer.state == .changed
        recognizer.view?.backgroundColor = inside ? .quaternarySystemFill : .clear
    }
}
#endif

/// A button whose touch and pointer target is at least 44 points square (28 on the Mac), however
/// small it looks.
final class HitButton: UIButton {
    var minimumHitSize: CGFloat = minimumTarget
    /// How far the touch area reaches past each edge, instead of growing evenly to `minimumHitSize`.
    var hitOutsets: UIEdgeInsets?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if let o = hitOutsets {
            return bounds.inset(by: UIEdgeInsets(top: -o.top, left: -o.left, bottom: -o.bottom, right: -o.right)).contains(point)
        }
        let dx = max(0, (minimumHitSize - bounds.width) / 2)
        let dy = max(0, (minimumHitSize - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }
}

/// A stack whose buttons' touch areas may reach past its own edges.
final class HitStackView: UIStackView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || arrangedSubviews.contains {
            !$0.isHidden && $0.isUserInteractionEnabled && $0.point(inside: convert(point, to: $0), with: event)
        }
    }
}
