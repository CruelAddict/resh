import Foundation

public struct RexTarget: Codable, Sendable {
    public var clientID: String?
    public var server: String
    /// Connected host labels supplied by the invoking Rex.app. Nil for the background catalog.
    public var remoteHosts: Set<String>?
    public init(clientID: String? = nil, server: String? = nil, remoteHosts: Set<String>? = nil) {
        self.clientID = clientID
        self.remoteHosts = remoteHosts
        let socket = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/rex/server.sock")
        self.server = server ?? socket.absoluteString.replacingOccurrences(of: "file://", with: "unix://")
    }

    public func isConnected(to host: RexHost) -> Bool {
        remoteHosts?.isDisjoint(with: host.labels) == false
    }
}

public struct RexSession: Codable, Sendable {
    public let sessionID: String
    public let label: String
    public init(sessionID: String, label: String) { self.sessionID = sessionID; self.label = label }
    enum CodingKeys: String, CodingKey { case sessionID = "session_id", label }
}

public protocol RexAPICalling: Sendable {
    func updateHosts(_ hosts: [RexHost])
    func call(_ method: String, arguments: Data, server: String, timeout: TimeInterval) throws -> Data
}

public struct RexClient: Sendable {
    public let tools: Tools
    public private(set) var target: RexTarget
    public let runner: any CommandRunning
    public let apiCaller: (any RexAPICalling)?
    var switchDeadline: TimeInterval?
    private var hostLabel: String?
    public init(tools: Tools, target: RexTarget, runner: any CommandRunning = SystemCommandRunner(), apiCaller: (any RexAPICalling)? = nil) {
        self.tools = tools; self.target = target; self.runner = runner; self.apiCaller = apiCaller
    }

    public func at(_ target: RexTarget) -> RexClient {
        var client = self
        client.target = target
        client.hostLabel = nil
        return client
    }

    public func at(_ host: RexHost) -> RexClient {
        var client = at(RexTarget(server: host.server))
        client.hostLabel = host.label
        return client
    }

    private func remaining(_ timeout: TimeInterval) throws -> TimeInterval {
        guard let switchDeadline else { return timeout }
        let remaining = switchDeadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else {
            let message = "Request timed out."
            throw ReshError(message, userMessage: message)
        }
        return min(timeout, remaining)
    }

    public func command(_ arguments: [String], timeout: TimeInterval = 5) throws -> Data {
        let timeout = try remaining(timeout)
        let operation = arguments.prefix { $0 != "--args" && !$0.hasPrefix("{") }.joined(separator: " ")
        DebugLog.shared.record(operation, source: "rex:\(target.server)")
        let result = try runner.run(tools.rex,
            ["--autostart=false", "--timeout", "\(timeout)s", "--server", target.server] + arguments, timeout: timeout)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let error = ReshError(message.isEmpty ? "Rex command failed (\(result.status))." : message,
                userMessage: userMessage(for: message, operation: operation))
            DebugLog.shared.record(error, source: "rex:\(target.server):\(operation)")
            throw error
        }
        return result.stdout
    }

    // Only show recognized errors in the picker, never arbitrary stderr.
    private func userMessage(for message: String, operation: String) -> String? {
        let text = message.lowercased()
        if text.contains("code=timeout") || text.contains("timed out") || text.contains("context deadline exceeded") {
            return "Request timed out."
        }
        if operation.contains("do session.select"), text.contains("remote control"), text.contains("disabled") || text.contains("enable") {
            return "Enable Remote Control in Rex Settings → General → Client Info to switch sessions."
        }
        if operation == "api call session.create",
           text.contains("too many sessions") || text.contains("session limit") || text.contains("maximum number of sessions")
           || (text.contains("server already has its maximum of") && text.contains(" sessions")) {
            return hostLabel.map { "Session limit reached on ‘\($0)’." } ?? "Session limit reached."
        }
        return nil
    }
    public func api(_ method: String, _ arguments: [String: Any]) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: arguments)
        if let apiCaller {
            let started = ProcessInfo.processInfo.systemUptime
            defer { DebugLog.shared.record("\(method): \((ProcessInfo.processInfo.systemUptime - started) * 1000) ms", source: "rex:\(target.server)") }
            do { return try apiCaller.call(method, arguments: data, server: target.server, timeout: remaining(5)) }
            catch {
                let message = error.localizedDescription
                throw ReshError(message, userMessage: userMessage(for: message, operation: "api call " + method)
                    ?? (error as? ReshError)?.userMessage)
            }
        }
        let json = String(decoding: data, as: UTF8.self)
        return try command(["api", "call", method, json])
    }
    public func sessions(timeout: TimeInterval = 5) throws -> [RexSession] {
        let data = try apiCaller?.call("session.list", arguments: Data("{}".utf8), server: target.server, timeout: remaining(timeout))
            ?? command(["ls", "--json"], timeout: timeout)
        let reply = try JSONDecoder().decode([String: [RexSession]?].self, from: data)
        guard let sessions = reply["sessions"] else { throw ReshError("Rex returned an invalid session list.") }
        return sessions ?? []
    }

    private struct App {
        let id: String
        let pid: Int32?
        let label: String?
    }

    private func connectedApps() throws -> [App] {
        let data = try apiCaller == nil ? command(["client", "list", "--json"]) : api("client.list", ["kinds": ["app"]])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["clients"] as? [[String: Any]] ?? []).compactMap { client in
            guard let info = client["info"] as? [String: Any],
                  info["kind"] as? String == "app", info["platform"] as? String == "macos",
                  client["connection_state"] as? String != "lost",
                  let id = client["client_id"] as? String, !id.isEmpty else { return nil }
            return App(id: id, pid: (client["principal"] as? [String: Any])?["pid"] as? Int32,
                label: info["label"] as? String)
        }
    }

    public func resolveClient() throws -> (id: String, rexAppPID: Int32?) {
        let apps = try connectedApps().filter { target.clientID == nil || $0.id == target.clientID }
        guard apps.count == 1, let app = apps.first else {
            throw ReshError("Cannot identify the Rex app. Open resh from ⌘S in Rex, or pass --client CLIENT_ID.")
        }
        return (app.id, app.pid)
    }

    /// Rex assigns a different client ID on each server. Resolve it at selection time.
    func resolvingApp(on host: RexHost?) throws -> RexClient {
        guard let host else { return at(RexTarget(clientID: try resolveClient().id, server: target.server)) }
        guard target.isConnected(to: host) else { throw host.connectionError() }
        var destination = at(host)
        let apps: [App]
        do {
            apps = try destination.connectedApps()
        } catch {
            throw host.connectionError(error)
        }
        guard !apps.isEmpty else { throw host.connectionError() }
        // Even a single remaining connection can belong to a different Mac.
        let label = try connectedApps().first { $0.id == target.clientID }?.label
        let matches = apps.filter { $0.label == label }
        guard label?.isEmpty == false, matches.count == 1, let app = matches.first else {
            let message = "Can’t identify this Mac on ‘\(host.label)’. Set a unique Label in Rex Settings → General → Client Info."
            throw ReshError(message, userMessage: message)
        }
        destination.target.clientID = app.id
        return destination
    }

    public func select(_ sessionID: String, windowID: String? = nil) throws {
        let clientID = try target.clientID ?? resolveClient().id
        var values = ["session_id": sessionID]
        if let windowID { values["window_id"] = windowID }
        if apiCaller != nil {
            do {
                let timeout = max(1, Int(try remaining(5) * 1000))
                _ = try api("client.perform", ["client_id": clientID, "action": "session.select", "args": values, "timeout_ms": timeout])
            } catch {
                let message = error.localizedDescription
                throw ReshError(message, userMessage: userMessage(for: message, operation: "do session.select")
                    ?? (error as? ReshError)?.userMessage)
            }
            return
        }
        let arguments = String(decoding: try JSONSerialization.data(withJSONObject: values), as: UTF8.self)
        _ = try command(["-C", clientID, "do", "session.select", "--args", arguments, "--json"])
    }
}
