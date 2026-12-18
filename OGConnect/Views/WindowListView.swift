import SwiftUI

struct WindowListView: View {
    @ObservedObject var session: RemoteSession
    let title: String

    @EnvironmentObject private var model: AppModel
    @State private var showsAppPicker = false
    /// The menu bar item whose menu is showing.
    @State private var openMenuItem: WindowInfo?

    private let columns = [GridItem(.adaptive(minimum: 260), spacing: 20)]

    private var screens: [WindowInfo] { session.windows.filter { $0.isDisplay == true || $0.isDock == true } }
    private var appWindows: [WindowInfo] {
        session.windows.filter { $0.isMenuBarItem != true && $0.isDisplay != true && $0.isDock != true }
    }
    private var menuBarItems: [WindowInfo] { session.windows.filter { $0.isMenuBarItem == true } }

    var body: some View {
        Group {
            if session.isLocked {
                LockedView(session: session)
            } else {
                windowGrid
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showsAppPicker = true
                } label: {
                    Label("Open App", systemImage: "plus.app")
                }
                .disabled(session.isLocked)

                Button {
                    session.refreshWindows()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
        }
        .sheet(isPresented: $showsAppPicker) {
            AppPickerView(session: session)
        }
        .onAppear { session.refreshWindows() }
    }

    private var windowGrid: some View {
        ScrollView {
            if let hello = session.hello, !hello.canCapture || !hello.canControl {
                permissionNotice(hello)
            }
            if !menuBarItems.isEmpty {
                menuBar
            }
            if !screens.isEmpty {
                section("Screens", screens)
            }
            if !appWindows.isEmpty {
                section(screens.isEmpty ? nil : "Windows", appWindows)
            }
        }
        // An empty scroll view can shrink to nothing, and the overlay would be squeezed with it.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if appWindows.isEmpty && menuBarItems.isEmpty && screens.isEmpty {
                if session.isLoadingWindows {
                    ProgressView("Loading windows…")
                } else {
                    ContentUnavailableView("No Windows", systemImage: "macwindow",
                                           description: Text("There are no open windows on the Mac's current desktop."))
                }
            }
        }
    }

    private func section(_ title: String?, _ windows: [WindowInfo]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(.headline)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
            }
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(windows) { window in
                    // The Dock is shown as icons of its own, by a server that can list it.
                    NavigationLink(value: window.isDock == true && session.supportsDock ? Route.dock : Route.viewer(window)) {
                        WindowCard(window: window, thumbnail: session.thumbnails[window.id])
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, title == nil ? 20 : 12)
        }
    }

    /// The Mac's menu bar items. Opening one shows its menu as a list here, or if it shows a popover
    /// instead, streams just the popover.
    private var menuBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Menu Bar")
                .font(.headline)
                .padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(menuBarItems) { item in
                        Button {
                            session.resetMenus()
                            openMenuItem = item
                        } label: {
                            MenuBarChip(item: item, image: session.thumbnails[item.id])
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: menuBinding(for: item)) {
                            MenuBrowser(session: session, appName: item.title, itemID: item.id) {
                                openMenuItem = nil
                            } opensWindow: {
                                openMenuItem = nil
                                model.path.append(.viewer(item))
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.top, 16)
    }

    private func menuBinding(for item: WindowInfo) -> Binding<Bool> {
        Binding(get: { openMenuItem?.id == item.id },
                set: { if !$0, openMenuItem?.id == item.id { openMenuItem = nil } })
    }

    private func permissionNotice(_ hello: ServerHello) -> some View {
        Label {
            Text(hello.canCapture
                 ? "OGConnect Server doesn't have Accessibility permission on \(hello.name), so you can watch windows but not control them."
                 : "OGConnect Server doesn't have Screen Recording permission on \(hello.name), so it can't share windows.")
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
        .padding([.horizontal, .top], 20)
    }
}

/// Shown instead of the window list while the Mac is at its lock screen.
private struct LockedView: View {
    @ObservedObject var session: RemoteSession
    @State private var password = ""

    var body: some View {
        // Fills the screen and scrolls, so the keyboard can't squeeze it; centered when there's room.
        GeometryReader { proxy in
            ScrollView {
                content
                    .padding(32)
                    .frame(maxWidth: 520)
                    .frame(width: proxy.size.width)
                    .frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var content: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.fill")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("\(session.hello?.name ?? "The Mac") is Locked")
                .font(.title.bold())
                .multilineTextAlignment(.center)
            Text("Enter the password for your Mac user account to unlock it. It's sent only to your Mac and isn't saved.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Mac password", text: $password)
                .font(.title3)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                .frame(maxWidth: 400)
                .submitLabel(.go)
                .onSubmit(unlock)
            if let message = session.unlockMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: unlock) {
                if session.isUnlocking {
                    ProgressView()
                        .frame(minWidth: 120)
                } else {
                    Text("Unlock")
                        .frame(minWidth: 120)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(password.isEmpty || session.isUnlocking)
        }
    }

    private func unlock() {
        guard !password.isEmpty, !session.isUnlocking else { return }
        session.unlock(password: password)
        password = ""
    }
}

private struct MenuBarChip: View {
    let item: WindowInfo
    let image: UIImage?

    var body: some View {
        VStack(spacing: 4) {
            // The picture is a cut-out of the Mac's own menu bar, background included.
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.quaternary)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(5)
                } else {
                    // Items macOS has hidden for lack of room have no picture.
                    Image(systemName: "menubar.rectangle")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 72, height: 44)

            Text(item.title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 76)
        }
        .contentShape(Rectangle())
    }
}

private struct WindowCard: View {
    let window: WindowInfo
    let thumbnail: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.quaternary)
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(8)
                } else {
                    Image(systemName: window.isDock == true ? "dock.rectangle" : window.isDisplay == true ? "display" : "macwindow")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)

            VStack(alignment: .leading, spacing: 2) {
                Text(window.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(window.appName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
        }
        .contentShape(Rectangle())
    }
}
