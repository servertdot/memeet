import SwiftUI
import AppKit

/// Native AppKit-backed single-line text/search field that:
/// 1. Focuses reliably on the very first click anywhere inside its bounds (including icon and padding),
///    even when hosted inside a transparent macOS window toolbar or when focus is in another control/app.
/// 2. Keeps its placeholder rendered in a static sibling label aligned to the exact same baseline so the
///    placeholder never shifts vertically when the field editor gains or loses focus.
struct InstantTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var iconName: String? = nil
    var iconSize: CGFloat = 12
    var fontSize: CGFloat = 12.5
    var horizontalPadding: CGFloat = 10
    var height: CGFloat = 28
    var showClearButton: Bool = true
    var helpText: String? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> InstantTextFieldContainer {
        let container = InstantTextFieldContainer(
            iconName: iconName,
            iconSize: iconSize,
            fontSize: fontSize,
            horizontalPadding: horizontalPadding,
            preferredHeight: height,
            showClearButton: showClearButton
        )
        container.textField.delegate = context.coordinator
        container.onClear = {
            context.coordinator.handleClear(in: container)
        }
        container.sync(
            text: text,
            placeholder: placeholder,
            showClearButton: showClearButton,
            helpText: helpText
        )
        return container
    }

    func updateNSView(_ nsView: InstantTextFieldContainer, context: Context) {
        context.coordinator.parent = self
        nsView.sync(
            text: text,
            placeholder: placeholder,
            showClearButton: showClearButton,
            helpText: helpText
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: InstantTextFieldContainer, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 220, height: height)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InstantTextField

        init(_ parent: InstantTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let newValue = field.stringValue
            if let container = field.superview as? InstantTextFieldContainer {
                container.updateVisibility(for: newValue, showClearButton: parent.showClearButton)
            }
            if parent.text != newValue {
                parent.text = newValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if !control.stringValue.isEmpty {
                    control.stringValue = ""
                    if let container = control.superview as? InstantTextFieldContainer {
                        container.updateVisibility(for: "", showClearButton: parent.showClearButton)
                    }
                    if !parent.text.isEmpty {
                        parent.text = ""
                    }
                } else {
                    control.window?.makeFirstResponder(nil)
                }
                return true
            }
            return false
        }

        func handleClear(in container: InstantTextFieldContainer) {
            container.textField.stringValue = ""
            container.updateVisibility(for: "", showClearButton: parent.showClearButton)
            if !parent.text.isEmpty {
                parent.text = ""
            }
            container.focusTextField(moveCaretToEnd: true)
        }
    }
}

final class InstantTextFieldContainer: NSView {
    let textField = NonDraggableTextField()
    let placeholderLabel = PassThroughLabel()
    private var iconView: PassThroughImageView?
    private let clearButton = NonDraggableButton()
    private var clearWidthConstraint: NSLayoutConstraint!
    private var clearLeadingConstraint: NSLayoutConstraint!
    private let preferredHeight: CGFloat
    var onClear: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: preferredHeight)
    }

    init(
        iconName: String?,
        iconSize: CGFloat,
        fontSize: CGFloat,
        horizontalPadding: CGFloat,
        preferredHeight: CGFloat,
        showClearButton: Bool
    ) {
        self.preferredHeight = preferredHeight
        super.init(frame: .zero)

        let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let textColor = NSColor.white.withAlphaComponent(0.94)
        let mutedColor = NSColor.white.withAlphaComponent(0.38)
        let placeholderColor = NSColor.white.withAlphaComponent(0.42)

        // Leading icon (optional)
        var leadingAnchorTarget: NSLayoutXAxisAnchor = leadingAnchor
        var leadingSpacing: CGFloat = horizontalPadding

        if let iconName {
            let iv = PassThroughImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            let cfg = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .regular)
            iv.image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
            iv.contentTintColor = mutedColor
            iv.imageScaling = .scaleProportionallyDown
            iv.setContentHuggingPriority(.required, for: .horizontal)
            iv.setContentCompressionResistancePriority(.required, for: .horizontal)
            addSubview(iv)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPadding),
                iv.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
            self.iconView = iv
            leadingAnchorTarget = iv.trailingAnchor
            leadingSpacing = 5
        }

        // Static placeholder label behind textField so it never jumps on focus
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.isEditable = false
        placeholderLabel.isSelectable = false
        placeholderLabel.isBordered = false
        placeholderLabel.isBezeled = false
        placeholderLabel.drawsBackground = false
        placeholderLabel.font = font
        placeholderLabel.textColor = placeholderColor
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.maximumNumberOfLines = 1
        placeholderLabel.cell?.usesSingleLineMode = true
        placeholderLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        placeholderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(placeholderLabel)

        // Editable text field (no built-in placeholder — placeholderLabel draws it cleanly)
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.isEditable = true
        textField.isSelectable = true
        textField.isBordered = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = font
        textField.textColor = textColor
        textField.placeholderString = nil
        textField.maximumNumberOfLines = 1
        textField.cell?.usesSingleLineMode = true
        textField.cell?.wraps = false
        textField.cell?.isScrollable = true
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(textField)

        // Clear button
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.isBordered = false
        clearButton.title = ""
        clearButton.bezelStyle = .inline
        let clearCfg = NSImage.SymbolConfiguration(pointSize: max(10.5, fontSize - 1), weight: .regular)
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear")?.withSymbolConfiguration(clearCfg)
        clearButton.contentTintColor = mutedColor
        clearButton.target = self
        clearButton.action = #selector(clearPressed)
        clearButton.setContentHuggingPriority(.required, for: .horizontal)
        clearButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(clearButton)

        clearWidthConstraint = clearButton.widthAnchor.constraint(equalToConstant: 0)
        clearLeadingConstraint = clearButton.leadingAnchor.constraint(equalTo: textField.trailingAnchor, constant: 0)

        NSLayoutConstraint.activate([
            textField.leadingAnchor.constraint(equalTo: leadingAnchorTarget, constant: leadingSpacing),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),

            placeholderLabel.leadingAnchor.constraint(equalTo: textField.leadingAnchor),
            placeholderLabel.trailingAnchor.constraint(equalTo: textField.trailingAnchor),
            placeholderLabel.centerYAnchor.constraint(equalTo: textField.centerYAnchor),

            clearLeadingConstraint,
            clearButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPadding),
            clearButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearWidthConstraint,
            clearButton.heightAnchor.constraint(equalToConstant: 16)
        ])

        updateVisibility(for: "", showClearButton: showClearButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func sync(text: String, placeholder: String, showClearButton: Bool, helpText: String?) {
        if textField.stringValue != text {
            textField.stringValue = text
        }
        if placeholderLabel.stringValue != placeholder {
            placeholderLabel.stringValue = placeholder
        }
        if toolTip != helpText {
            toolTip = helpText
            textField.toolTip = helpText
        }
        updateVisibility(for: text, showClearButton: showClearButton)
    }

    func updateVisibility(for text: String, showClearButton: Bool) {
        let isEmpty = text.isEmpty
        placeholderLabel.isHidden = !isEmpty
        let showClear = showClearButton && !isEmpty
        clearButton.isHidden = !showClear
        clearWidthConstraint.constant = showClear ? 16 : 0
        clearLeadingConstraint.constant = showClear ? 4 : 0
    }

    func focusTextField(moveCaretToEnd: Bool) {
        guard let window else { return }
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if window.firstResponder !== textField.currentEditor() {
            window.makeFirstResponder(textField)
        }
        if moveCaretToEnd, let editor = textField.currentEditor() as? NSTextView {
            let len = (textField.stringValue as NSString).length
            editor.setSelectedRange(NSRange(location: len, length: 0))
        }
    }

    override func mouseDown(with event: NSEvent) {
        focusTextField(moveCaretToEnd: true)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
        if !clearButton.isHidden {
            addCursorRect(clearButton.frame, cursor: .arrow)
        }
    }

    @objc private func clearPressed() {
        onClear?()
    }
}

final class NonDraggableTextField: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if let window, window.firstResponder !== currentEditor() {
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            window.makeFirstResponder(self)
            if let editor = currentEditor() as? NSTextView {
                // Place caret where clicked (or at start if empty) instead of selecting all text
                if stringValue.isEmpty {
                    editor.setSelectedRange(NSRange(location: 0, length: 0))
                } else {
                    editor.mouseDown(with: event)
                }
                return
            }
        }
        super.mouseDown(with: event)
    }
}

final class PassThroughLabel: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PassThroughImageView: NSImageView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class NonDraggableButton: NSButton {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
