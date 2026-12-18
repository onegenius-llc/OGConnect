import SwiftUI

private struct MenuDestination: Hashable {
    var path: [Int]
    var title: String
}

/// The Mac app's menu bar as a drop-down: pick a menu, then an item, and it's triggered on the Mac.
/// Each level is fetched when it's opened, so enabled states and checkmarks are current.
///
/// With `itemID` it's a menu bar item's menu instead. If the item shows a popover rather than a
/// menu, `opensWindow` is called so it can be shown as a stream. With `dockItem` it's a Dock item's menu.
struct MenuBrowser: View {
    @ObservedObject var session: RemoteSession
    let appName: String
    var itemID: UInt32?
    var dockItem: DockItem?
    let dismiss: () -> Void
    var opensWindow: (() -> Void)?

    var body: some View {
        NavigationStack {
            MenuLevel(session: session, itemID: itemID, dockItem: dockItem, path: [], title: appName,
                      dismiss: dismiss, opensWindow: opensWindow)
                .navigationDestination(for: MenuDestination.self) { destination in
                    MenuLevel(session: session, itemID: itemID, dockItem: dockItem, path: destination.path,
                              title: destination.title, dismiss: dismiss, opensWindow: nil)
                }
        }
        .frame(minWidth: 360, idealWidth: 380, minHeight: 520, idealHeight: 620)
    }
}

private struct MenuLevel: View {
    @ObservedObject var session: RemoteSession
    let itemID: UInt32?
    let dockItem: DockItem?
    let path: [Int]
    let title: String
    let dismiss: () -> Void
    let opensWindow: (() -> Void)?

    private var key: MenuKey { MenuKey(itemID: itemID, dockItemID: dockItem?.id, path: path) }

    /// Items split into groups wherever the Mac menu has a separator line.
    private var groups: [[MenuItemInfo]] {
        guard let items = session.menus[key]?.items else { return [] }
        return items.split(whereSeparator: \.isSeparator).map(Array.init)
    }

    var body: some View {
        List {
            ForEach(groups, id: \.first?.index) { group in
                Section {
                    ForEach(group) { item in
                        row(item)
                    }
                }
            }
        }
        .overlay {
            if let listing = session.menus[key] {
                if listing.opensWindow == true {
                    ProgressView()
                } else if let error = listing.error {
                    ContentUnavailableView("Menus Unavailable", systemImage: "menubar.rectangle", description: Text(error))
                } else if listing.items.isEmpty {
                    ContentUnavailableView("Empty Menu", systemImage: "menubar.rectangle")
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // A menu bar item's or Dock item's menu has to be opened on the Mac to be read, so it's
            // read once; the shared app's menus are read again each time, to stay current.
            if (itemID == nil && dockItem == nil) || session.menus[key] == nil {
                session.requestMenu(path: path, itemID: itemID, dockItem: dockItem)
            }
        }
        .onChange(of: session.menus[key]?.opensWindow) { _, opens in
            if opens == true { opensWindow?() }
        }
    }

    @ViewBuilder
    private func row(_ item: MenuItemInfo) -> some View {
        if item.hasSubmenu {
            NavigationLink(value: MenuDestination(path: path + [item.index], title: item.title)) {
                Text(item.title)
            }
            .disabled(!item.enabled)
        } else {
            Button {
                session.performMenu(path: path + [item.index], title: item.title, itemID: itemID, dockItem: dockItem)
                dismiss()
            } label: {
                HStack {
                    Text(item.title)
                        .foregroundStyle(item.enabled ? Color.primary : Color.secondary)
                    Spacer()
                    if item.checked {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                    }
                    if let shortcut = item.shortcut {
                        Text(shortcut)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
            .disabled(!item.enabled)
        }
    }
}
