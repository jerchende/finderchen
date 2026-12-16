import AppKit
import FinderchenKit

enum ListMetrics {
    static let rowHeight: CGFloat = 24
    static let headerHeight: CGFloat = 26
    static let font = NSFont.systemFont(ofSize: 13)
    static let digitFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    static let textHeight: CGFloat = 16
    static let sidePadding: CGFloat = 6
    /// Header titles sit this far from the column edge; text cells use the same.
    static let textPadding: CGFloat = 3
}

/// Row view that tells VoiceOver the whole row as one sentence.
final class FileRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("fileRow")

    var item: FileItem?

    override func accessibilityLabel() -> String? {
        guard let item else { return nil }
        return Strings.accessibilityRow(
            name: item.displayName,
            modified: Formatters.date(item.modified, now: Date()),
            size: Formatters.size(item.size),
            kind: FileKinds.name(for: item))
    }
}

/// Icon and name, laid out by hand.
final class NameCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("nameCell")

    private static let iconSize: CGFloat = 16
    private static let gap: CGFloat = 7
    private static let badge: NSImage? = {
        let image = NSImage(systemSymbolName: "arrowshape.turn.up.right.fill", accessibilityDescription: nil)
        return image?.withSymbolConfiguration(.init(pointSize: 7, weight: .bold))
    }()
    private static let highlightBackground = NSColor(srgbRed: 0.953, green: 0.757, blue: 0.227, alpha: 1)
    private static let highlightText = NSColor(srgbRed: 0.114, green: 0.118, blue: 0.129, alpha: 1)
    private static let nameStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        return style
    }()

    private let iconView = NSImageView()
    private let badgeView = NSImageView()
    /// Counts configurations; an icon that arrives for an older one is dropped.
    private var generation = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        iconView.imageScaling = .scaleProportionallyDown
        badgeView.image = Self.badge
        badgeView.contentTintColor = .secondaryLabelColor
        let label = NSTextField(labelWithString: "")
        label.font = ListMetrics.font
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        addSubview(iconView)
        addSubview(badgeView)
        addSubview(label)
        textField = label
        imageView = iconView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `icon` gets the callback for a later, better icon and returns the one to show now.
    func configure(item: FileItem, filter: String, icon: (_ update: @escaping (NSImage) -> Void) -> NSImage) {
        generation += 1
        let current = generation
        iconView.image = icon { [weak self] image in
            if let self, self.generation == current { self.iconView.image = image }
        }
        badgeView.isHidden = !item.isSymlink
        let alpha: CGFloat = item.isHidden ? 0.55 : 1
        iconView.alphaValue = alpha
        textField?.alphaValue = alpha
        if !filter.isEmpty, let range = matchRange(of: filter, in: item.displayName) {
            let text = NSMutableAttributedString(string: item.displayName, attributes: [
                .font: ListMetrics.font, .paragraphStyle: Self.nameStyle,
            ])
            text.addAttributes([
                .backgroundColor: Self.highlightBackground, .foregroundColor: Self.highlightText,
            ], range: NSRange(range, in: item.displayName))
            textField?.attributedStringValue = text
        } else {
            textField?.stringValue = item.displayName
        }
    }

    override func layout() {
        super.layout()
        let side = Self.iconSize
        let iconY = ((bounds.height - side) / 2).rounded()
        iconView.frame = NSRect(x: ListMetrics.sidePadding, y: iconY, width: side, height: side)
        badgeView.frame = NSRect(x: ListMetrics.sidePadding, y: iconY, width: 8, height: 8)
        let textX = ListMetrics.sidePadding + side + Self.gap
        let height = ListMetrics.textHeight
        textField?.frame = NSRect(
            x: textX, y: ((bounds.height - height) / 2).rounded(),
            width: max(bounds.width - textX - ListMetrics.sidePadding, 0), height: height)
    }
}

/// One line of secondary text, laid out by hand.
final class TextCellView: NSTableCellView {
    init(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment, font: NSFont) {
        super.init(frame: .zero)
        self.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.font = font
        label.textColor = .secondaryLabelColor
        label.alignment = alignment
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        textField = label
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ text: String, hidden: Bool) {
        textField?.stringValue = text
        textField?.alphaValue = hidden ? 0.55 : 1
    }

    override func layout() {
        super.layout()
        let height = ListMetrics.textHeight
        textField?.frame = NSRect(
            x: ListMetrics.textPadding, y: ((bounds.height - height) / 2).rounded(),
            width: max(bounds.width - 2 * ListMetrics.textPadding, 0), height: height)
    }
}
