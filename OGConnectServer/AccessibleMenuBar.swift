import AppKit
import ApplicationServices

/// Finds the menu bar's status items through Accessibility.
///
/// Since macOS 27 the whole menu bar is drawn as a single window, so its items no longer show
/// up as windows of their own. Each app still publishes its items as its "extras menu bar".
enum AccessibleMenuBar {
    private struct Item {
        var frame: CGRect
        var title: String
        var pid: pid_t
        /// Names the item across listings, whatever else appears or disappears meanwhile.
        var key: String
    }

    /// The status items currently in the menu bar, left to right.
    static func items() async -> [CatalogEntry] {
        guard AXIsProcessTrusted() else { return [] }
        // Leave out the server's own item, which only opens its status window.
        let ownBundleID = Bundle.main.bundleIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier != ownBundleID && !$0.isTerminated }
            .map { (pid: $0.processIdentifier, bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "") }

        let found: [Item] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Asking every app in turn would wait out each unresponsive one, so ask them all at once.
                var results = [[Item]](repeating: [], count: apps.count)
                let lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: apps.count) { index in
                    let app = apps[index]
                    let items = Self.items(pid: app.pid, bundleID: app.bundleID, appName: app.name)
                    lock.withLock { results[index] = items }
                }
                continuation.resume(returning: results.flatMap { $0 })
            }
        }

        return found.sorted { $0.frame.minX < $1.frame.minX }.map { item in
            CatalogEntry(info: .menuBarItem(id: id(for: "\(item.pid)|\(item.key)"), title: item.title),
                         target: .menuBarItem(frame: item.frame, owner: item.pid))
        }
    }

    /// An ID derived from the item's identity, in a range window IDs and display IDs never use.
    private static func id(for key: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261  // FNV-1a
        for byte in key.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return 0x8000_0000 | (hash & 0x3FFF_FFFF)
    }

    private static func items(pid: pid_t, bundleID: String, appName: String) -> [Item] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = element(app, kAXExtrasMenuBarAttribute) else { return [] }

        let all = menuBarItems(under: bar, depth: 0)
        // Items that come and go, like Now Playing, would shift positions, so position only names
        // an item that has no identifier of its own, counted among all the app's items, shown or not.
        return all.enumerated().compactMap { index, element in
            let identifier = string(element, "AXIdentifier")
            // The clock opens Notification Center, which is no use on the iPad, which shows the time anyway.
            guard identifier != "com.apple.menuextra.clock",
                  let frame = frame(of: element), frame.width >= 8, frame.height >= 8, frame.height <= 44,
                  isOnDisplay(frame) else { return nil }
            return Item(frame: frame, title: name(of: element, bundleID: bundleID, appName: appName), pid: pid,
                        key: identifier.map { "id:\($0)" } ?? "index:\(index)")
        }
    }

    /// System items sit one level down, each wrapped in a group.
    private static func menuBarItems(under element: AXUIElement, depth: Int) -> [AXUIElement] {
        (children(of: element)).flatMap { child -> [AXUIElement] in
            if string(child, kAXRoleAttribute) == kAXMenuBarItemRole { return [child] }
            return depth < 2 ? menuBarItems(under: child, depth: depth + 1) : []
        }
    }

    /// Items macOS has pushed out of a full menu bar are moved off every display.
    private static func isOnDisplay(_ frame: CGRect) -> Bool {
        var count: UInt32 = 0
        var display: CGDirectDisplayID = 0
        return CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &display, &count) == .success && count > 0
    }

    /// Third-party items are named after their app. The system's own items all belong to a few
    /// agents, so those are named after what they show, as VoiceOver reads them.
    private static func name(of element: AXUIElement, bundleID: String, appName: String) -> String {
        guard bundleID.hasPrefix("com.apple.") else { return appName.isEmpty ? "Menu Bar Item" : appName }
        if let title = string(element, kAXTitleAttribute), !title.isEmpty { return title }
        // Descriptions can carry a state after the name, as in "Wi‑Fi, not enabled".
        if let description = string(element, kAXDescriptionAttribute), !description.isEmpty {
            return description.components(separatedBy: ", ").first ?? description
        }
        switch bundleID {
        case "com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver":
            return "Menu Bar Item"
        default:
            return appName.isEmpty ? "Menu Bar Item" : appName
        }
    }

    // MARK: - Accessibility helpers

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }
}
