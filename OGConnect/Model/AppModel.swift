import Foundation
import SwiftUI
import UIKit

struct SavedConnection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var port: UInt16 = OGProtocol.defaultPort

    var displayName: String { name.isEmpty ? host : name }
}

enum Route: Hashable {
    case windows
    case viewer(WindowInfo)
    case dock
    case dockFolder(DockItem)
}

struct PasswordPrompt: Identifiable {
    let id = UUID()
    var connection: SavedConnection
    var message: String?
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var connections: [SavedConnection] = []
    @Published var path: [Route] = []
    @Published private(set) var session: RemoteSession?
    @Published private(set) var activeConnection: SavedConnection?
    @Published private(set) var connectingID: UUID?
    @Published var passwordPrompt: PasswordPrompt?
    @Published var alertMessage: String?

    /// The password the open session was made with, held in memory only, so a connection that
    /// drops (iPadOS cuts it when the app is suspended) can be reopened without asking again.
    private var sessionPassword: String?
    private var connectedAt = Date.distantPast
    /// A connection that dropped or was closed for the background, and where to return to once it's reopened.
    private var pendingResume: (connection: SavedConnection, password: String, routes: [Route])?
    private var isActive = true
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private static let storageKey = "connections"
    private static let keychainService = "com.onegenius.ogconnect"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([SavedConnection].self, from: data) {
            connections = saved
        }
    }

    // MARK: - Saved connections

    func save(_ connection: SavedConnection) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            // A password saved for one Mac shouldn't be offered to another.
            if connections[index].host != connection.host || connections[index].port != connection.port {
                forgetPassword(for: connection)
            }
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        persist()
    }

    func delete(_ connection: SavedConnection) {
        forgetPassword(for: connection)
        connections.removeAll { $0.id == connection.id }
        persist()
    }

    func hasSavedPassword(for connection: SavedConnection) -> Bool {
        Keychain.get(service: Self.keychainService, account: connection.id.uuidString) != nil
    }

    func forgetPassword(for connection: SavedConnection) {
        Keychain.delete(service: Self.keychainService, account: connection.id.uuidString)
        objectWillChange.send()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(connections) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    // MARK: - Connecting

    func open(_ connection: SavedConnection) {
        guard connectingID == nil else { return }
        if let password = Keychain.get(service: Self.keychainService, account: connection.id.uuidString) {
            connect(connection, password: password, remember: true)
        } else {
            passwordPrompt = PasswordPrompt(connection: connection)
        }
    }

    /// `routes` is where to go once connected; a reopened connection returns to where it was.
    func connect(_ connection: SavedConnection, password: String, remember: Bool,
                 routes: [Route] = [.windows], isResuming: Bool = false, attempt: Int = 1) {
        guard connectingID == nil else { return }
        connectingID = connection.id

        let session = RemoteSession()
        session.onClosed = { [weak self, weak session] message in
            self?.sessionClosed(session, message: message)
        }
        session.onError = { [weak self, weak session] message in
            self?.sessionFailed(session, message: message)
        }

        Task {
            var retry = false
            do {
                try await session.connect(host: connection.host, port: connection.port, password: password)
                if remember {
                    Keychain.set(password, service: Self.keychainService, account: connection.id.uuidString)
                } else {
                    forgetPassword(for: connection)
                }
                self.session = session
                activeConnection = connection
                sessionPassword = password
                connectedAt = .now
                path = routes.isEmpty ? [.windows] : routes
            } catch let failure as ConnectFailure {
                if failure.isAuthentication {
                    forgetPassword(for: connection)
                    passwordPrompt = PasswordPrompt(connection: connection, message: failure.message)
                } else if isResuming && attempt < 3 {
                    // Wi-Fi can take a moment to come back after the iPad wakes or the app returns.
                    retry = true
                    try? await Task.sleep(for: .seconds(2))
                } else if isResuming {
                    alertMessage = "The connection to the Mac was lost and couldn't be reopened. \(failure.message)"
                } else {
                    alertMessage = failure.message
                }
            } catch {
                alertMessage = error.localizedDescription
            }
            connectingID = nil
            if retry {
                connect(connection, password: password, remember: remember, routes: routes,
                        isResuming: true, attempt: attempt + 1)
            }
        }
    }

    func disconnect() {
        guard let session else { return }
        self.session = nil
        activeConnection = nil
        sessionPassword = nil
        pendingResume = nil
        session.onClosed = nil
        session.disconnect()
    }

    // MARK: - Background

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            isActive = false
            // Keep the connection up for a quick trip to another app; iPadOS allows about 30 seconds.
            guard session != nil, backgroundTask == .invalid else { return }
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "OGConnect connection") { [weak self] in
                MainActor.assumeIsolated { self?.closeForBackground() }
            }
        case .active:
            isActive = true
            endBackgroundTask()
            resumeIfNeeded()
        default:
            break
        }
    }

    /// The app is about to be suspended, which would kill the connection anyway. Close it cleanly
    /// and reopen it when the app comes back.
    private func closeForBackground() {
        defer { endBackgroundTask() }
        guard let session, let connection = activeConnection, let password = sessionPassword else { return }
        pendingResume = (connection, password, path)
        self.session = nil
        activeConnection = nil
        sessionPassword = nil
        session.onClosed = nil
        session.disconnect()
        path = []
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func resumeIfNeeded() {
        guard isActive, connectingID == nil, let resume = pendingResume else { return }
        pendingResume = nil
        connect(resume.connection, password: resume.password, remember: hasSavedPassword(for: resume.connection),
                routes: resume.routes, isResuming: true)
    }

    private func sessionClosed(_ closed: RemoteSession?, message: String?) {
        guard let closed, closed === session else { return }
        let routes = path
        let connection = activeConnection
        let password = sessionPassword
        // Clear the session before the path, so emptying the path doesn't count as the user leaving.
        session = nil
        activeConnection = nil
        sessionPassword = nil
        path = []
        // Reopen it quietly, unless it was only just opened, which means reconnecting won't help.
        if let connection, let password, !isActive || Date.now.timeIntervalSince(connectedAt) > 5 {
            pendingResume = (connection, password, routes)
            resumeIfNeeded()
        } else {
            alertMessage = message ?? "The connection to the Mac was lost."
        }
    }

    /// The server refused a request or the stream ended; the connection itself is still good.
    private func sessionFailed(_ failed: RemoteSession?, message: String?) {
        guard let failed, failed === session else { return }
        // Back to where the window was opened from: the window list, the Dock or one of its folders.
        if let viewer = path.firstIndex(where: { if case .viewer = $0 { true } else { false } }) {
            path = viewer > 0 ? Array(path[..<viewer]) : [.windows]
        }
        if let message { alertMessage = message }
    }
}
