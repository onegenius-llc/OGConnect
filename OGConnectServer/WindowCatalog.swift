import AppKit
import ScreenCaptureKit

/// What a catalog entry streams.
enum CaptureTarget {
    case window(SCWindow)
    /// An item in a menu bar, at `frame` in global screen coordinates, put there by `owner`.
    case menuBarItem(frame: CGRect, owner: pid_t)
    case display(SCDisplay)
    /// The band of screen along the Dock's edge, in global coordinates.
    case dock(region: CGRect)
}

/// Something a client can open: its description for the client and what to capture for it.
struct CatalogEntry {
    var info: WindowInfo
    var target: CaptureTarget
}

enum WindowCatalog {
    static func content() async throws -> SCShareableContent {
        // Off-screen windows too: a full-screen app's window is off screen whenever its Space isn't the current one.
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    }

    /// Everything a client can open: whole displays and the Dock, app windows, then the menu bar's items.
    @MainActor
    static func entries(in content: SCShareableContent) async -> [CatalogEntry] {
        var menuBar = menuBarItems(in: content)
        if menuBar.isEmpty {
            menuBar = await AccessibleMenuBar.items()
        }
        return displays(in: content) + [dock()].compactMap { $0 } + appWindows(in: content) + menuBar
    }

    // MARK: - Dock

    /// How far from its edge of the screen the Dock region reaches: room for the bar, its
    /// magnification, folder stacks and the menus that pop up from icons.
    private static let dockReach: CGFloat = 440

    /// The Dock is one window covering a whole display, so it's offered as a band along the
    /// edge it sits on. Its bar's frame comes from Accessibility.
    @MainActor
    private static func dock() -> CatalogEntry? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var value: CFTypeRef?
        let children = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success
            ? value as? [AXUIElement] ?? [] : []
        let bar = children.lazy.compactMap { child -> CGRect? in
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success,
                  role as? String == kAXListRole else { return nil }
            var frame: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, "AXFrame" as CFString, &frame) == .success, let frame,
                  CFGetTypeID(frame) == AXValueGetTypeID() else { return nil }
            var rect = CGRect.zero
            AXValueGetValue(frame as! AXValue, .cgRect, &rect)
            return rect
        }.first

        // A hidden Dock's bar sits just off its display, so look a little inside it.
        var display = CGMainDisplayID()
        if let bar {
            var count: UInt32 = 0
            var found: CGDirectDisplayID = 0
            if CGGetDisplaysWithRect(bar.insetBy(dx: -4, dy: -4), 1, &found, &count) == .success, count > 0 {
                display = found
            }
        }
        let screen = CGDisplayBounds(display)
        let orientation = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom"
        let reach = min(dockReach, orientation == "bottom" ? screen.height : screen.width)
        let region: CGRect
        switch orientation {
        case "left": region = CGRect(x: screen.minX, y: screen.minY, width: reach, height: screen.height)
        case "right": region = CGRect(x: screen.maxX - reach, y: screen.minY, width: reach, height: screen.height)
        default: region = CGRect(x: screen.minX, y: screen.maxY - reach, width: screen.width, height: reach)
        }
        let screenName = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        }?.localizedName
        let info = WindowInfo(id: dockEntryID, title: "Dock", appName: screenName ?? "Dock",
                              width: Int(region.width), height: Int(region.height), isDock: true)
        return CatalogEntry(info: info, target: .dock(region: region))
    }

    private static let dockEntryID: UInt32 = 0xFFFF_FF00

    // MARK: - Displays

    /// IDs for displays are kept apart from window IDs, which the window server hands out from 1 up.
    private static func displayEntryID(_ displayID: CGDirectDisplayID) -> UInt32 {
        0xC000_0000 | (displayID & 0x3FFF_FFFF)
    }

    /// Each display, the main one first and the rest left to right.
    @MainActor
    private static func displays(in content: SCShareableContent) -> [CatalogEntry] {
        let mainID = CGMainDisplayID()
        let sorted = content.displays.sorted { a, b in
            if (a.displayID == mainID) != (b.displayID == mainID) { return a.displayID == mainID }
            return CGDisplayBounds(a.displayID).minX < CGDisplayBounds(b.displayID).minX
        }
        let screens = Dictionary(NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, screen) }
        }, uniquingKeysWith: { first, _ in first })
        let names = sorted.map { screens[$0.displayID]?.localizedName ?? "Display" }

        return sorted.enumerated().map { index, display in
            let bounds = CGDisplayBounds(display.displayID)
            var name = names[index]
            if names.filter({ $0 == name }).count > 1 {
                name += " \(names[..<index].filter { $0 == name }.count + 1)"
            }
            let info = WindowInfo(id: displayEntryID(display.displayID), title: name,
                                  appName: display.displayID == mainID ? "Main Screen" : "Screen",
                                  width: Int(bounds.width), height: Int(bounds.height), isDisplay: true)
            return CatalogEntry(info: info, target: .display(display))
        }
    }

    // MARK: - Menu bar

    /// Items in the main display's menu bar, left to right. Each is a small window of its own.
    /// Since macOS 27 the menu bar is drawn as one window, and this finds nothing.
    private static func menuBarItems(in content: SCShareableContent) -> [CatalogEntry] {
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let items = content.windows.filter { window in
            window.windowLayer == statusLevel && window.isOnScreen
                && window.frame.height <= 44 && window.frame.width >= 12
        }
        /// One display's menu bar items, right to left.
        func row(on display: CGRect) -> [SCWindow] {
            items.filter { display.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
                .sorted { $0.frame.maxX > $1.frame.maxX }
        }

        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)
        let mainRow = row(on: mainBounds)

        // macOS titles an item usefully on only one display at a time: third-party items carry
        // their bundle identifier on the active display, system items their name on the others.
        // Pairing each main-display item with its twin elsewhere recovers a name for both kinds.
        var twinTitles: [CGWindowID: [String]] = [:]
        for display in content.displays where display.displayID != mainID {
            let bounds = CGDisplayBounds(display.displayID)
            let otherRow = row(on: bounds)
            // Items are packed against the right edge, so twins sit at the same distance from it,
            // shifted by the width of any item that only the main display has.
            var shift: CGFloat = 0
            for item in mainRow {
                let expected = mainBounds.maxX - item.frame.maxX - shift
                if let twin = otherRow.first(where: {
                    abs((bounds.maxX - $0.frame.maxX) - expected) <= 2 && abs($0.frame.width - item.frame.width) <= 1
                }) {
                    twinTitles[item.windowID, default: []].append(twin.title ?? "")
                } else {
                    shift += item.frame.width
                }
            }
        }

        return mainRow.reversed().compactMap { window in
            let titles = [window.title ?? ""] + (twinTitles[window.windowID] ?? [])
            guard let name = menuBarItemName(window, titles: titles), name != "Clock",
                  let owner = window.owningApplication?.processID else { return nil }
            return CatalogEntry(info: .menuBarItem(id: window.windowID, title: name),
                                target: .menuBarItem(frame: window.frame, owner: owner))
        }
    }

    /// Recent versions of macOS host every item in Control Center and put the real owner's
    /// bundle identifier in the window title; older ones leave the item with its own app.
    private static func menuBarItemName(_ window: SCWindow, titles: [String]) -> String? {
        let ownBundleID = Bundle.main.bundleIdentifier
        guard let owner = window.owningApplication, owner.bundleIdentifier != ownBundleID else { return nil }
        guard owner.bundleIdentifier == "com.apple.controlcenter" else { return owner.applicationName }

        if let ownBundleID, titles.contains(ownBundleID) { return nil }
        guard let title = titles.first(where: { !$0.isEmpty && !$0.hasPrefix("Item-") }) else { return "Menu Bar Item" }
        if title.hasPrefix("BentoBox") { return "Control Center" }
        if title == "WiFi" { return "Wi-Fi" }
        if title == "NowPlaying" { return "Now Playing" }
        if title == "FocusModes" { return "Focus" }
        guard title.contains(".") else { return title }

        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: title).first,
           let name = app.localizedName, !name.isEmpty {
            return name
        }
        let parts = title.split(separator: ".").map(String.init)
        return parts.last { $0.lowercased() != "menu" } ?? title
    }

    /// Normal app windows currently on screen, front-most first, plus those of full-screen apps
    /// in other Spaces.
    private static func appWindows(in content: SCShareableContent) -> [CatalogEntry] {
        let fullScreen = FullScreenSpaces()
        // Including off-screen windows loses the front-to-back order, so take it from the window server.
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var depth: [CGWindowID: Int] = [:]
        for (index, entry) in onScreen.enumerated() {
            if let id = entry[kCGWindowNumber as String] as? CGWindowID { depth[id] = index }
        }
        let ordered = content.windows.sorted { (depth[$0.windowID] ?? .max) < (depth[$1.windowID] ?? .max) }
        return ordered.compactMap { window in
            guard window.windowLayer == 0,
                  window.isOnScreen || fullScreen.contains(window.windowID),
                  window.frame.width >= 120, window.frame.height >= 80,
                  let app = window.owningApplication,
                  !app.applicationName.isEmpty,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
            let title = window.title ?? ""
            let info = WindowInfo(id: window.windowID,
                                  title: title.isEmpty ? app.applicationName : title,
                                  appName: app.applicationName,
                                  width: Int(window.frame.width),
                                  height: Int(window.frame.height))
            return CatalogEntry(info: info, target: .window(window))
        }
    }

    /// A picture of part of a display, `rect` in global screen coordinates.
    private static func image(of rect: CGRect, on display: SCDisplay, scale: CGFloat) async -> CGImage? {
        let screen = CGDisplayBounds(display.displayID)
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = rect.offsetBy(dx: -screen.minX, dy: -screen.minY)
        configuration.width = max(2, Int(rect.width * scale))
        configuration.height = max(2, Int(rect.height * scale))
        configuration.showsCursor = false

        let filter = SCContentFilter(display: display, excludingWindows: [])
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    static func thumbnail(of entry: CatalogEntry, in content: SCShareableContent, maxDimension: Int) async -> Data? {
        switch entry.target {
        case let .menuBarItem(frame, _):
            // A menu bar item's window is an empty placeholder for content drawn elsewhere, if it has
            // a window at all, so its picture is taken from the screen: whatever the menu bar shows there.
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(center) }),
                  let image = await image(of: frame, on: display, scale: 2) else { return nil }
            return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])

        case let .dock(region):
            // The bar alone makes a sliver; the band shows what opening it will show.
            let center = CGPoint(x: region.midX, y: region.midY)
            guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(center) }) else { return nil }
            let scale = min(1, CGFloat(maxDimension) / max(region.width, region.height, 1))
            return await image(of: region, on: display, scale: scale).flatMap(jpeg)

        case let .display(display):
            let bounds = CGDisplayBounds(display.displayID)
            let scale = min(1, CGFloat(maxDimension) / max(bounds.width, bounds.height, 1))
            return await image(of: bounds, on: display, scale: scale).flatMap(jpeg)

        case let .window(window):
            let longest = max(window.frame.width, window.frame.height)
            guard longest > 0 else { return nil }
            let scale = min(1, CGFloat(maxDimension) / longest)

            let configuration = SCStreamConfiguration()
            configuration.width = max(2, Int(window.frame.width * scale))
            configuration.height = max(2, Int(window.frame.height * scale))
            configuration.showsCursor = false

            let filter = SCContentFilter(desktopIndependentWindow: window)
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else {
                return nil
            }
            return jpeg(image)
        }
    }
}

extension WindowInfo {
    static func menuBarItem(id: UInt32, title: String) -> WindowInfo {
        WindowInfo(id: id, title: title, appName: "Menu Bar",
                   width: Int(MenuBarRegion.size.width), height: Int(MenuBarRegion.size.height),
                   isMenuBarItem: true)
    }
}

/// The windows that live in full-screen Spaces. Public API can't tell these apart from minimized
/// or hidden windows, so this asks the window server directly, as Mission Control does.
private struct FullScreenSpaces {
    private let connection = CGSMainConnectionID()
    private let spaceIDs: Set<Int>

    init() {
        let displays = CGSCopyManagedDisplaySpaces(connection) as? [[String: Any]] ?? []
        let spaces = displays.flatMap { $0["Spaces"] as? [[String: Any]] ?? [] }
        // Type 4 is a full-screen Space (one app, or two side by side in Split View); 0 is a desktop.
        spaceIDs = Set(spaces.compactMap { $0["type"] as? Int == 4 ? $0["ManagedSpaceID"] as? Int : nil })
    }

    func contains(_ windowID: CGWindowID) -> Bool {
        guard !spaceIDs.isEmpty,
              let spaces = CGSCopySpacesForWindows(connection, 0x7, [windowID] as CFArray) as? [Int] else { return false }
        return spaces.contains(where: spaceIDs.contains)
    }
}

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> Int32
@_silgen_name("CGSCopyManagedDisplaySpaces")
private func CGSCopyManagedDisplaySpaces(_ connection: Int32) -> CFArray?
@_silgen_name("CGSCopySpacesForWindows")
private func CGSCopySpacesForWindows(_ connection: Int32, _ mask: Int32, _ windowIDs: CFArray) -> CFArray?

/// The patch of screen streamed for a menu bar item: wide and tall enough for the menu or
/// popover that drops down from it.
enum MenuBarRegion {
    static let size = CGSize(width: 880, height: 660)

    static func rect(around item: CGRect) -> CGRect? {
        var count: UInt32 = 0
        var display: CGDirectDisplayID = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: item.midX, y: item.midY), 1, &display, &count) == .success, count > 0 else {
            return nil
        }
        let screen = CGDisplayBounds(display)
        let width = min(size.width, screen.width)
        let height = min(size.height, screen.height)
        let x = min(max(item.midX - width / 2, screen.minX), screen.maxX - width)
        return CGRect(x: x, y: screen.minY, width: width, height: height)
    }
}
