import AppKit

/// When this app was built. `scripts/build.sh` writes the time into Info.plist; builds made in
/// another way have none, and the about panel then leaves the line out.
enum BuildInfo {
    static let dateKey = "FinderchenBuildDate"

    static func date(in info: [String: Any]?) -> Date? {
        (info?[dateKey] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    /// What the standard about panel shows in addition to name, icon and version.
    static func aboutOptions(built date: Date?) -> [NSApplication.AboutPanelOptionKey: Any] {
        guard let date else { return [:] }
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        let text = NSAttributedString(string: Strings.built(at: Formatters.buildTime(date)), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: centered,
        ])
        return [.credits: text]
    }
}
