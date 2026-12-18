import AppKit
import ApplicationServices

/// The Dock read through Accessibility, so the client can show it as icons of its own instead
/// of a picture of the screen. Items are pressed and their menus read without moving the pointer.
///
/// Except for `icon(for:)`, calls block while the Dock or an app answers; use them off the main thread.
enum DockItems {
    /// Opening items and their menus happen here, one at a time.
    static let queue = DispatchQueue(label: "com.onegenius.ogconnect.dock", qos: .userInitiated)

    // MARK: - Listing

    /// The Dock's items in order, split into groups where it has separators.
    static func listing() -> DockListing {
        var groups: [[DockItem]] = [[]]
        for (item, _) in entries() {
            if let item {
                groups[groups.count - 1].append(item)
            } else if !groups[groups.count - 1].isEmpty {
                groups.append([])
            }
        }
        return DockListing(groups: groups.filter { !$0.isEmpty })
    }

    /// Each Dock item with its element; separators have no item.
    private static func entries() -> [(item: DockItem?, element: AXUIElement)] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [] }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let list = StatusItemMenu.children(of: app).first(where: { StatusItemMenu.string($0, kAXRoleAttribute) == kAXListRole }) else {
            return []
        }
        var seen: [String: Int] = [:]
        return StatusItemMenu.children(of: list).map { element in
            guard var item = item(for: element) else { return (nil, element) }
            let occurrence = seen[item.id, default: 0]
            seen[item.id] = occurrence + 1
            if occurrence > 0 { item.occurrence = occurrence }
            return (item, element)
        }
    }

    private static func item(for element: AXUIElement) -> DockItem? {
        let kind: DockItem.Kind
        switch StatusItemMenu.string(element, kAXSubroleAttribute) {
        case "AXSeparatorDockItem": return nil
        case "AXApplicationDockItem": kind = .app
        case "AXFolderDockItem": kind = .folder
        case "AXDocumentDockItem": kind = .file
        case "AXURLDockItem": kind = .link
        case "AXMinimizedWindowDockItem": kind = .window
        case "AXTrashDockItem": kind = .trash
        default: kind = .other
        }
        let title = StatusItemMenu.string(element, kAXTitleAttribute) ?? ""
        var value: CFTypeRef?
        var url: String?
        if AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value) == .success {
            url = (value as? URL)?.absoluteString
        }
        // A link's address is its title.
        if url == nil, kind == .link { url = title }

        var running: CFTypeRef?
        let isRunning = kind == .app
            && AXUIElementCopyAttributeValue(element, "AXIsApplicationRunning" as CFString, &running) == .success
            && running as? Bool == true
        let badge = StatusItemMenu.string(element, "AXStatusLabel").flatMap { $0.isEmpty ? nil : $0 }
        return DockItem(kind: kind, title: title, url: url, isRunning: kind == .app ? isRunning : nil, badge: badge)
    }

    /// The item's element in the Dock now, or nil if it isn't in the Dock (like a file in one of its folders).
    private static func element(for item: DockItem) -> AXUIElement? {
        entries().first { $0.item?.id == item.id }?.element
    }

    // MARK: - Icons

    /// The item's icon as PNG data. Uses AppKit drawing, so call it on the main thread.
    @MainActor
    static func icon(for item: DockItem, size: Int = 160) -> Data? {
        let workspace = NSWorkspace.shared
        let image: NSImage?
        switch item.kind {
        case .app, .folder, .file:
            image = fileURL(item).map { workspace.icon(forFile: $0.path) }
        case .trash:
            let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
            let isEmpty = (try? FileManager.default.contentsOfDirectory(atPath: trash.path))?.isEmpty ?? true
            image = NSImage(named: isEmpty ? NSImage.trashEmptyName : NSImage.trashFullName)
        case .link:
            image = item.url.flatMap(URL.init(string:)).flatMap(workspace.urlForApplication(toOpen:)).map { workspace.icon(forFile: $0.path) }
        case .window:
            // A minimized window's own picture isn't to be had, so show its app's icon.
            image = minimizedWindowOwner(title: item.title)?.bundleURL.map { workspace.icon(forFile: $0.path) }
        case .other:
            image = nil
        }
        return image.flatMap { AppCatalog.png($0, size: size) }
    }

    /// The app with a minimized window of this title.
    private static func minimizedWindowOwner(title: String) -> NSRunningApplication? {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let match = list.first { entry in
            (entry[kCGWindowLayer as String] as? Int) == 0
                && (entry[kCGWindowIsOnscreen as String] as? Bool) != true
                && (entry[kCGWindowName as String] as? String) == title
        }
        return (match?[kCGWindowOwnerPID as String] as? pid_t).flatMap(NSRunningApplication.init(processIdentifier:))
    }

    private static func fileURL(_ item: DockItem) -> URL? {
        guard let string = item.url, let url = URL(string: string), url.isFileURL else { return nil }
        return url
    }

    // MARK: - Folders

    /// What's in a folder, in the order the Dock shows it when it's one of the Dock's folders.
    static func folder(_ urlString: String) -> FolderListing {
        guard let url = URL(string: urlString), url.isFileURL else {
            return FolderListing(url: urlString, items: [], error: "That isn't a folder on the Mac.")
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isApplicationKey, .localizedNameKey,
                                      .localizedTypeDescriptionKey, .addedToDirectoryDateKey,
                                      .contentModificationDateKey, .creationDateKey]
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            return FolderListing(url: urlString, items: [], error: "OGConnect Server isn't allowed to read this folder. Allow it on the Mac in System Settings › Privacy & Security › Files & Folders, then try again.")
        } catch {
            return FolderListing(url: urlString, items: [], error: "This folder couldn't be read. \(error.localizedDescription)")
        }

        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.resolvingSymlinksInPath().path })
        typealias Entry = (item: DockItem, values: URLResourceValues)
        var entries: [Entry] = contents.compactMap { child in
            guard let values = try? child.resourceValues(forKeys: Set(keys)) else { return nil }
            let kind: DockItem.Kind = values.isApplication == true ? .app
                : values.isDirectory == true && values.isPackage != true ? .folder : .file
            var name = values.localizedName ?? child.lastPathComponent
            if kind == .app, name.hasSuffix(".app") { name.removeLast(4) }
            let item = DockItem(kind: kind, title: name, url: child.absoluteString,
                                isRunning: kind == .app ? running.contains(child.resolvingSymlinksInPath().path) : nil)
            return (item, values)
        }

        func byName(_ a: Entry, _ b: Entry) -> Bool {
            a.item.title.localizedStandardCompare(b.item.title) == .orderedAscending
        }
        func newestFirst(_ date: @escaping (URLResourceValues) -> Date?) -> (Entry, Entry) -> Bool {
            { a, b in
                let first = date(a.values) ?? .distantPast, second = date(b.values) ?? .distantPast
                return first == second ? byName(a, b) : first > second
            }
        }
        switch arrangement(of: url) {
        case 2: entries.sort(by: newestFirst { $0.addedToDirectoryDate })
        case 3: entries.sort(by: newestFirst { $0.contentModificationDate })
        case 4: entries.sort(by: newestFirst { $0.creationDate })
        case 5:
            entries.sort { a, b in
                let first = a.values.localizedTypeDescription ?? "", second = b.values.localizedTypeDescription ?? ""
                return first == second ? byName(a, b) : first.localizedStandardCompare(second) == .orderedAscending
            }
        default: entries.sort(by: byName)
        }
        return FolderListing(url: urlString, items: entries.prefix(1000).map(\.item))
    }

    /// How the Dock sorts this folder, if it's one of the Dock's: 1 by name, 2 by date added,
    /// 3 by date modified, 4 by date created, 5 by kind. Other folders sort by name.
    private static func arrangement(of url: URL) -> Int {
        let tiles = UserDefaults(suiteName: "com.apple.dock")?.array(forKey: "persistent-others") as? [[String: Any]] ?? []
        let path = url.standardizedFileURL.path
        for tile in tiles {
            guard let data = tile["tile-data"] as? [String: Any],
                  let file = data["file-data"] as? [String: Any],
                  let string = file["_CFURLString"] as? String,
                  URL(string: string)?.standardizedFileURL.path == path else { continue }
            return data["arrangement"] as? Int ?? 1
        }
        return 1
    }

    // MARK: - Opening

    /// Opens the item as a click on it in the Dock would, or as a double-click in Finder for a file
    /// in one of its folders, and waits for the window it opens or brings forward.
    static func open(_ item: DockItem) -> DockOpened {
        func failed(_ message: String) -> DockOpened {
            DockOpened(itemID: item.id, windows: [], error: message)
        }
        let element = element(for: item)
        let url = item.url.flatMap(URL.init(string:))
        guard element != nil || url != nil else { return failed("That item is no longer in the Dock.") }

        let app = expectedApp(for: item, url: url)
        let watch = WindowWatch(app: app)
        if let element {
            AXUIElementSetMessagingTimeout(element, 1)
            guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
                return failed("The Dock didn't respond.")
            }
        } else if let url {
            if item.kind == .app {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            } else if !NSWorkspace.shared.open(url) {
                return failed("The Mac couldn't open it.")
            }
        }
        let windows = watch.wait(newOnly: false)
        guard !windows.isEmpty else {
            return failed(item.kind == .window ? "The window didn't come back on screen."
                          : "It opened on the Mac, but there's no window to show.")
        }
        return DockOpened(itemID: item.id, windows: windows)
    }

    /// The app that opening the item will show a window of, if that can be told beforehand.
    private static func expectedApp(for item: DockItem, url: URL?) -> URL? {
        switch item.kind {
        case .app: return url
        case .folder, .trash: return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder")
        case .file, .link: return url.flatMap(NSWorkspace.shared.urlForApplication(toOpen:))
        case .window, .other: return nil
        }
    }

    // MARK: - Menus

    /// The item's Dock menu, opened, read in full and closed again.
    static func menu(for item: DockItem) -> Result<MenuTree, MenuFailure> {
        guard let element = element(for: item) else { return .failure(MenuFailure("That item is no longer in the Dock.")) }
        guard let menu = showMenu(of: element) else { return .failure(MenuFailure("The Dock didn't show a menu for it.")) }
        let tree = StatusItemMenu.tree(of: menu)
        close(menu, of: element)
        return .success(tree)
    }

    /// Opens the item's Dock menu and presses the entry at `path`, checking it still has `title`.
    /// Returns a watch for any window the entry opens, or nil if it couldn't be pressed.
    static func press(_ item: DockItem, path: [Int], title: String) -> WindowWatch? {
        guard let index = path.last, let element = element(for: item), let menu = showMenu(of: element) else { return nil }
        var level = StatusItemMenu.children(of: menu)
        for step in path.dropLast() {
            guard level.indices.contains(step), let submenu = StatusItemMenu.children(of: level[step]).first else {
                level = []
                break
            }
            level = StatusItemMenu.children(of: submenu)
        }
        guard level.indices.contains(index), StatusItemMenu.string(level[index], kAXTitleAttribute) ?? "" == title else {
            close(menu, of: element)
            return nil
        }
        let watch = WindowWatch(app: expectedApp(for: item, url: item.url.flatMap(URL.init(string:))))
        let entry = level[index]
        AXUIElementSetMessagingTimeout(entry, 1)
        let pressed = AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success
        usleep(150_000)
        if attachedMenu(of: element) != nil { close(menu, of: element) }
        return pressed ? watch : nil
    }

    struct MenuFailure: Error {
        var message: String
        init(_ message: String) { self.message = message }
    }

    private static func showMenu(of element: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard AXUIElementPerformAction(element, kAXShowMenuAction as CFString) == .success else { return nil }
        for _ in 0..<20 {
            if let menu = attachedMenu(of: element) { return menu }
            usleep(50_000)
        }
        return nil
    }

    private static func attachedMenu(of element: AXUIElement) -> AXUIElement? {
        StatusItemMenu.children(of: element).first { StatusItemMenu.string($0, kAXRoleAttribute) == kAXMenuRole }
    }

    private static func close(_ menu: AXUIElement, of element: AXUIElement) {
        AXUIElementSetMessagingTimeout(menu, 0.5)
        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        for _ in 0..<6 {
            usleep(50_000)
            if attachedMenu(of: element) == nil { return }
        }
        // An open menu has the keyboard to itself, so Escape goes to it and nothing else.
        StatusPopover.pressEscape()
    }
}

/// Notes the app windows on screen, so that after something is opened, the window it opened
/// or brought forward can be found.
struct WindowWatch {
    struct Window {
        var id: CGWindowID
        var owner: pid_t
        var title: String
        var appName: String
        var frame: CGRect

        var info: WindowInfo {
            WindowInfo(id: id, title: title.isEmpty ? appName : title, appName: appName,
                       width: Int(frame.width), height: Int(frame.height))
        }
    }

    private let before: Set<CGWindowID>
    private let bundleID: String?
    /// Whether the app already had windows showing, in which case opening it may only bring them forward.
    private let hadWindows: Bool
    private let wasRunning: Bool

    init(app: URL?) {
        bundleID = app.flatMap { Bundle(url: $0)?.bundleIdentifier }
        let windows = Self.appWindows()
        before = Set(windows.map(\.id))
        let pids = Self.pids(bundleID)
        wasRunning = !pids.isEmpty
        hadWindows = windows.contains { pids.contains($0.owner) }
    }

    /// The windows it opened, or with `newOnly` false, those of the app it brought forward,
    /// front-most first. Empty if nothing showed in time.
    func wait(newOnly: Bool) -> [WindowInfo] {
        let start = Date()
        // A launching app can take a while; one already running answers quickly or not at all.
        let deadline = start.addingTimeInterval(newOnly ? 2.5 : wasRunning ? 3 : 10)
        while Date() < deadline {
            usleep(100_000)
            if let fresh = freshWindows(), !fresh.isEmpty {
                // Let the rest of what it's opening appear too.
                usleep(300_000)
                return (freshWindows() ?? fresh).map(\.info)
            }
            // Brought forward with nothing new: show what it has.
            if !newOnly, hadWindows, Date().timeIntervalSince(start) > 0.8 {
                return appsWindows()
            }
        }
        return newOnly ? [] : appsWindows()
    }

    private func freshWindows() -> [Window]? {
        let pids = Self.pids(bundleID)
        let fresh = Self.appWindows().filter { !before.contains($0.id) }
        return bundleID == nil ? fresh : fresh.filter { pids.contains($0.owner) }
    }

    private func appsWindows() -> [WindowInfo] {
        let pids = Self.pids(bundleID)
        guard !pids.isEmpty else { return [] }
        return Self.appWindows().filter { pids.contains($0.owner) }.map(\.info)
    }

    private static func pids(_ bundleID: String?) -> Set<pid_t> {
        guard let bundleID else { return [] }
        return Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
    }

    /// Ordinary app windows on screen, front-most first, as the window list offers them.
    static func appWindows() -> [Window] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let owner = entry[kCGWindowOwnerPID as String] as? pid_t, owner != ownPID,
                  (entry[kCGWindowLayer as String] as? Int) == 0,
                  let appName = entry[kCGWindowOwnerName as String] as? String, !appName.isEmpty,
                  let boundsValue = entry[kCGWindowBounds as String],
                  let frame = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary),
                  frame.width >= 120, frame.height >= 80 else { return nil }
            return Window(id: id, owner: owner, title: entry[kCGWindowName as String] as? String ?? "",
                          appName: appName, frame: frame)
        }
    }
}
