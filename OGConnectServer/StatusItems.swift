import AppKit
import ApplicationServices
import ScreenCaptureKit

/// A menu bar item's whole menu, read in one go: each level's items by its path, `[]` being the menu itself.
typealias MenuTree = [[Int]: [MenuItemInfo]]

/// Opens menu bar items and reads their menus, leaving nothing open on the Mac that isn't being shown.
/// Calls block while the item's app answers; use off the main thread.
enum StatusItemMenu {
    /// Opening, pressing and closing items all happen here, one at a time, so two requests can't
    /// open or close the same item at once and leave it open.
    static let queue = DispatchQueue(label: "com.onegenius.ogconnect.statusitems", qos: .userInitiated)

    enum Opened {
        case menu(MenuTree)
        /// The item showed a popover or window instead, which is left open to be streamed.
        case window(StatusPopover)
        case failed(String)
    }

    /// How an item was opened, so it can be closed the same way.
    struct Opening {
        /// What was on screen beforehand, so what the item opened can be told apart.
        var before: Set<CGWindowID>
        /// Where it was clicked, for an item that ignores an Accessibility press.
        var click: CGPoint?
    }

    /// Reads the item's menu. A menu that's always attached to its item is read without opening it.
    /// Otherwise the item is opened: a menu that appears is read and closed again, and anything
    /// else it opens is left open.
    static func open(pid: pid_t, key: String) -> Opened {
        guard let item = AccessibleMenuBar.element(pid: pid, key: key) else {
            return .failed("That item is no longer in the menu bar.")
        }
        if let menu = attachedMenu(of: item) {
            return .menu(tree(of: menu))
        }

        let opening = activate(item)
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if let menu = attachedMenu(of: item) {
                return .menu(readAndClose(menu, of: item))
            }
            if !StatusPopover.newWindows(since: opening.before).isEmpty {
                // A menu's window can show a moment before Accessibility lists the menu.
                usleep(150_000)
                if let menu = attachedMenu(of: item) {
                    return .menu(readAndClose(menu, of: item))
                }
                return .window(StatusPopover.register(StatusPopover(item: item, opening: opening), for: "\(pid)|\(key)"))
            }
            usleep(50_000)
        }
        return .failed("Nothing opened when the item was clicked on the Mac. It may do something by itself instead of showing a menu.")
    }

    /// Presses the entry at `path` in the item's menu, opening the menu first if it's only there while open.
    /// The title guards against the menu having changed since it was listed.
    static func press(pid: pid_t, key: String, path: [Int], title: String) -> Bool {
        guard let index = path.last, let item = AccessibleMenuBar.element(pid: pid, key: key) else { return false }
        var menu = attachedMenu(of: item)
        let opened = menu == nil
        if opened {
            activate(item)
            let deadline = Date().addingTimeInterval(1.5)
            while menu == nil, Date() < deadline {
                usleep(50_000)
                menu = attachedMenu(of: item)
            }
        }
        guard let menu else { return false }

        var level = children(of: menu)
        for step in path.dropLast() {
            guard level.indices.contains(step), let submenu = children(of: level[step]).first else {
                level = []
                break
            }
            level = children(of: submenu)
        }
        guard level.indices.contains(index), string(level[index], kAXTitleAttribute) ?? "" == title else {
            if opened { close(menu, of: item) }
            return false
        }
        let entry = level[index]
        AXUIElementSetMessagingTimeout(entry, 1)
        let pressed = AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success
        // Choosing an entry closes the menu, but make sure nothing is left open on the Mac.
        if opened {
            usleep(150_000)
            if attachedMenu(of: item) != nil { close(menu, of: item) }
        }
        return pressed
    }

    /// Opens the item with an Accessibility press, which leaves the pointer alone. Some items
    /// ignore that and only answer a real click, so if nothing has opened shortly, it's clicked.
    @discardableResult
    static func activate(_ item: AXUIElement) -> Opening {
        let before = StatusPopover.visibleWindowIDs()
        let hadMenu = attachedMenu(of: item) != nil
        pressItem(item)
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            usleep(50_000)
            if (!hadMenu && attachedMenu(of: item) != nil) || !StatusPopover.newWindows(since: before).isEmpty {
                return Opening(before: before, click: nil)
            }
        }
        guard let frame = AccessibleMenuBar.shownFrame(of: item) else { return Opening(before: before, click: nil) }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        StatusPopover.click(at: point)
        return Opening(before: before, click: point)
    }

    /// Presses the item itself through Accessibility.
    static func pressItem(_ item: AXUIElement) {
        // An app that shows its menu from inside the press doesn't answer until the menu closes;
        // the short timeout lets the press return while it's still open.
        AXUIElementSetMessagingTimeout(item, 0.3)
        _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
    }

    private static func readAndClose(_ menu: AXUIElement, of item: AXUIElement) -> MenuTree {
        let tree = tree(of: menu)
        close(menu, of: item)
        return tree
    }

    private static func close(_ menu: AXUIElement, of item: AXUIElement) {
        AXUIElementSetMessagingTimeout(menu, 0.5)
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        for _ in 0..<6 {
            usleep(50_000)
            if attachedMenu(of: item) == nil { return }
        }
        // An open menu has the keyboard to itself, so Escape goes to it and nothing else.
        StatusPopover.pressEscape()
    }

    /// The menu under the item: always there for some apps, only while it's open for others.
    private static func attachedMenu(of item: AXUIElement) -> AXUIElement? {
        children(of: item).first { string($0, kAXRoleAttribute) == kAXMenuRole }
    }

    private static func tree(of menu: AXUIElement) -> MenuTree {
        var tree: MenuTree = [:]
        var budget = 400
        func read(_ menu: AXUIElement, path: [Int]) {
            let elements = children(of: menu)
            tree[path] = elements.enumerated().map { index, element in
                MenuReader.info(for: element, index: index, inMenuBar: false)
            }
            budget -= elements.count
            guard path.count < 4 else { return }
            for (index, element) in elements.enumerated() where budget > 0 {
                if let submenu = children(of: element).first {
                    read(submenu, path: path + [index])
                }
            }
        }
        read(menu, path: [])
        return tree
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
}

/// A popover or window that a menu bar item opened, followed as it moves, resizes or opens more windows.
///
/// Many popovers sit inside a window far bigger than they are, most of it transparent: Control
/// Center's runs the height of the screen. So each window is measured now and then for the part
/// with anything visible in it, and only that part counts.
final class StatusPopover: @unchecked Sendable {
    struct Shown {
        var id: CGWindowID
        var owner: pid_t
        var frame: CGRect
    }

    /// What's open for each item, by item key, so a second request for an item shares what the
    /// first opened rather than clicking it closed. Used only on `StatusItemMenu.queue`.
    private static var open: [String: StatusPopover] = [:]
    private var itemKey: String?
    /// How many holders are showing it; it's closed when the last one lets go.
    private var holders = 0

    private let item: AXUIElement?
    /// Where the item was clicked to open it, for an item that ignores an Accessibility press.
    private let click: CGPoint?
    /// Everything on screen before the item was opened, so later windows can be told apart.
    private let before: Set<CGWindowID>
    private let owners: Set<pid_t>

    private let lock = NSLock()
    private var windows: Set<CGWindowID>
    /// The visible part of each window, relative to the window, as last measured.
    private var visibleParts: [CGWindowID: CGRect] = [:]
    private var nextMeasure: CFTimeInterval = 0
    private var isMeasuring = false

    init(item: AXUIElement?, opening: StatusItemMenu.Opening) {
        let shown = Self.newWindows(since: opening.before)
        self.item = item
        self.click = opening.click
        self.before = opening.before
        self.windows = Set(shown.map(\.id))
        self.owners = Set(shown.map(\.owner))
        measureNow()
    }

    /// Records a newly opened popover as the one open for its item, with one holder.
    static func register(_ popover: StatusPopover, for itemKey: String) -> StatusPopover {
        popover.itemKey = itemKey
        popover.holders = 1
        open[itemKey] = popover
        return popover
    }

    /// Opens the item and waits for what it shows, or shares what's already open for it. `frame` is
    /// where the item is on screen, for clicking it when it can't be found through Accessibility
    /// (on macOS before 27). Call on `StatusItemMenu.queue`; balance with `close()`.
    static func open(owner: pid_t, key: String?, frame: CGRect?) -> StatusPopover? {
        let itemKey = key.map { "\(owner)|\($0)" } ?? "frame|\(frame.map { "\($0)" } ?? "")"
        if let existing = open[itemKey] {
            if existing.bounds != nil {
                existing.holders += 1
                return existing
            }
            open[itemKey] = nil
        }
        let item = key.flatMap { AccessibleMenuBar.element(pid: owner, key: $0) }
        let opening: StatusItemMenu.Opening
        if let item {
            opening = StatusItemMenu.activate(item)
        } else if let frame {
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let before = visibleWindowIDs()
            click(at: point)
            opening = StatusItemMenu.Opening(before: before, click: point)
        } else {
            return nil
        }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if !newWindows(since: opening.before).isEmpty {
                // Let it finish appearing, in case it opens in more than one piece.
                usleep(150_000)
                return register(StatusPopover(item: item, opening: opening), for: itemKey)
            }
            usleep(50_000)
        }
        return nil
    }

    /// The area it covers now, with a little margin, or nil once it has closed.
    var bounds: CGRect? {
        let rect: CGRect? = lock.withLock {
            let shown = Self.onScreen().filter { window in
                windows.contains(window.id) || (owners.contains(window.owner) && !before.contains(window.id))
            }
            // Windows opened from within it, like a submenu or a second panel, belong with it.
            windows.formUnion(shown.map(\.id))
            let parts = shown.map { window in
                visibleParts[window.id].map { $0.offsetBy(dx: window.frame.minX, dy: window.frame.minY) } ?? window.frame
            }
            guard let first = parts.first else { return nil }
            return parts.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -8, dy: -8)
        }
        if rect != nil { measureIfDue() }
        return rect
    }

    /// Lets go of it. Once nothing else is showing it, it's closed if it's still open: the way it
    /// was opened, then with Escape if that didn't work. Call on `StatusItemMenu.queue`.
    func close() {
        holders -= 1
        guard holders <= 0 else { return }
        if let itemKey, Self.open[itemKey] === self { Self.open[itemKey] = nil }
        guard bounds != nil else { return }
        if let click {
            Self.click(at: click)
        } else if let item {
            StatusItemMenu.pressItem(item)
        }
        for _ in 0..<10 {
            usleep(50_000)
            if bounds == nil { return }
        }
        Self.pressEscape()
    }

    func closeInBackground() {
        StatusItemMenu.queue.async { self.close() }
    }

    // MARK: - Measuring

    /// Measures before returning, so the first frame streamed is already the right size.
    private func measureNow() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await self.measure()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }

    private func measureIfDue() {
        let due: Bool = lock.withLock {
            guard !isMeasuring, CACurrentMediaTime() >= nextMeasure else { return false }
            isMeasuring = true
            return true
        }
        if due {
            Task.detached { await self.measure() }
        }
    }

    private func measure() async {
        let ids = lock.withLock { windows }
        var parts: [CGWindowID: CGRect] = [:]
        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
            for window in content.windows where ids.contains(window.windowID) {
                if let part = await Self.visiblePart(of: window) {
                    parts[window.windowID] = part
                }
            }
        }
        lock.withLock {
            visibleParts = parts
            isMeasuring = false
            // A window still fading in measures as empty; look again soon.
            nextMeasure = CACurrentMediaTime() + (parts.count < ids.count ? 0.3 : 1)
        }
    }

    /// The part of the window at least 30% opaque, relative to the window, in points.
    private static func visiblePart(of window: SCWindow) async -> CGRect? {
        let scale: CGFloat = 0.25
        let configuration = SCStreamConfiguration()
        configuration.width = max(4, Int(window.frame.width * scale))
        configuration.height = max(4, Int(window.frame.height * scale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                                     configuration: configuration) else { return nil }

        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        // The buffer's first row is the top of the image.
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 76 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        let pointsPerPixelX = window.frame.width / CGFloat(width)
        let pointsPerPixelY = window.frame.height / CGFloat(height)
        return CGRect(x: CGFloat(minX) * pointsPerPixelX, y: CGFloat(minY) * pointsPerPixelY,
                      width: CGFloat(maxX - minX + 1) * pointsPerPixelX, height: CGFloat(maxY - minY + 1) * pointsPerPixelY)
    }

    // MARK: - Windows

    static func visibleWindowIDs() -> Set<CGWindowID> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
    }

    /// Windows that have appeared since `before` and could be what a menu bar item opened.
    static func newWindows(since before: Set<CGWindowID>) -> [Shown] {
        onScreen().filter { !before.contains($0.id) }
    }

    /// Windows on screen that could be a popover, menu or panel: above ordinary windows, big
    /// enough to hold something, and not the menu bar itself or another of its items.
    private static func onScreen() -> [Shown] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let menuBarLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let owner = entry[kCGWindowOwnerPID as String] as? pid_t, owner != ownPID,
                  let layer = entry[kCGWindowLayer as String] as? Int, layer > 0, layer != menuBarLevel,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsValue = entry[kCGWindowBounds as String],
                  let frame = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary),
                  frame.width >= 40, frame.height > 44 else { return nil }
            return Shown(id: id, owner: owner, frame: frame)
        }
    }

    // MARK: - Events

    /// Clicks at `point`, then puts the pointer back where it was.
    static func click(at point: CGPoint) {
        let saved = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(30_000)
        }
        if let saved { CGWarpMouseCursorPosition(saved) }
    }

    static func pressEscape() {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 0x35, keyDown: down)?.post(tap: .cghidEventTap)
        }
    }
}
