import AppKit
import ScreenCaptureKit

enum WindowCatalog {
    static func content() async throws -> SCShareableContent {
        // Off-screen windows too: a full-screen app's window is off screen whenever its Space isn't the current one.
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    }

    /// Everything a client can open: app windows first, then the menu bar's items.
    static func windows(in content: SCShareableContent) -> [WindowInfo] {
        appWindows(in: content) + menuBarItems(in: content)
    }

    /// Items in the main display's menu bar, left to right. Each is a small window of its own.
    private static func menuBarItems(in content: SCShareableContent) -> [WindowInfo] {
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
            guard let name = menuBarItemName(window, titles: titles) else { return nil }
            return WindowInfo(id: window.windowID, title: name, appName: "Menu Bar",
                              width: Int(MenuBarRegion.size.width), height: Int(MenuBarRegion.size.height),
                              isMenuBarItem: true)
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
    private static func appWindows(in content: SCShareableContent) -> [WindowInfo] {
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
            return WindowInfo(id: window.windowID,
                              title: title.isEmpty ? app.applicationName : title,
                              appName: app.applicationName,
                              width: Int(window.frame.width),
                              height: Int(window.frame.height))
        }
    }

    /// A menu bar item's window is an empty placeholder for content drawn elsewhere, so its
    /// picture is taken from the screen itself: whatever the menu bar shows at that spot.
    private static func menuBarItemImage(of window: SCWindow, in content: SCShareableContent) async -> Data? {
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        guard let display = content.displays.first(where: { CGDisplayBounds($0.displayID).contains(center) }) else { return nil }
        let screen = CGDisplayBounds(display.displayID)

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = window.frame.offsetBy(dx: -screen.minX, dy: -screen.minY)
        configuration.width = max(2, Int(window.frame.width * 2))
        configuration.height = max(2, Int(window.frame.height * 2))
        configuration.showsCursor = false

        let filter = SCContentFilter(display: display, excludingWindows: [])
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else {
            return nil
        }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    static func thumbnail(of window: SCWindow, in content: SCShareableContent, maxDimension: Int) async -> Data? {
        if window.windowLayer != 0 {
            return await menuBarItemImage(of: window, in: content)
        }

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
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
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
