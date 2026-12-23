import AppKit
import CoreText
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
    /// Extra space between the right aligned size column and the kind column.
    static let columnGap: CGFloat = 8
}

/// Which columns fit. Pure, so it can be tested without a window.
enum ColumnFit {
    /// Smallest widths: dates and sizes in full (the widest value each can have), the name a
    /// usable stub.
    static let minimums: [FinderchenKit.SortOrder.Key: CGFloat] = {
        func width(_ text: String) -> CGFloat {
            ceil(NSAttributedString(string: text, attributes: [.font: ListMetrics.digitFont]).size().width)
        }
        let padding = ListMetrics.textPadding * 2
        return [
            .name: 120,
            .modified: width("88.88.88, 88:88") + padding + 4,
            .size: width("888,8 MB") + padding + ListMetrics.columnGap + 4,
            .kind: 90,
            .location: 90,
        ]
    }()

    /// Width the columns share: the clip view's width without the insets (of the scroll view and
    /// of the table's inset style) and the total spacing between the shown columns.
    static func available(contentWidth: CGFloat, insets: NSEdgeInsets, spacing: CGFloat) -> CGFloat {
        max(contentWidth - insets.left - insets.right - spacing, 0)
    }

    /// "Art" is hidden first, then "Größe", until the minimums fit. The column the list is sorted
    /// by never hides; if the space is still short, the name column keeps its minimum and the
    /// table may scroll sideways.
    /// With `withLocation` (a search) "Ort" stays, and "Geändert" gives way after "Art" and "Größe".
    static func hidden(
        available: CGFloat, minimums: [FinderchenKit.SortOrder.Key: CGFloat], sortedBy: FinderchenKit.SortOrder.Key? = nil,
        withLocation: Bool = false
    ) -> Set<FinderchenKit.SortOrder.Key> {
        var shown: [FinderchenKit.SortOrder.Key] = [.name, .modified, .size, .kind] + (withLocation ? [.location] : [])
        var hidden: Set<FinderchenKit.SortOrder.Key> = []
        let order: [FinderchenKit.SortOrder.Key] = ([.kind, .size] + (withLocation ? [.modified] : [])).filter { $0 != sortedBy }
        for key in order {
            if shown.reduce(0, { $0 + (minimums[$1] ?? 0) }) <= available { break }
            shown.removeAll { $0 == key }
            hidden.insert(key)
        }
        return hidden
    }
}

/// Row view that tells VoiceOver the whole row as one sentence. The cells inside draw
/// themselves into this row's layer instead of owning one each.
final class FileRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("fileRow")

    var item: FileItem?
    /// The place of a hit below the start folder, as the column "Ort" shows it; `nil` in a folder.
    var place: ((FileItem) -> String?)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        canDrawSubviewsIntoLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityLabel() -> String? {
        guard let item else { return nil }
        return Strings.accessibilityRow(
            name: FileNames.displayed(item.displayName),
            modified: Formatters.date(item.modified, now: Date()),
            size: Formatters.size(item.size),
            kind: FileKinds.name(for: item),
            location: place?(item))
    }
}

/// Text attributes for the three looks of a cell, made once.
final class TextStyle {
    enum Look { case normal, dimmed, selected }

    private let normal: [NSAttributedString.Key: Any]
    private let dimmed: [NSAttributedString.Key: Any]
    private let selected: [NSAttributedString.Key: Any]

    init(font: NSFont, color: NSColor, alignment: NSTextAlignment, lineBreak: NSLineBreakMode) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = lineBreak
        style.alignment = alignment
        func make(_ color: NSColor) -> [NSAttributedString.Key: Any] {
            [.font: font, .foregroundColor: color, .paragraphStyle: style]
        }
        normal = make(color)
        dimmed = make(.tertiaryLabelColor)
        selected = make(.alternateSelectedControlTextColor)
    }

    func attributes(_ look: Look) -> [NSAttributedString.Key: Any] {
        switch look {
        case .normal: normal
        case .dimmed: dimmed
        case .selected: selected
        }
    }

    static let name = TextStyle(font: ListMetrics.font, color: .labelColor, alignment: .left, lineBreak: .byTruncatingMiddle)
    static let dates = TextStyle(font: ListMetrics.digitFont, color: .secondaryLabelColor, alignment: .left, lineBreak: .byTruncatingTail)
    static let sizes = TextStyle(font: ListMetrics.digitFont, color: .secondaryLabelColor, alignment: .right, lineBreak: .byTruncatingTail)
    static let kinds = TextStyle(font: ListMetrics.font, color: .secondaryLabelColor, alignment: .left, lineBreak: .byTruncatingTail)
}

/// Base of the cells: they draw their content themselves (no subviews, no text fields), so
/// putting a row on screen costs one draw call per cell.
class DrawnCellView: NSTableCellView {
    /// Pale like hidden files: hidden, or cut.
    fileprivate(set) var dimmed = false

    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if backgroundStyle != oldValue { needsDisplay = true } }
    }

    fileprivate var look: TextStyle.Look {
        backgroundStyle == .emphasized ? .selected : (dimmed ? .dimmed : .normal)
    }

    override func isAccessibilityElement() -> Bool { false }
    override var isOpaque: Bool { false }
}

/// Icon and name.
final class NameCellView: DrawnCellView {
    static let identifier = NSUserInterfaceItemIdentifier("nameCell")

    private static let iconSize: CGFloat = 16
    private static let gap: CGFloat = 7
    nonisolated(unsafe) private static var badges: [String: NSImage] = [:]

    /// The alias badge in the text color of `look`, made once per look and appearance.
    static func badge(look: TextStyle.Look, dark: Bool) -> NSImage? {
        let key = "\(dark ? "D" : "L")\(look)"
        if let cached = badges[key] { return cached }
        guard let symbol = NSImage(systemSymbolName: "arrowshape.turn.up.right.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .bold))
        else { return nil }
        let color: NSColor = switch look {
        case .normal: .secondaryLabelColor
        case .dimmed: .tertiaryLabelColor
        case .selected: .alternateSelectedControlTextColor
        }
        var resolved = color.cgColor
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { resolved = color.cgColor }
        let fill = NSColor(cgColor: resolved) ?? color
        let tinted = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            fill.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        badges[key] = tinted
        return tinted
    }

    private(set) var text = ""
    private var icon: NSImage?
    private var isLink = false
    private var highlight: NSRange?
    /// Counts configurations; an icon that arrives for an older one is dropped.
    private var generation = 0

    /// `icon` gets the callback for a later, better icon and returns the one to show now.
    func configure(item: FileItem, filter: String, cut: Bool = false, icon provider: (_ update: @escaping (NSImage) -> Void) -> NSImage) {
        identifier = Self.identifier
        generation += 1
        let current = generation
        icon = provider { [weak self] image in
            if let self, self.generation == current {
                self.icon = image
                self.needsDisplay = true
            }
        }
        isLink = item.isSymlink || item.isAlias
        dimmed = item.isHidden || cut
        // A ":" on disk reads "/", as in the field in which the name is edited.
        text = FileNames.displayed(item.displayName)
        if !filter.isEmpty, let range = matchRange(of: filter, in: text) {
            highlight = NSRange(range, in: text)
        } else {
            highlight = nil
        }
        needsDisplay = true
    }

    /// Where the icon is drawn, in the cell's coordinates.
    var iconRect: NSRect {
        let side = Self.iconSize
        return NSRect(x: ListMetrics.sidePadding, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
    }

    override func draw(_ dirtyRect: NSRect) {
        let side = Self.iconSize
        let iconRect = iconRect
        icon?.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: dimmed ? 0.55 : 1)
        if isLink, let badge = Self.badge(look: look, dark: IconProvider.isDark(effectiveAppearance)) {
            let target = NSRect(x: iconRect.minX, y: iconRect.minY, width: 8, height: 8)
            badge.draw(in: target, from: .zero, operation: .sourceOver, fraction: 0.8)
        }
        let x = ListMetrics.sidePadding + side + Self.gap
        let rect = NSRect(
            x: x, y: ((bounds.height - ListMetrics.textHeight) / 2).rounded(),
            width: max(bounds.width - x - ListMetrics.sidePadding, 0), height: ListMetrics.textHeight)
        let attributes = TextStyle.name.attributes(look)
        guard let highlight else {
            (text as NSString).draw(in: rect, withAttributes: attributes)
            return
        }
        // Measuring with CoreText is far cheaper than with the string drawing API.
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.font: ListMetrics.font]))
        guard CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) <= rect.width else {
            // Truncated names: let the text system place the highlight.
            let styled = NSMutableAttributedString(string: text, attributes: attributes)
            styled.addAttributes([.backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black], range: highlight)
            styled.draw(in: rect)
            return
        }
        // The name fits: draw it, paint the hit over it and draw the name again, in black and
        // clipped to the hit.
        let start = CTLineGetOffsetForStringIndex(line, highlight.location, nil)
        let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(highlight), nil)
        let hitRect = NSRect(x: rect.minX + start, y: rect.minY - 1, width: end - start, height: rect.height + 1)
        (text as NSString).draw(in: rect, withAttributes: attributes)
        NSGraphicsContext.saveGraphicsState()
        hitRect.clip()
        NSColor.findHighlightColor.setFill()
        hitRect.fill()
        var hitAttributes = attributes
        hitAttributes[.foregroundColor] = NSColor.black
        (text as NSString).draw(in: rect, withAttributes: hitAttributes)
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// One line of secondary text.
final class TextCellView: DrawnCellView {
    enum Column { case modified, size, kind, location }

    private(set) var text = ""
    private var column = Column.modified

    func configure(_ text: String, column: Column, identifier: NSUserInterfaceItemIdentifier, hidden: Bool) {
        self.identifier = identifier
        self.column = column
        self.text = text
        dimmed = hidden
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let style: TextStyle
        var left = ListMetrics.textPadding
        var right = ListMetrics.textPadding
        switch column {
        case .modified: style = .dates
        case .size: style = .sizes; right += ListMetrics.columnGap
        case .kind: style = .kinds; left += ListMetrics.columnGap
        case .location: style = .kinds
        }
        let rect = NSRect(
            x: left, y: ((bounds.height - ListMetrics.textHeight) / 2).rounded(),
            width: max(bounds.width - left - right, 0), height: ListMetrics.textHeight)
        (text as NSString).draw(in: rect, withAttributes: style.attributes(look))
    }
}

/// Header title with room next to the neighbouring right aligned or left aligned column.
final class InsetHeaderCell: NSTableHeaderCell {
    var leftInset: CGFloat = 0
    var rightInset: CGFloat = 0

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        var frame = cellFrame
        frame.origin.x += leftInset
        frame.size.width = max(frame.width - leftInset - rightInset, 0)
        super.drawInterior(withFrame: frame, in: controlView)
    }
}
