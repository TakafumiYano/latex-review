import AppKit
import ApplicationServices

// External accessibility client: exercising a real press keeps the AppKit
// dismissal path identical to an accessibility-triggered user button action.
@main
struct ErrorDismissHelper {
    static func main() {
        guard CommandLine.arguments.count == 3,
              let pid = Int32(CommandLine.arguments[1]) else { exit(2) }
        let expected = CommandLine.arguments[2]
        let end = Date().addingTimeInterval(15)
        var seen = Set<String>()
        while Date() < end {
            var nodes = [AXUIElementCreateApplication(pid)], count = 0
            while let node = nodes.popLast(), count < 10_000 {
                count += 1
                var role: CFTypeRef?
                AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &role)
                if (role as? String) == (kAXButtonRole as String) {
                    var strings: [String] = []
                    for key in [kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                        var value: CFTypeRef?
                        AXUIElementCopyAttributeValue(node, key as CFString, &value)
                        if let text = value as? String { strings.append(text) }
                    }
                    seen.insert(strings.joined(separator: " | "))
                    if strings.contains(expected), AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                        exit(0)
                    }
                }
                var children: CFTypeRef?
                AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &children)
                if let children = children as? [AXUIElement] { nodes.append(contentsOf: children) }
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        FileHandle.standardError.write(Data("Accessibility button was not found: \(expected)\n".utf8))
        FileHandle.standardError.write(Data("Buttons: \(seen.sorted().joined(separator: "; "))\n".utf8))
        exit(1)
    }
}
