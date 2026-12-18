import AppKit
import ApplicationServices

/// Finds the menu bar's status items through Accessibility.
///
/// Since macOS 27 the whole menu bar is drawn as a single window, so its items no longer show
/// up as windows of their own. Each app still publishes its items as its "extras menu bar".
///
/// Only the active display's menu bar is published, and items that don't fit in it go behind its
/// overflow button and drop out of Accessibility altogether. So when a narrower display has the
/// active menu bar, the widest display's is made active first, which shows the most items.
enum AccessibleMenuBar {
    private struct Item {
        var frame: CGRect
        var title: String
        var pid: pid_t
        /// Names the item across listings, whatever else appears or disappears meanwhile.
        var key: String
        /// False for an item macOS has hidden because the menu bar is too full to show it.
        var isShown: Bool
    }

    /// The status items in the menu bar, left to right, then any that macOS has hidden for lack of
    /// room but still publishes.
    static func items() async -> [CatalogEntry] {
        guard AXIsProcessTrusted() else { return [] }
        // Leave out the server's own item, which only opens its status window.
        let ownBundleID = Bundle.main.bundleIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier != ownBundleID && !$0.isTerminated }
            .map { (pid: $0.processIdentifier, bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "") }

        let found: [Item] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var found = scan(apps)
                let shown = found.filter(\.isShown).map(\.frame)
                if !shown.isEmpty, makeWidestMenuBarActive(showing: shown) {
                    found = scan(apps)
                }
                continuation.resume(returning: found)
            }
        }

        let shown = found.filter(\.isShown).sorted { $0.frame.minX < $1.frame.minX }
        let hidden = found.filter { !$0.isShown }
        return (shown + hidden).map { item in
            CatalogEntry(info: .menuBarItem(id: id(for: "\(item.pid)|\(item.key)"), title: item.title),
                         target: .menuBarItem(frame: item.isShown ? item.frame : nil, owner: item.pid, key: item.key))
        }
    }

    private static func scan(_ apps: [(pid: pid_t, bundleID: String, name: String)]) -> [Item] {
        // Asking every app in turn would wait out each unresponsive one, so ask them all at once.
        var results = [[Item]](repeating: [], count: apps.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { index in
            let app = apps[index]
            let items = Self.items(pid: app.pid, bundleID: app.bundleID, appName: app.name)
            lock.withLock { results[index] = items }
        }
        return results.flatMap { $0 }
    }

    // MARK: - The active menu bar

    /// Makes the widest display's menu bar the active one, if the items are showing in a narrower
    /// one. A click on an empty part of a menu bar does that and nothing else; the pointer is put
    /// back afterwards. Returns whether it clicked. Blocks briefly; use off the main thread.
    @discardableResult
    static func makeWidestMenuBarActive(showing frames: [CGRect]) -> Bool {
        let displays = activeDisplays()
        guard displays.count > 1,
              let widest = displays.max(by: { CGDisplayBounds($0).width < CGDisplayBounds($1).width }) else { return false }
        let wide = CGDisplayBounds(widest)
        // Where the items are showing now; with none showing, there's nothing to go by, so make sure.
        if let frame = frames.first {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard let current = displays.first(where: { CGDisplayBounds($0).contains(center) }),
                  current != widest, CGDisplayBounds(current).width < wide.width else { return false }
        }
        guard let point = emptyMenuBarPoint(on: wide) else { return false }

        let saved = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(30_000)
        }
        if let saved { CGWarpMouseCursorPosition(saved) }
        // Give apps a moment to publish their items for the newly active menu bar.
        usleep(400_000)
        return true
    }

    /// A spot in the display's menu bar between the app's menus and the status items, checked
    /// through Accessibility to be the bare menu bar rather than a menu or an item.
    private static func emptyMenuBarPoint(on display: CGRect) -> CGPoint? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.5)
        for fraction in [0.5, 0.56, 0.44, 0.62, 0.38, 0.68] {
            let point = CGPoint(x: display.minX + display.width * fraction, y: display.minY + 12)
            var element: AXUIElement?
            guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element) == .success,
                  let element, string(element, kAXRoleAttribute) == kAXMenuBarRole else { continue }
            return point
        }
        return nil
    }

    private static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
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
        keyedElements(pid: pid, timeout: 0.25).compactMap { key, element in
            // The clock opens Notification Center, which is no use on the iPad, which shows the time anyway.
            guard key != "id:com.apple.menuextra.clock",
                  let frame = frame(of: element), frame.width >= 8, frame.height >= 8, frame.height <= 44 else { return nil }
            return Item(frame: frame, title: name(of: element, bundleID: bundleID, appName: appName), pid: pid,
                        key: key, isShown: isOnDisplay(frame))
        }
    }

    /// The item `key` names among `pid`'s items, for reading its menu or pressing it. If it has gone
    /// behind a narrower menu bar's overflow since it was listed, the widest menu bar is made active again.
    static func element(pid: pid_t, key: String) -> AXUIElement? {
        if let element = keyedElements(pid: pid, timeout: 1).first(where: { $0.key == key })?.element {
            return element
        }
        guard makeWidestMenuBarActive(showing: []) else { return nil }
        return keyedElements(pid: pid, timeout: 1).first { $0.key == key }?.element
    }

    /// Where the item is on screen, or nil if it's hidden.
    static func shownFrame(of element: AXUIElement) -> CGRect? {
        guard let frame = frame(of: element), isOnDisplay(frame) else { return nil }
        return frame
    }

    /// The app's menu bar items, each with a key that names it across listings. Items that come and
    /// go, like Now Playing, would shift positions, so position only names an item that has no
    /// identifier of its own, counted among all the app's items, shown or not.
    private static func keyedElements(pid: pid_t, timeout: Float) -> [(key: String, element: AXUIElement)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let bar = element(app, kAXExtrasMenuBarAttribute) else { return [] }
        return menuBarItems(under: bar, depth: 0).enumerated().map { index, element in
            (string(element, "AXIdentifier").map { "id:\($0)" } ?? "index:\(index)", element)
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
