import Foundation

// MARK: - Screen

public struct PhoneScreen: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var orientation: String { width > height ? "landscape" : "portrait" }
}

public enum PhoneScreenParser {
    /// Parses `wm size` output. An override size wins over the physical size.
    public static func parse(_ output: String) -> PhoneScreen? {
        var physical: PhoneScreen?
        var override: PhoneScreen?
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            let screen = size(in: text)
            if text.lowercased().hasPrefix("override") {
                override = screen
            } else if text.lowercased().hasPrefix("physical") {
                physical = screen
            }
        }
        return override ?? physical
    }

    private static func size(in line: String) -> PhoneScreen? {
        guard let match = line.range(of: #"(\d+)x(\d+)"#, options: .regularExpression) else {
            return nil
        }
        let parts = line[match].split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
        return PhoneScreen(width: parts[0], height: parts[1])
    }
}

// MARK: - Snapshot

public struct PhoneSnapshotItem: Codable, Equatable, Sendable {
    public let index: Int
    public let role: String
    public let label: String
    public let text: String?
    public let resourceID: String?
    public let contentDescription: String?
    public let className: String?
    public let bounds: UIBounds
    public let clickable: Bool
    public let enabled: Bool

    public init(
        index: Int,
        role: String,
        label: String,
        text: String? = nil,
        resourceID: String? = nil,
        contentDescription: String? = nil,
        className: String? = nil,
        bounds: UIBounds,
        clickable: Bool = false,
        enabled: Bool = true
    ) {
        self.index = index
        self.role = role
        self.label = label
        self.text = text
        self.resourceID = resourceID
        self.contentDescription = contentDescription
        self.className = className
        self.bounds = bounds
        self.clickable = clickable
        self.enabled = enabled
    }

    public var centerX: Int { bounds.centerX }
    public var centerY: Int { bounds.centerY }

    public func matches(text: String? = nil, id: String? = nil, desc: String? = nil) -> Bool {
        if let text, !text.isEmpty {
            let hit = self.text?.localizedCaseInsensitiveContains(text) == true
                || label.localizedCaseInsensitiveContains(text)
            if !hit { return false }
        }
        if let id, !id.isEmpty {
            guard resourceID?.localizedCaseInsensitiveContains(id) == true else { return false }
        }
        if let desc, !desc.isEmpty {
            guard contentDescription?.localizedCaseInsensitiveContains(desc) == true else { return false }
        }
        return true
    }
}

public struct PhoneSnapshot: Codable, Equatable, Sendable {
    public let screen: PhoneScreen?
    public let items: [PhoneSnapshotItem]
    public let elementCount: Int

    public init(screen: PhoneScreen?, items: [PhoneSnapshotItem], elementCount: Int) {
        self.screen = screen
        self.items = items
        self.elementCount = elementCount
    }

    public func render() -> String {
        var lines: [String] = []
        let screenText = screen.map { "\($0.width)x\($0.height) \($0.orientation)" } ?? "unknown"
        lines.append("screen \(screenText) · \(elementCount) elements · \(items.count) shown")
        for item in items {
            lines.append(item.renderLine())
        }
        if items.isEmpty {
            lines.append("(no interactable elements)")
        }
        return lines.joined(separator: "\n")
    }
}

public extension PhoneSnapshotItem {
    func renderLine() -> String {
        var line = "#\(index) [\(role)] \"\(label)\""
        if let text, !text.isEmpty, text != label {
            line += " text=\"\(text)\""
        }
        if let contentDescription, !contentDescription.isEmpty, contentDescription != label {
            line += " desc=\"\(contentDescription)\""
        }
        if let resourceID, !resourceID.isEmpty {
            line += " id=\(resourceID)"
        }
        line += " @\(centerX),\(centerY) (\(bounds.width)x\(bounds.height))"
        if clickable { line += " clickable" }
        if !enabled { line += " disabled" }
        return line
    }
}

public enum PhoneSnapshotBuilder {
    /// Turns a raw uiautomator hierarchy into a short, stable, agent-friendly list.
    /// Only labelled or clickable elements survive, duplicates collapse, and the
    /// result is numbered in reading order (top to bottom, left to right).
    public static func build(
        hierarchy: UIHierarchy,
        screen: PhoneScreen?,
        maximumItems: Int = 200
    ) -> PhoneSnapshot {
        var seen = Set<String>()
        var items: [PhoneSnapshotItem] = []
        for element in hierarchy.elements {
            guard element.bounds.width > 0, element.bounds.height > 0 else { continue }
            // A resource id or class name alone is not a label: drop unlabeled
            // containers, but keep a clickable node so it can still be tapped.
            let spoken = [element.text, element.contentDescription]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let label = spoken
                ?? (element.clickable ? (element.resourceID ?? role(for: element.className)) : "")
            guard !label.isEmpty else { continue }
            let key = "\(label)|\(element.bounds.x),\(element.bounds.y),\(element.bounds.width),\(element.bounds.height)"
            guard seen.insert(key).inserted else { continue }
            items.append(
                PhoneSnapshotItem(
                    index: 0,
                    role: role(for: element.className),
                    label: label.isEmpty ? "(unlabeled)" : label,
                    text: element.text,
                    resourceID: element.resourceID,
                    contentDescription: element.contentDescription,
                    className: element.className,
                    bounds: element.bounds,
                    clickable: element.clickable,
                    enabled: element.enabled
                )
            )
        }
        items.sort {
            if $0.bounds.y != $1.bounds.y { return $0.bounds.y < $1.bounds.y }
            if $0.bounds.x != $1.bounds.x { return $0.bounds.x < $1.bounds.x }
            return $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending
        }
        let capped = items.prefix(max(1, maximumItems))
        let numbered = capped.enumerated().map { offset, item in
            PhoneSnapshotItem(
                index: offset,
                role: item.role,
                label: item.label,
                text: item.text,
                resourceID: item.resourceID,
                contentDescription: item.contentDescription,
                className: item.className,
                bounds: item.bounds,
                clickable: item.clickable,
                enabled: item.enabled
            )
        }
        return PhoneSnapshot(screen: screen, items: numbered, elementCount: items.count)
    }

    public static func role(for className: String?) -> String {
        guard let className, !className.isEmpty else { return "node" }
        let simple = className.split(separator: ".").last.map(String.init)?.lowercased() ?? "node"
        switch simple {
        case "button", "materialbutton", "imagebutton", "appwidgetbutton": return "button"
        case "edittext", "textfield", "autocompletetextview": return "textfield"
        case "textview", "materialtextview": return "text"
        case "imageview", "image": return "image"
        case "switch", "switchcompat", "checkbox", "togglebutton": return "toggle"
        case "recyclerview", "listview", "scrollview", "nestedscrollview", "viewpager": return "scroll"
        case "seekbar", "slider": return "slider"
        case "tab", "tabwidget": return "tab"
        case "webview": return "webview"
        case "viewgroup", "framelayout", "linearlayout", "relativelayout", "constraintlayout": return "container"
        default: return simple
        }
    }
}

// MARK: - Notifications

public struct PhoneNotification: Codable, Equatable, Sendable {
    public let package: String
    public let title: String?
    public let text: String?
    public let postTime: String?

    public init(package: String, title: String? = nil, text: String? = nil, postTime: String? = nil) {
        self.package = package
        self.title = title
        self.text = text
        self.postTime = postTime
    }

    public var summary: String {
        [title, text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

public enum NotificationParser {
    /// Parses the active-notification section of `dumpsys notification --noredact`.
    /// It is intentionally tolerant: Android's dump format changes between releases.
    public static func parse(_ output: String, limit: Int = 50) -> [PhoneNotification] {
        var results: [PhoneNotification] = []
        var package: String?
        var title: String?
        var text: String?
        var postTime: String?

        func flush() {
            guard let package else { return }
            if title != nil || text != nil {
                results.append(PhoneNotification(package: package, title: title, text: text, postTime: postTime))
            }
            title = nil
            text = nil
            postTime = nil
        }

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("NotificationRecord(") {
                flush()
                package = value(named: "pkg", in: line)
                continue
            }
            guard package != nil else { continue }
            if line.hasPrefix("android.title=") {
                title = clean(String(line.dropFirst("android.title=".count)))
            } else if line.hasPrefix("android.text=") {
                text = clean(String(line.dropFirst("android.text=".count)))
            } else if line.hasPrefix("postTime=") {
                postTime = String(line.dropFirst("postTime=".count))
            }
        }
        flush()
        return Array(results.prefix(max(1, limit)))
    }

    private static func value(named name: String, in line: String) -> String? {
        guard let range = line.range(of: "\(name)=") else { return nil }
        let rest = line[range.upperBound...]
        let token = rest.prefix { !$0.isWhitespace && $0 != ")" }
        return token.isEmpty ? nil : String(token)
    }

    private static func clean(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["String (", "SpannableString (", "CharSequence ("] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            if value.hasSuffix(")") { value = String(value.dropLast()) }
            break
        }
        if value == "null" || value.isEmpty { return nil }
        return value
    }
}

// MARK: - Matching and geometry

public extension UIElement {
    func matches(text: String? = nil, id: String? = nil, desc: String? = nil) -> Bool {
        if let text, !text.isEmpty {
            let hit = self.text?.localizedCaseInsensitiveContains(text) == true
                || label.localizedCaseInsensitiveContains(text)
            if !hit { return false }
        }
        if let id, !id.isEmpty {
            guard resourceID?.localizedCaseInsensitiveContains(id) == true else { return false }
        }
        if let desc, !desc.isEmpty {
            guard contentDescription?.localizedCaseInsensitiveContains(desc) == true else { return false }
        }
        return true
    }
}

public enum ScrollDirection: String, Codable, CaseIterable, Sendable {
    case up
    case down
    case left
    case right

    /// Finger path for a scroll that reveals more content in this direction.
    /// "down" means "show me what is further down the page", so the finger
    /// travels up the screen.
    public func path(on screen: PhoneScreen, amount: Double) -> (start: (Int, Int), end: (Int, Int)) {
        let fraction = min(max(amount, 0.1), 0.9)
        let cx = screen.width / 2
        let cy = screen.height / 2
        switch self {
        case .down:
            let span = Int(Double(screen.height) * fraction / 2)
            return ((cx, cy + span), (cx, cy - span))
        case .up:
            let span = Int(Double(screen.height) * fraction / 2)
            return ((cx, cy - span), (cx, cy + span))
        case .right:
            let span = Int(Double(screen.width) * fraction / 2)
            return ((cx - span, cy), (cx + span, cy))
        case .left:
            let span = Int(Double(screen.width) * fraction / 2)
            return ((cx + span, cy), (cx - span, cy))
        }
    }
}
