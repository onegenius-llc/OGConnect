import SwiftUI

/// The Mac's Dock as a grid of icons. Tapping an app opens it on the Mac and goes to its window;
/// holding one shows its Dock menu; folders open here as grids of their own.
struct DockView: View {
    @ObservedObject var session: RemoteSession

    var body: some View {
        DockGrid(session: session, groups: session.dock?.groups ?? [], hasMenus: true)
            .overlay {
                if session.dock == nil {
                    ProgressView("Loading the Dock…")
                } else if session.dock?.groups.isEmpty == true {
                    ContentUnavailableView("The Dock Is Empty", systemImage: "dock.rectangle")
                }
            }
            .navigationTitle("Dock")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        session.refreshDock()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
            }
            // Again on coming back from a window, since running apps and badges change.
            .onAppear { session.refreshDock() }
    }
}

/// What's in one of the Dock's folders, or a folder inside one.
struct DockFolderView: View {
    @ObservedObject var session: RemoteSession
    let folder: DockItem

    private var listing: FolderListing? { folder.url.flatMap { session.folders[$0] } }

    var body: some View {
        DockGrid(session: session, groups: listing.map { [$0.items] } ?? [], hasMenus: false)
            .overlay {
                if let listing {
                    if let error = listing.error {
                        ContentUnavailableView("Can't Open Folder", systemImage: "folder", description: Text(error))
                    } else if listing.items.isEmpty {
                        ContentUnavailableView("Empty Folder", systemImage: "folder")
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(folder.title)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if let url = folder.url { session.requestFolder(url) }
            }
    }
}

/// Dock items in groups, with what happens when they're tapped or held.
private struct DockGrid: View {
    @ObservedObject var session: RemoteSession
    let groups: [[DockItem]]
    /// Whether holding an item shows its Dock menu; only items in the Dock itself have one.
    let hasMenus: Bool

    @EnvironmentObject private var model: AppModel
    /// The item being opened on the Mac, until it says what it showed.
    @State private var opening: DockItem?
    /// The item whose Dock menu is showing, or was just used, in case its entry opens a window.
    @State private var menuItem: DockItem?
    @State private var showsMenu = false
    /// Windows to pick from when opening an item showed more than one.
    @State private var choices: [WindowInfo] = []
    @State private var showsChoices = false
    @State private var errorMessage: String?
    @State private var heldCount = 0

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                    if index > 0 {
                        Divider().padding(.horizontal, 20)
                    }
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(group) { item in
                            cell(item)
                        }
                    }
                    .padding(20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sensoryFeedback(.impact, trigger: heldCount)
        .onChange(of: session.dockOpenedCount) { _, _ in
            if let opened = session.dockOpened { handle(opened) }
        }
        .confirmationDialog("Which window?", isPresented: $showsChoices, titleVisibility: .visible) {
            ForEach(choices) { window in
                Button(window.title) { show(window) }
            }
        }
        .alert("Couldn't Open", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func cell(_ item: DockItem) -> some View {
        DockCell(item: item, icon: session.dockIcons[item.id], isOpening: opening?.id == item.id)
            .onAppear { session.requestDockIcon(item) }
            .onTapGesture { tap(item) }
            .onLongPressGesture(minimumDuration: 0.4) { hold(item) }
            .popover(isPresented: Binding(get: { showsMenu && menuItem?.id == item.id }, set: { if !$0 { showsMenu = false } })) {
                MenuBrowser(session: session, appName: item.displayTitle, dockItem: item) {
                    showsMenu = false
                }
            }
    }

    private func tap(_ item: DockItem) {
        guard opening == nil else { return }
        if item.kind == .folder {
            model.path.append(.dockFolder(item))
        } else {
            opening = item
            session.openDockItem(item)
        }
    }

    private func hold(_ item: DockItem) {
        guard hasMenus, opening == nil else { return }
        heldCount += 1
        session.resetMenus()
        menuItem = item
        showsMenu = true
    }

    /// The Mac's answer to opening an item here, or to an entry in one of its menus that opened a window.
    private func handle(_ opened: DockOpened) {
        if opening?.id == opened.itemID {
            opening = nil
        } else if menuItem?.id != opened.itemID {
            // Opened from another screen.
            return
        }
        menuItem = nil
        if let error = opened.error {
            errorMessage = error
        } else if opened.windows.count == 1, let window = opened.windows.first {
            show(window)
        } else if !opened.windows.isEmpty {
            choices = opened.windows
            showsChoices = true
        }
    }

    private func show(_ window: WindowInfo) {
        model.path.append(.viewer(window))
    }
}

private struct DockCell: View {
    let item: DockItem
    let icon: UIImage?
    let isOpening: Bool

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let icon {
                        Image(uiImage: icon)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: item.symbolName)
                            .font(.system(size: 34))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
                            .padding(4)
                    }
                }
                .frame(width: 76, height: 76)
                .opacity(isOpening ? 0.4 : 1)
                .overlay {
                    if isOpening { ProgressView() }
                }

                if let badge = item.badge {
                    Text(badge)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.red, in: Capsule())
                        .offset(x: 6, y: -4)
                }
            }

            Text(item.displayTitle)
                .font(.caption)
                .multilineTextAlignment(.center)
                .lineLimit(2, reservesSpace: true)

            // Marks apps that are running, like the dot under a Dock icon.
            Circle()
                .fill(item.isRunning == true ? Color.secondary : Color.clear)
                .frame(width: 5, height: 5)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

extension DockItem {
    /// The title as the Dock shows it: a link's is its address, made readable.
    var displayTitle: String {
        guard kind == .link, let url = URL(string: url ?? title) else { return title }
        guard var host = url.host(percentEncoded: false), !host.isEmpty else { return title }
        // Bonjour names like "Mac Studio._rfb._tcp.local" end in their service type.
        if let range = host.range(of: "._") { host = String(host[..<range.lowerBound]) }
        return host
    }

    var symbolName: String {
        switch kind {
        case .app: "app.dashed"
        case .folder: "folder.fill"
        case .file: "doc.fill"
        case .link: "link"
        case .window: "macwindow"
        case .trash: "trash"
        case .other: "square.dashed"
        }
    }
}
