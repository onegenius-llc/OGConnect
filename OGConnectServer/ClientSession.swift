import Foundation
import Network
import ScreenCaptureKit

/// Applies input events on the connection's queue so they never wait behind the main thread.
private final class InputRouter {
    private let injector = InputInjector()
    private let lock = NSLock()
    private var _target: WindowStreamer?

    var target: WindowStreamer? {
        get { lock.withLock { _target } }
        set { lock.withLock { _target = newValue } }
    }

    func handle(_ payload: Data) {
        guard let target, let event = try? JSONDecoder().decode(InputEvent.self, from: payload) else { return }
        injector.handle(event, target: target)
    }
}

/// One connected iPad.
@MainActor
final class ClientSession {
    let id = UUID()
    let remote: String
    private(set) var isReady = false
    private(set) var streamingTitle: String?
    var onChange: (() -> Void)?
    var onClosed: (() -> Void)?

    private let conn: OGConnection
    private let router = InputRouter()
    private var content: SCShareableContent?
    /// What the client was last offered, by ID.
    private var entries: [UInt32: CatalogEntry] = [:]
    private var streamer: WindowStreamer?
    private var streamGeneration = 0
    private var closed = false
    private var isUnlocking = false
    private var apps: [AppCatalog.Entry] = []
    /// Menu bar items' menus as last read, by item ID, for answering requests for their submenus.
    private var statusMenus: [UInt32: MenuTree] = [:]
    /// Dock items' menus as last read, by `DockItem.id`, for answering requests for their submenus.
    private var dockMenus: [String: MenuTree] = [:]
    /// A popover a menu bar item opened when its menu was asked for, waiting for the stream that shows it.
    private var heldPopover: (itemID: UInt32, popover: StatusPopover)?

    init(connection: NWConnection) {
        if case let .hostPort(host, _) = connection.endpoint {
            remote = "\(host)"
        } else {
            remote = "\(connection.endpoint)"
        }
        conn = OGConnection(connection)

        let router = self.router
        conn.onMessage = { [weak self] type, payload in
            if type == .input {
                router.handle(payload)
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(type, payload) }
            }
        }
        conn.onState = { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(state) }
            }
        }
        conn.start()
    }

    func close() {
        guard !closed else { return }
        closed = true
        stopStream()
        heldPopover?.popover.closeInBackground()
        heldPopover = nil
        conn.cancel()
        onClosed?()
    }

    func lockStateChanged(_ locked: Bool) {
        guard isReady else { return }
        conn.send(.lockState, json: LockState(isLocked: locked))
        // A locked screen hides every window; a running stream would just go black.
        if locked, streamer != nil {
            stopStream()
            conn.send(.streamEnded, json: TextMessage(message: PowerManager.lockedMessage))
        }
    }

    private func unlock(_ request: UnlockRequest) {
        guard PowerManager.isScreenLocked else {
            conn.send(.lockState, json: LockState(isLocked: false))
            return
        }
        guard Permissions.accessibility else {
            conn.send(.lockState, json: LockState(isLocked: true,
                                                  message: "OGConnect Server needs Accessibility permission on the Mac before it can unlock it."))
            return
        }
        guard !isUnlocking else { return }
        isUnlocking = true

        let keystrokes = ScreenUnlocker.keystrokes(for: request.password)
        DispatchQueue.global(qos: .userInitiated).async {
            let unlocked = ScreenUnlocker.perform(keystrokes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.isUnlocking = false
                    self.conn.send(.lockState, json: LockState(isLocked: !unlocked,
                                                               message: unlocked ? nil : "The Mac is still locked. Check the password and try again."))
                }
            }
        }
    }

    private func sendHello() {
        conn.send(.hello, json: ServerHello(version: OGProtocol.version,
                                            name: Host.current().localizedName ?? "Mac",
                                            canCapture: Permissions.screenRecording,
                                            canControl: Permissions.accessibility,
                                            isLocked: PowerManager.isScreenLocked))
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            isReady = true
            PowerManager.wakeDisplay()
            sendHello()
            onChange?()
        case .failed, .cancelled:
            close()
        default:
            break
        }
    }

    private func handle(_ type: OGMessageType, _ payload: Data) {
        switch type {
        case .listWindows:
            listWindows()
        case .thumbnailRequest:
            guard let request = try? JSONDecoder().decode(ThumbnailRequest.self, from: payload) else { return }
            sendThumbnail(request)
        case .startStream:
            guard let request = try? JSONDecoder().decode(StartStream.self, from: payload) else { return }
            startStream(request)
        case .stopStream:
            stopStream()
        case .requestKeyframe:
            streamer?.requestKeyframe()
        case .unlock:
            guard let request = try? JSONDecoder().decode(UnlockRequest.self, from: payload) else { return }
            unlock(request)
        case .listApps:
            listApps()
        case .appIconRequest:
            guard let request = try? JSONDecoder().decode(AppRequest.self, from: payload),
                  apps.indices.contains(Int(request.id)),
                  let png = AppCatalog.icon(for: apps[Int(request.id)].url) else { return }
            conn.send(.appIcon, ThumbnailPayload.encode(windowID: request.id, jpeg: png))
        case .launchApp:
            guard let request = try? JSONDecoder().decode(AppRequest.self, from: payload),
                  apps.indices.contains(Int(request.id)) else { return }
            PowerManager.wakeDisplay()
            AppCatalog.launch(apps[Int(request.id)].url)
        case .menuRequest:
            guard let request = try? JSONDecoder().decode(MenuRequest.self, from: payload) else { return }
            sendMenu(request)
        case .menuAction:
            guard let action = try? JSONDecoder().decode(MenuAction.self, from: payload) else { return }
            performMenu(action)
        case .listDock:
            let conn = self.conn
            DockItems.queue.async { conn.send(.dockList, json: DockItems.listing()) }
        case .dockIconRequest:
            guard let item = try? JSONDecoder().decode(DockItem.self, from: payload),
                  let png = DockItems.icon(for: item) else { return }
            conn.send(.dockIcon, KeyedPayload.encode(key: item.id, data: png))
        case .openDockItem:
            guard let item = try? JSONDecoder().decode(DockItem.self, from: payload) else { return }
            openDockItem(item)
        case .folderRequest:
            guard let request = try? JSONDecoder().decode(FolderRequest.self, from: payload) else { return }
            let conn = self.conn
            DispatchQueue.global(qos: .userInitiated).async { conn.send(.folderListing, json: DockItems.folder(request.url)) }
        default:
            break
        }
    }

    private func listApps() {
        apps = AppCatalog.scan()
        let running = AppCatalog.runningAppURLs()
        let list = apps.enumerated().map { index, app in
            AppInfo(id: UInt32(index), name: app.name, isRunning: running.contains(app.url.resolvingSymlinksInPath()))
        }
        conn.send(.appList, json: list)
    }

    private func openDockItem(_ item: DockItem) {
        let conn = self.conn
        guard Permissions.accessibility else {
            conn.send(.dockOpened, json: DockOpened(itemID: item.id, windows: [],
                                                    error: "OGConnect Server needs Accessibility permission on the Mac to use the Dock."))
            return
        }
        PowerManager.wakeDisplay()
        DockItems.queue.async { conn.send(.dockOpened, json: DockItems.open(item)) }
    }

    /// A Dock item's menu, read whole when its top level is asked for; submenus come from that.
    private func sendDockMenu(_ request: MenuRequest, item: DockItem) {
        let conn = self.conn
        func reply(_ items: [MenuItemInfo], error: String? = nil) {
            conn.send(.menu, json: MenuListing(path: request.path, items: items, error: error, dockItemID: item.id))
        }
        guard Permissions.accessibility else {
            reply([], error: "OGConnect Server needs Accessibility permission on the Mac to read Dock menus.")
            return
        }
        if !request.path.isEmpty, let tree = dockMenus[item.id] {
            reply(tree[request.path] ?? [])
            return
        }
        DockItems.queue.async {
            let result = DockItems.menu(for: item)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case let .success(tree):
                        self.dockMenus[item.id] = tree
                        reply(tree[request.path] ?? [])
                    case let .failure(failure):
                        reply([], error: failure.message)
                    }
                }
            }
        }
    }

    private func sendMenu(_ request: MenuRequest) {
        if let item = request.dockItem {
            sendDockMenu(request, item: item)
            return
        }
        if let itemID = request.itemID {
            sendStatusMenu(request, itemID: itemID)
            return
        }
        let conn = self.conn
        guard let pid = streamer?.pid else {
            conn.send(.menu, json: MenuListing(path: request.path, items: [], error: "No window is being shared."))
            return
        }
        guard Permissions.accessibility else {
            conn.send(.menu, json: MenuListing(path: request.path, items: [],
                                               error: "OGConnect Server needs Accessibility permission on the Mac to read menus."))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            if let items = MenuReader.items(pid: pid, path: request.path) {
                conn.send(.menu, json: MenuListing(path: request.path, items: items))
            } else {
                conn.send(.menu, json: MenuListing(path: request.path, items: [], error: "This app's menus couldn't be read."))
            }
        }
    }

    private func performMenu(_ action: MenuAction) {
        if let item = action.dockItem {
            let conn = self.conn
            DockItems.queue.async {
                // If the entry opens a window, like New Window, say which so the client can show it.
                guard let watch = DockItems.press(item, path: action.path, title: action.title) else { return }
                let windows = watch.wait(newOnly: true)
                if !windows.isEmpty {
                    conn.send(.dockOpened, json: DockOpened(itemID: item.id, windows: windows))
                }
            }
            return
        }
        if let itemID = action.itemID {
            guard case let .menuBarItem(_, owner, key?)? = entries[itemID]?.target else { return }
            StatusItemMenu.queue.async {
                _ = StatusItemMenu.press(pid: owner, key: key, path: action.path, title: action.title)
            }
            return
        }
        guard let streamer else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            // Menu commands act on the app's front window, so make sure that's the one being viewed.
            streamer.bringToFrontIfNeeded()
            _ = MenuReader.press(pid: streamer.pid, path: action.path, title: action.title)
        }
    }

    /// A menu bar item's menu. The whole menu is read when its top level is asked for, and its
    /// submenus are answered from that. An item that opens a popover instead is left open and the
    /// client is told to stream it.
    private func sendStatusMenu(_ request: MenuRequest, itemID: UInt32) {
        let conn = self.conn
        func reply(_ items: [MenuItemInfo], error: String? = nil, opensWindow: Bool? = nil) {
            conn.send(.menu, json: MenuListing(path: request.path, items: items, error: error,
                                               itemID: itemID, opensWindow: opensWindow))
        }
        guard Permissions.accessibility else {
            reply([], error: "OGConnect Server needs Accessibility permission on the Mac to open menu bar items.")
            return
        }
        if !request.path.isEmpty, let tree = statusMenus[itemID] {
            reply(tree[request.path] ?? [])
            return
        }
        guard case let .menuBarItem(_, owner, key)? = entries[itemID]?.target else {
            reply([], error: "That item is no longer in the menu bar.")
            return
        }
        guard let key else {
            // Found as a window on older macOS, without Accessibility's view of it: just show what it opens.
            reply([], opensWindow: true)
            return
        }
        StatusItemMenu.queue.async {
            let opened = StatusItemMenu.open(pid: owner, key: key)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch opened {
                    case let .menu(tree):
                        self.statusMenus[itemID] = tree
                        reply(tree[request.path] ?? [])
                    case let .window(popover):
                        self.hold(popover, for: itemID)
                        reply([], opensWindow: true)
                    case let .failed(message):
                        reply([], error: message)
                    }
                }
            }
        }
    }

    private func hold(_ popover: StatusPopover, for itemID: UInt32) {
        heldPopover?.popover.closeInBackground()
        heldPopover = (itemID, popover)
        // Close it again if the client doesn't go on to show it.
        Task {
            try? await Task.sleep(for: .seconds(5))
            if heldPopover?.popover === popover {
                heldPopover = nil
                popover.closeInBackground()
            }
        }
    }

    /// What a menu bar item opened: the popover held for it, or the item opened now.
    private func popover(for itemID: UInt32, target: CaptureTarget) async -> StatusPopover? {
        if let held = heldPopover, held.itemID == itemID {
            heldPopover = nil
            if held.popover.bounds != nil { return held.popover }
        }
        guard case let .menuBarItem(frame, owner, key) = target else { return nil }
        return await withCheckedContinuation { continuation in
            StatusItemMenu.queue.async {
                continuation.resume(returning: StatusPopover.open(owner: owner, key: key, frame: frame))
            }
        }
    }

    private func listWindows() {
        guard !PowerManager.isScreenLocked else {
            conn.send(.windowList, json: [WindowInfo]())
            conn.send(.lockState, json: LockState(isLocked: true))
            return
        }
        Task {
            do {
                let content = try await WindowCatalog.content()
                let entries = await WindowCatalog.entries(in: content)
                self.content = content
                self.entries = Dictionary(entries.map { ($0.info.id, $0) }, uniquingKeysWith: { first, _ in first })
                conn.send(.windowList, json: entries.map(\.info))
            } catch {
                conn.send(.windowList, json: [WindowInfo]())
                conn.send(.error, json: TextMessage(message: Self.describe(error)))
            }
        }
    }

    private func sendThumbnail(_ request: ThumbnailRequest) {
        guard let content, let entry = entries[request.windowID] else { return }
        Task {
            guard let jpeg = await WindowCatalog.thumbnail(of: entry, in: content, maxDimension: min(request.maxDimension, 1024)) else { return }
            conn.send(.thumbnail, ThumbnailPayload.encode(windowID: request.windowID, jpeg: jpeg))
        }
    }

    private func startStream(_ request: StartStream) {
        stopStream()
        let generation = streamGeneration
        PowerManager.wakeDisplay()
        // Permissions can be granted while connected; let the client know where things stand now.
        sendHello()
        Task {
            do {
                guard !PowerManager.isScreenLocked else {
                    throw StreamError(PowerManager.lockedMessage)
                }
                let content = try await WindowCatalog.content()
                // Look again rather than use the listing: windows and menu bar items move.
                guard let entry = await WindowCatalog.entries(in: content).first(where: { $0.info.id == request.windowID }) else {
                    throw StreamError("That window is no longer available.")
                }
                var popover: StatusPopover?
                if case .menuBarItem = entry.target {
                    popover = await self.popover(for: request.windowID, target: entry.target)
                    guard let popover else {
                        throw StreamError("That menu bar item didn't open anything to show.")
                    }
                    // The client moved on while it was opening.
                    guard generation == streamGeneration, !closed else {
                        popover.closeInBackground()
                        return
                    }
                }

                let streamer: WindowStreamer
                do {
                    streamer = try WindowStreamer(entry: entry, content: content, popover: popover)
                } catch {
                    popover?.closeInBackground()
                    throw error
                }
                let conn = self.conn
                streamer.onPacket = { conn.send(.videoFrame, $0) }
                streamer.isCongested = { conn.pendingSends > 4 }
                streamer.onEnded = { [weak self, weak streamer] reason in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.streamEnded(streamer, reason: reason) }
                    }
                }
                do {
                    try await streamer.start()
                } catch {
                    popover?.closeInBackground()
                    throw error
                }
                let info = streamer.startedInfo

                // A newer start/stop arrived while this one was starting up.
                guard generation == streamGeneration, !closed else {
                    streamer.stop()
                    return
                }
                self.streamer = streamer
                router.target = streamer
                streamingTitle = "\(info.appName) — \(info.title)"
                conn.send(.streamStarted, json: info)
                onChange?()
            } catch {
                guard generation == streamGeneration else { return }
                conn.send(.error, json: TextMessage(message: Self.describe(error)))
            }
        }
    }

    private func stopStream() {
        streamGeneration += 1
        router.target = nil
        streamer?.stop()
        streamer = nil
        if streamingTitle != nil {
            streamingTitle = nil
            onChange?()
        }
    }

    private func streamEnded(_ ended: WindowStreamer?, reason: String) {
        guard let ended, ended === streamer else { return }
        stopStream()
        conn.send(.streamEnded, json: TextMessage(message: reason))
    }

    private static func describe(_ error: Error) -> String {
        if error is StreamError {
            return error.localizedDescription
        }
        if !Permissions.screenRecording {
            return "OGConnect Server doesn't have Screen Recording permission on the Mac. Grant it in System Settings › Privacy & Security, then relaunch the server."
        }
        return error.localizedDescription
    }
}
