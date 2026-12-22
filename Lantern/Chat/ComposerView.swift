// SPDX-License-Identifier: GPL-3.0-or-later

import UIKit
import UniformTypeIdentifiers

/// The message box under the chat: one floating row, a capsule that grows to six lines, with
/// Send/Stop inside its trailing end. Attach is a circle beside it on iPhone and iPad, and a
/// paperclip inside it on the Mac. Attached files and the "Editing message" note sit above the
/// text in the same panel. Liquid Glass on iOS 26 and later, a blurred material before.
final class ComposerView: UIView, UITextViewDelegate {
    let textView = ComposerTextView()
    /// Send, and Stop while this chat answers: a filled circle of one size, amber with a dark
    /// glyph when it can act, quiet grey when there's nothing to send.
    let sendButton = HitButton(configuration: .filled())
    /// Files and photos; its menu is set by the chat, which knows what the model can read.
    let attachButton = HitButton(configuration: .plain())
    private let placeholder = UILabel()
    private let editBanner = UIStackView()
    private let chipScroll = UIScrollView()
    private let chipStack = UIStackView()
    private var heightConstraint: NSLayoutConstraint!
    private lazy var tap = UIImpactFeedbackGenerator(style: .light, view: self)

    /// The row's height with one line in it, and how far Send sits from its edges.
    private static let rowHeight: CGFloat = Device.isMac ? 44 : 48
    private static let sendInset: CGFloat = Device.isMac ? 5 : 6
    private static var sendSize: CGFloat { rowHeight - 2 * sendInset }

    /// The chat's text column, which the panel reaches `sidePadding` past on each side.
    let columnGuide = UILayoutGuide()
    private var columnLeading: NSLayoutConstraint!
    private var columnTrailing: NSLayoutConstraint!
    /// Set by the chat from its own layout, so the panel lines up with the transcript.
    var columnInsets: (leading: CGFloat, trailing: CGFloat) = (16, 16) {
        didSet {
            columnLeading.constant = columnInsets.leading
            columnTrailing.constant = -columnInsets.trailing
        }
    }
    /// How far the panel reaches past the text column on each side.
    var sidePadding: CGFloat = 4 {
        didSet {
            paddingLeading.constant = -sidePadding
            paddingTrailing.constant = sidePadding
        }
    }
    private var paddingLeading: NSLayoutConstraint!
    private var paddingTrailing: NSLayoutConstraint!
    /// The space under the panel inside the composer.
    static let bottomPadding: CGFloat = 8

    var onSend: (() -> Void)?
    var onStop: (() -> Void)?
    /// Every edit, for drafts and pre-warming.
    var onTextChange: ((String) -> Void)?
    var onCancelEdit: (() -> Void)?
    /// After a chip's remove button.
    var onAttachmentsChange: (() -> Void)?
    var isRunning = false { didSet { if isRunning != oldValue { updateButton() } } }
    /// Files to send with the next message, shown as chips above the field.
    var attachments: [Attachment] = [] {
        didSet {
            renderChips()
            updateButton()
            announceAdded(since: oldValue)
        }
    }
    var canSend = true { didSet { updateButton() } }
    /// Shows "Editing message" above the field while a sent message is being edited.
    var isEditingMessage = false { didSet { editBanner.isHidden = !isEditingMessage } }

    var text: String {
        get { textView.text }
        set {
            textView.text = newValue
            textDidChange(notify: false)
        }
    }

    var placeholderText: String {
        get { placeholder.text ?? "" }
        set { placeholder.text = newValue }
    }

    init() {
        super.init(frame: .zero)
        setUpField()
        setUpSend()
        setUpAttach()
        setUpEditBanner()
        setUpChips()
        layOut()
        updateForTextSize()
        updateButton()
        // Dynamic Type changes the line height, and so the six-line limit.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.updateForTextSize()
            self.updateHeight()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Pieces

    private func setUpField() {
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.backgroundColor = .clear
        textView.textContainer.lineFragmentPadding = 0
        textView.isScrollEnabled = false
        textView.delegate = self
        // The field's height depends on its width: follow rotation, Stage Manager and the sidebar.
        textView.onWidthChange = { [weak self] in self?.updateHeight() }
        textView.accessibilityLabel = "Message"

        placeholder.font = textView.font
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = .quietLabel
        placeholder.numberOfLines = 1
        placeholder.isAccessibilityElement = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        textView.addSubview(placeholder)
    }

    private func setUpSend() {
        sendButton.configuration?.contentInsets = .zero
        sendButton.configuration?.cornerStyle = .capsule
        sendButton.isPointerInteractionEnabled = true
        sendButton.pointerStyleProvider = { button, _, _ in
            UIPointerStyle(effect: .highlight(UITargetedPreview(view: button)), shape: .roundedRect(button.bounds, radius: button.bounds.height / 2))
        }
        sendButton.configurationUpdateHandler = { [weak self] button in self?.styleSend(button) }
        #if targetEnvironment(macCatalyst)
        sendButton.preferredBehavioralStyle = .pad  // drawn by UIKit: a circle, not an AppKit bezel
        #endif
        sendButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            // A light tap to confirm the button did something; the keyboard's Return needs none.
            tap.impactOccurred(intensity: isRunning ? 0.8 : 0.5)
            if isRunning { onStop?() } else { onSend?() }
        }, for: .primaryActionTriggered)
    }

    private func setUpAttach() {
        if !Device.isMac {
            if #available(iOS 26, *) {
                attachButton.configuration = .glass()
            } else {
                attachButton.configuration = .gray()
                attachButton.configuration?.background.visualEffect = UIBlurEffect(style: .systemThickMaterial)
            }
            attachButton.configuration?.cornerStyle = .capsule
        }
        attachButton.configuration?.image = UIImage(systemName: "paperclip")
        attachButton.configuration?.contentInsets = .zero
        attachButton.configuration?.baseForegroundColor = Device.isMac ? .quietLabel : .label
        // One size, as its circle is; held at large text sizes, it's shown large with its name.
        attachButton.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: Device.isMac ? 14 : 18)
        attachButton.showsMenuAsPrimaryAction = true
        attachButton.isPointerInteractionEnabled = true
        attachButton.accessibilityLabel = "Attach"
        attachButton.toolTip = Device.isMac ? "Attach a File or Photo" : nil
        #if targetEnvironment(macCatalyst)
        attachButton.preferredBehavioralStyle = .pad
        #endif
    }

    private func setUpEditBanner() {
        let label = UILabel()
        label.text = "Editing message. Sending replaces it and everything after."
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .quietLabel
        label.numberOfLines = 0
        let cancel = HitButton(configuration: .plain())
        cancel.configuration?.title = "Cancel"
        cancel.configuration?.buttonSize = .small
        cancel.isPointerInteractionEnabled = true
        cancel.setContentHuggingPriority(.required, for: .horizontal)
        cancel.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancel.addAction(UIAction { [weak self] _ in self?.onCancelEdit?() }, for: .primaryActionTriggered)
        let icon = UIImageView(image: UIImage(systemName: "pencil"))
        icon.tintColor = .quietLabel
        icon.setContentHuggingPriority(.required, for: .horizontal)
        [icon, label, cancel].forEach(editBanner.addArrangedSubview)
        editBanner.spacing = 6
        editBanner.alignment = .center
        editBanner.isLayoutMarginsRelativeArrangement = true
        editBanner.directionalLayoutMargins = .init(top: 8, leading: 16, bottom: 0, trailing: 8)
        editBanner.isHidden = true
    }

    private func setUpChips() {
        chipStack.spacing = 6
        chipStack.translatesAutoresizingMaskIntoConstraints = false
        chipScroll.showsHorizontalScrollIndicator = false
        chipScroll.contentInset = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        chipScroll.addSubview(chipStack)
        chipScroll.isHidden = true
        NSLayoutConstraint.activate([
            chipStack.topAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.topAnchor, constant: 10),
            chipStack.bottomAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.bottomAnchor),
            chipStack.leadingAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.leadingAnchor),
            chipStack.trailingAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.trailingAnchor),
            chipStack.heightAnchor.constraint(equalTo: chipScroll.frameLayoutGuide.heightAnchor, constant: -10),
        ])
    }

    private func layOut() {
        let panel: UIVisualEffectView
        if #available(iOS 26, *) {
            panel = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        } else {
            panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
            panel.layer.borderWidth = 0.5
            panel.layer.borderColor = UIColor.separator.cgColor
            panel.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (panel: UIVisualEffectView, _) in
                panel.layer.borderColor = UIColor.separator.resolvedColor(with: panel.traitCollection).cgColor
            }
        }
        panel.layer.cornerRadius = Self.rowHeight / 2
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true

        // The text, and what's inside the panel beside it: Send always at the last line.
        let row = UIView()
        var views: [UIView] = [textView, sendButton]
        if Device.isMac { views.append(attachButton) }
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        let content = UIStackView(arrangedSubviews: [editBanner, chipScroll, row])
        content.axis = .vertical
        content.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(content)
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)

        addLayoutGuide(columnGuide)
        columnLeading = columnGuide.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16)
        columnTrailing = columnGuide.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16)
        heightConstraint = textView.heightAnchor.constraint(equalToConstant: Self.rowHeight)
        paddingTrailing = panel.trailingAnchor.constraint(equalTo: columnGuide.trailingAnchor, constant: sidePadding)
        paddingLeading = (Device.isMac ? panel : attachButton).leadingAnchor.constraint(equalTo: columnGuide.leadingAnchor, constant: -sidePadding)
        var constraints: [NSLayoutConstraint] = [
            paddingLeading,
            columnLeading!, columnTrailing!, heightConstraint!,
            sendButton.widthAnchor.constraint(equalToConstant: Self.sendSize),
            sendButton.heightAnchor.constraint(equalTo: sendButton.widthAnchor),
            panel.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.bottomPadding),
            paddingTrailing,
            content.topAnchor.constraint(equalTo: panel.contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor),
            textView.topAnchor.constraint(equalTo: row.topAnchor),
            textView.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            textView.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
            sendButton.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -Self.sendInset),
            sendButton.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -Self.sendInset),
            placeholder.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
            // The visible width, not the trailing anchor: a text view's anchors are its content's
            // edges, so a long placeholder ran on under the button.
            placeholder.widthAnchor.constraint(lessThanOrEqualTo: textView.frameLayoutGuide.widthAnchor),
            placeholder.centerYAnchor.constraint(equalTo: textView.frameLayoutGuide.centerYAnchor),
        ]
        if Device.isMac {
            constraints += [
                attachButton.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
                attachButton.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -6),
                attachButton.widthAnchor.constraint(equalToConstant: 32),
                attachButton.heightAnchor.constraint(equalToConstant: 32),
                textView.leadingAnchor.constraint(equalTo: attachButton.trailingAnchor, constant: 6),
            ]
        } else {
            attachButton.translatesAutoresizingMaskIntoConstraints = false
            addSubview(attachButton)
            constraints += [
                attachButton.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
                attachButton.widthAnchor.constraint(equalToConstant: Self.rowHeight),
                attachButton.heightAnchor.constraint(equalToConstant: Self.rowHeight),
                panel.leadingAnchor.constraint(equalTo: attachButton.trailingAnchor, constant: 8),
                textView.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 18),
            ]
        }
        NSLayoutConstraint.activate(constraints)

        // At accessibility text sizes the symbols are small for their text: touch and hold shows
        // each one large, with its name.
        addInteraction(UILargeContentViewerInteraction())
        for button in [attachButton, sendButton] {
            button.showsLargeContentViewer = true
            button.scalesLargeContentImage = true
        }
        attachButton.largeContentTitle = "Attach"
    }

    private var isAccessibilitySize: Bool { traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    private var lineHeight: CGFloat { textView.font?.lineHeight ?? 20 }

    /// One line sits in the middle of a row at least `rowHeight` tall.
    private func updateForTextSize() {
        let inset = max(10, ((Self.rowHeight - lineHeight) / 2).rounded(.down))
        textView.textContainerInset = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
    }

    /// The send circle's look for its state: amber with a dark glyph when it can act (never white
    /// on amber: 2.3:1), a grey circle with a faint glyph when there's nothing to send.
    private func styleSend(_ button: UIButton) {
        guard var config = button.configuration else { return }
        let diameter = Self.sendSize
        config.image = UIImage(systemName: isRunning ? "stop.fill" : "arrow.up")
        config.preferredSymbolConfigurationForImage = .init(pointSize: diameter * (isRunning ? 0.36 : 0.46), weight: isRunning ? .regular : .semibold)
        if button.isEnabled {
            config.baseBackgroundColor = GlowView.amber.withAlphaComponent(button.isHighlighted ? 0.7 : 1)
            config.baseForegroundColor = .black
        } else {
            config.baseBackgroundColor = .secondarySystemFill
            config.baseForegroundColor = .quietLabel
        }
        config.background.backgroundColorTransformer = nil
        config.imageColorTransformer = nil
        button.configuration = config
    }

    // MARK: - Text

    func textViewDidChange(_ textView: UITextView) { textDidChange(notify: true) }

    private func textDidChange(notify: Bool) {
        placeholder.isHidden = !textView.text.isEmpty
        updateHeight()
        updateButton()
        if notify { onTextChange?(textView.text) }
    }

    private func updateHeight() {
        let insets = textView.textContainerInset.top + textView.textContainerInset.bottom
        let minHeight = max(Self.rowHeight, ceil(lineHeight + insets))
        // Six lines, but at the largest text sizes six lines would cover most of an iPhone over
        // the keyboard: no more than a third of the window there, and always at least two lines.
        var maxHeight = lineHeight * 6 + insets
        if let window, isAccessibilitySize {
            maxHeight = max(lineHeight * 2 + insets, min(maxHeight, window.bounds.height / 3))
        }
        guard textView.bounds.width > 0 else {
            heightConstraint.constant = minHeight
            return
        }
        let fitting = textView.sizeThatFits(CGSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)).height
        heightConstraint.constant = min(max(minHeight, ceil(fitting)), maxHeight)
        textView.isScrollEnabled = fitting > maxHeight
    }

    private var hasText: Bool { !textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func updateButton() {
        let name = isRunning ? "stop.fill" : "arrow.up"
        sendButton.accessibilityLabel = isRunning ? "Stop" : "Send"
        sendButton.accessibilityUserInputLabels = isRunning ? ["Stop", "Stop answer"] : ["Send"]
        sendButton.largeContentTitle = sendButton.accessibilityLabel
        sendButton.largeContentImage = UIImage(systemName: name)
        sendButton.isEnabled = isRunning || (canSend && (hasText || !attachments.isEmpty))
        sendButton.setNeedsUpdateConfiguration()
    }

    private func renderChips() {
        chipStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for attachment in attachments {
            chipStack.addArrangedSubview(AttachmentChip(attachment) { [weak self] in
                self?.remove(attachment)
            })
        }
        chipScroll.isHidden = attachments.isEmpty
        chipScroll.accessibilityContainerType = .semanticGroup
        chipScroll.accessibilityLabel = attachments.count == 1 ? "1 attachment" : "\(attachments.count) attachments"
        if let last = chipStack.arrangedSubviews.last {
            layoutIfNeeded()
            chipScroll.scrollRectToVisible(last.frame, animated: false)
        }
    }

    private func remove(_ attachment: Attachment) {
        guard let index = attachments.firstIndex(where: { $0.id == attachment.id }) else { return }
        tap.impactOccurred(intensity: 0.5)
        attachments.remove(at: index)
        onAttachmentsChange?()
        // The chip VoiceOver was on is gone: go on to the next one, or back to the field.
        let chips = chipStack.arrangedSubviews.compactMap { $0 as? AttachmentChip }
        let next: UIView = chips.isEmpty ? textView : chips[min(index, chips.count - 1)].info
        UIAccessibility.post(notification: .layoutChanged, argument: next)
        UIAccessibility.post(notification: .announcement, argument: "Removed \(attachment.name)")
    }

    /// Files and photos come in from menus, drops and paste with nothing else to show they've
    /// arrived than a chip VoiceOver isn't on: say so.
    private func announceAdded(since old: [Attachment]) {
        let before = Set(old.map(\.id))
        let added = attachments.filter { !before.contains($0.id) }
        guard !added.isEmpty, UIAccessibility.isVoiceOverRunning else { return }
        let names = added.count == 1 ? added[0].name : "\(added.count) files"
        UIAccessibility.post(notification: .announcement, argument: "Attached \(names)")
    }
}

/// The message field. Tells the composer when its width changes, which only it knows for sure:
/// the composer's own layout runs before the stack view inside it has resized the field.
final class ComposerTextView: UITextView {
    var onWidthChange: (() -> Void)?
    /// Paste with an image or a PDF (and no text) on the pasteboard attaches it instead.
    var onPasteFiles: (([NSItemProvider]) -> Void)?
    private var lastWidth: CGFloat = 0

    private var pasteboardHasFiles: Bool {
        let board = UIPasteboard.general
        return !board.hasStrings && (board.hasImages || board.contains(pasteboardTypes: [UTType.pdf.identifier]))
    }

    override func paste(_ sender: Any?) {
        if let onPasteFiles, pasteboardHasFiles {
            onPasteFiles(UIPasteboard.general.itemProviders)
        } else {
            super.paste(sender)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteFiles != nil, pasteboardHasFiles { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            onWidthChange?()
        }
    }
}
