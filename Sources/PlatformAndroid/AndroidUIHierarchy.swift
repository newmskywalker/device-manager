import DeviceManagerCore
import Foundation

extension AndroidSession: URLOpening {
    public func openURL(_ url: String) async throws {
        let output = try await sh("am start -W -a android.intent.action.VIEW -d \(AndroidParsing.shellQuote(url))")
        if output.contains("Error:") { throw DeviceManagerError("Nothing on the device opens \(url).", recovery: output) }
    }
}

extension AndroidSession: UIHierarchyInspection {
    public func uiElements() async throws -> [UIElement] {
        let path = "/data/local/tmp/devicemanager-ui.xml"
        let output = try await sh("uiautomator dump \(path) >/dev/null 2>&1; cat \(path); rm -f \(path)")
        guard output.contains("<hierarchy") else {
            throw DeviceManagerError("Android couldn't read the screen's UI tree. Try again once it stops animating.",
                                     recovery: output)
        }
        let size = displaySize.map { CGSize(width: $0.width, height: $0.height) }
        return AndroidUIHierarchy.parse(output, naturalSize: size)
    }
}

/// Parses `uiautomator dump` output.
public enum AndroidUIHierarchy {
    /// `naturalSize` is the screen in its natural (portrait) orientation; the dump's `rotation` says whether to
    /// swap it. Without one, the first node's bounds stand in for the screen.
    public static func parse(_ xml: String, naturalSize: CGSize?) -> [UIElement] {
        let delegate = Delegate()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = delegate
        parser.parse()
        var screen = delegate.nodes.first.map { CGSize(width: $0.bounds.maxX, height: $0.bounds.maxY) } ?? .zero
        if let naturalSize, naturalSize.width > 0 {
            screen = delegate.rotation % 2 == 1
                ? CGSize(width: naturalSize.height, height: naturalSize.width) : naturalSize
        }
        guard screen.width > 0, screen.height > 0 else { return [] }
        return delegate.nodes.map { node in
            let a = node.attributes
            let label = [a["text"], a["content-desc"]].compactMap { $0 }.first { !$0.isEmpty } ?? ""
            return UIElement(
                role: (a["class"] ?? "").split(separator: ".").last.map(String.init) ?? "",
                label: label,
                identifier: (a["resource-id"] ?? "").split(separator: "/").last.map(String.init) ?? "",
                frame: CGRect(x: node.bounds.minX / screen.width, y: node.bounds.minY / screen.height,
                              width: node.bounds.width / screen.width, height: node.bounds.height / screen.height),
                isClickable: a["clickable"] == "true" || a["long-clickable"] == "true",
                isEnabled: a["enabled"] != "false",
                isFocused: a["focused"] == "true",
                depth: node.depth)
        }
    }

    /// `[0,63][1080,210]` → a rect in pixels.
    static func bounds(_ text: String) -> CGRect? {
        let numbers = text.split { !"-0123456789".contains($0) }.compactMap { Double($0) }
        guard numbers.count == 4 else { return nil }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2] - numbers[0], height: numbers[3] - numbers[1])
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        struct Node { var attributes: [String: String]; var bounds: CGRect; var depth: Int }
        var nodes: [Node] = []
        var rotation = 0
        private var depth = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            if name == "hierarchy" { rotation = Int(attributes["rotation"] ?? "") ?? 0 }
            guard name == "node" else { return }
            if let bounds = attributes["bounds"].flatMap(AndroidUIHierarchy.bounds) {
                nodes.append(Node(attributes: attributes, bounds: bounds, depth: depth))
            }
            depth += 1
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "node" { depth -= 1 }
        }
    }
}
