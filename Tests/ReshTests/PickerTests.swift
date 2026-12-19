import AppKit
import Combine
import Foundation
import ReshCore
import Testing
@testable import Resh

private final class CommandStub: CommandRunning, @unchecked Sendable {
    let directory: URL
    let tools = Tools(rex: "/not/rex", zoxide: nil, fd: nil, rexApp: "/not/Rex.app")
    private let lock = NSLock()
    private let reply: ([String]) throws -> [String: Any]

    init(_ reply: @escaping ([String]) throws -> [String: Any]) throws {
        self.reply = reply
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("resh-picker-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval, directory: String?) throws -> CommandResult {
        lock.lock(); defer { lock.unlock() }
        return CommandResult(stdout: try JSONSerialization.data(withJSONObject: reply(arguments)))
    }
}

private final class ScreenStub: NSScreen {
    private let number: UInt32
    private let bounds: CGRect

    init(_ number: UInt32, frame: CGRect) {
        self.number = number; self.bounds = frame
        super.init()
    }
    override var frame: CGRect { bounds }
    override var visibleFrame: CGRect { bounds }
    override var deviceDescription: [NSDeviceDescriptionKey: Any] {
        [NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: number)]
    }
}

private final class WindowFrameStub: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var frames: [CGRect?]
    private let starts = AsyncStream<Void>.makeStream()

    init(_ frames: [CGRect?]) { self.frames = frames }
    func waitUntilStarted() async throws {
        var iterator = starts.stream.makeAsyncIterator()
        try #require(await iterator.next() != nil)
    }
    func read() -> CGRect? {
        let frame = lock.withLock { frames.removeFirst() }
        starts.continuation.yield(())
        ready.wait()
        return frame
    }
}

extension PickerTests {
    @Test(arguments: [
        ("сщву", "code"), ("GHBDTN", "ПРИВЕТ"), ("йц", "qw"),
        ("цщкл.фзш", "work/api"), ("zoga", "yoga"), ("m[nchen", "münchen"), ("сщву 🚀", "code 🚀"),
    ])
    func keyboardLayoutQueries(_ query: String, _ alternative: String) {
        #expect(KeyboardLayouts.fixture.alternatives(for: query).contains(alternative))
        #expect(KeyboardLayouts([]).alternatives(for: query).isEmpty)
    }

    @Test @MainActor func numberedShortcutsSkipTheCurrentSession() async throws {
        var selected: String?
        let stub = try CommandStub { arguments in
            if arguments.contains("client") {
                return ["clients": [["client_id": "client:test", "info": ["kind": "app", "platform": "macos"]]]]
            }
            if arguments.contains("session.select") {
                let index = try #require(arguments.firstIndex(of: "--args"))
                let value = try JSONSerialization.jsonObject(with: Data(arguments[index + 1].utf8)) as? [String: String]
                selected = value?["session_id"]
                return [:]
            }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub),
            stateURL: stub.directory.appendingPathComponent("state.json"))
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: ConfigurationFile.emptyFixture,
            readTheme: { _, _ in .fixture })
        defer { model.clear() }
        let sessions = ["a", "b", "c"].map { RexSession(sessionID: $0, label: $0) }
        model.prepare(service: service, sessions: sessions)
        model.query = "missing"
        #expect(model.results.isEmpty)
        model.openResult(1)
        #expect(!model.isConnecting)
        model.prepare(service: service, sessions: sessions, currentSessionID: "b")
        model.selection = try #require(model.results.firstIndex { $0.id == "c" })
        model.togglePin()
        model.query = "missing"
        #expect(model.results.isEmpty)
        model.openResult(1)
        #expect(!model.isConnecting)
        model.query = ""
        #expect(model.results.map(\.id) == ["c", "b", "a"])
        var connected = false
        model.onDismiss = { _ in connected = true }
        await model.openResult(2)?.value
        await model.catalog.refreshState().value
        #expect(connected)
        #expect(model.catalog.recentSessionIDs == ["a", "b"])
        #expect(selected == "a")
    }

    @Test(arguments: ["local", "remote", "none"], [false, true])
    @MainActor func createsNamedSessions(activeHost: String, selectionRefused: Bool) async throws {
        var creations = 0, refuse = selectionRefused
        var selected: String?
        let stub = try CommandStub { arguments in
            let index = try #require(arguments.firstIndex(of: "--server"))
            let server = arguments[index + 1]
            if arguments.contains("client") {
                return ["clients": [["client_id": server == "home" ? "client:test" : "client:remote",
                    "info": ["kind": "app", "platform": "macos", "label": "Laptop"]]]]
            }
            if arguments.contains("hosts") {
                return ["hosts": [["host": ["id": "host:build", "label": "build", "endpoints": ["https://build.example"]]]]]
            }
            if arguments.contains("actions") { return ["actions": []] }
            if arguments.contains("ls") {
                var sessions = [["session_id": server == "home" ? "local" : "remote", "label": "Work"]]
                if server == (activeHost == "remote" ? "build" : "home") {
                    sessions.append(["session_id": "new", "label": "Scratch"])
                }
                return ["sessions": sessions]
            }
            if arguments.contains("session.create") {
                #expect(server == (activeHost == "remote" ? "build" : "home"))
                let value = try #require(try JSONSerialization.jsonObject(with: Data(arguments.last!.utf8)) as? [String: Any])
                let windows = try #require(value["initial_windows"] as? [[String: Any]])
                let block = try #require((windows.first?["layout"] as? [String: Any])?["block"] as? [String: Any])
                #expect(value["label"] as? String == "Scratch 'notes'")
                #expect(block["flavor"] as? String == "com.superlogical.terminal.shell")
                #expect((block["options"] as? [String: Any])?.isEmpty == true)
                creations += 1
                return ["session_id": "new"]
            }
            if arguments.contains("session.select") {
                #expect(server == (activeHost == "remote" ? "build" : "home"))
                let client = try #require(arguments.firstIndex(of: "-C"))
                #expect(arguments[client + 1] == (activeHost == "remote" ? "client:remote" : "client:test"))
                if refuse {
                    refuse = false
                    throw ReshError("Remote Control disabled", userMessage: "Enable Remote Control")
                }
                let index = try #require(arguments.firstIndex(of: "--args"))
                let value = try JSONSerialization.jsonObject(with: Data(arguments[index + 1].utf8)) as? [String: String]
                selected = value?["session_id"]
                return [:]
            }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let target = RexTarget(clientID: "client:test", server: "home", remoteHosts: ["build"])
        let service = ReshService(client: RexClient(tools: stub.tools, target: target, runner: stub),
            stateURL: stub.directory.appendingPathComponent("state.json"))
        let sessions = [RexSession(sessionID: "local", label: "Work")]
        var focus: String?
        let model = SearchModel(service: service, tools: stub.tools, sessions: sessions, configurationURL: config,
            readTheme: { _, _ in .fixture }, readFocusedSession: { _ in focus })
        defer { model.clear() }
        model.loadInitial()
        await model.loadingTask?.value
        await model.hostsTask?.value
        let host = try #require(model.hosts.first)
        model.receive(.success(.sessions([RexSession(sessionID: "remote", label: "Build")])), host: host)
        try await waitForValue(model.$isRemoteLoading) { !$0 }
        model.prepare(service: service, sessions: sessions, rexAppPID: 42, currentSessionID: activeHost == "none" ? nil : activeHost)
        let expectedHost = activeHost == "remote" ? host : nil
        #expect(model.newSessionHost == expectedHost)
        if activeHost != "none" { #expect(model.selected?.host != expectedHost) }
        model.query = "  Scratch 'notes'  "
        #expect(model.offersNewSession)
        var connected = false
        model.onDismiss = { _ in connected = true }
        if selectionRefused { await model.createSession()?.value }
        else { await model.openSelection()?.value }
        if selectionRefused {
            #expect(!connected && model.error?.contains("Remote Control") == true)
            await model.createSession()?.value
        }
        await model.catalog.refreshState().value
        #expect(connected)
        let expectedHistory = ["new"] + (activeHost == "none" ? [] : [activeHost])
        #expect(model.catalog.recentSessionIDs == expectedHistory)
        #expect(selected == "new")
        #expect(creations == 1)
        if activeHost != "none" {
            #expect(try await service.connectLast(from: "new") == activeHost)
            focus = "new"
            let previous = expectedHost == nil ? sessions : [RexSession(sessionID: "remote", label: "Build")]
            model.receive(.success(.sessions(previous + [RexSession(sessionID: "new", label: "Scratch")])), host: expectedHost)
            await model.catalog.refreshState().value
            #expect(service.recentSessionIDs() == Array(expectedHistory.reversed()))
        }
    }

    @Test func sessionCreationFollowsHostChanges() async throws {
        let stub = try RexBridgeStub()
        let connection = RexDataConnection(tools: stub.tools, openTransport: { stub.openTransport(server: $0) })
        defer { connection.stop(); connection.waitUntilStopped() }
        let target = RexTarget(clientID: "client:test", server: "home", remoteHosts: ["build"])
        let service = ReshService(client: RexClient(tools: stub.tools, target: target, runner: stub, apiCaller: connection), stateURL: nil)
        for endpoint in ["https://first.example", "https://second.example"] {
            stub.setHosts([RexHost(id: "host:build", label: "build", endpoints: [endpoint])])
            let host = try #require(service.hosts().hosts.first)
            #expect(try await service.createSession(name: "Scratch", host: host) == endpoint + "/Scratch")
        }
    }

    @Test @MainActor func creationWaitsForTheActiveHost() async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                return ["hosts": [["host": ["id": "host:build", "label": "build", "endpoints": ["https://build.example"]]]]]
            }
            if arguments.contains("actions") { return ["actions": []] }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub), stateURL: nil)
        var focus = "local"
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: config,
            readTheme: { _, _ in .fixture }, readFocusedSession: { _ in focus })
        defer { model.clear() }
        model.prepare(service: service, sessions: [RexSession(sessionID: "local", label: "Work")],
            rexAppPID: 42, currentSessionID: focus)
        model.query = "Scratch"
        #expect(model.canCreateSession && model.offersNewSession)
        focus = "remote"
        model.refreshFocus()
        #expect(!model.canCreateSession && !model.offersNewSession)
        model.createSession()
        #expect(!model.isConnecting)
        model.loadInitial()
        await model.loadingTask?.value
        await model.hostsTask?.value
        let host = try #require(model.hosts.first)
        model.receive(.success(.sessions([RexSession(sessionID: "remote", label: "Build")])), host: host)
        try await waitForValue(model.$isRemoteLoading) { !$0 }
        #expect(model.canCreateSession && model.offersNewSession && model.newSessionHost == host)
        focus = "local"
        model.refreshFocus()
        #expect(model.canCreateSession && model.offersNewSession && model.newSessionHost == nil)
    }

    @Test(arguments: ["ready", "loading", "error"])
    @MainActor func launcherTogglesPanel(_ state: String) async throws {
        _ = NSApplication.shared
        let tools = Tools(rex: "/not/rex", zoxide: nil, fd: nil, rexApp: "/not/Rex.app")
        let service = ReshService(client: RexClient(tools: tools, target: RexTarget(clientID: "client:test")), stateURL: nil)
        let controller = PanelController(service: service, tools: tools,
            configurationURL: ConfigurationFile.emptyFixture,
            readWindowFrame: { _ in CGRect(x: 0, y: 0, width: 800, height: 600) },
            readWindowVisibility: { _ in true }, readTheme: { _, _ in .fixture })
        defer { controller.dismiss(focusRex: false); controller.model.clear() }
        func present() -> Bool {
            if state == "error" {
                controller.present(error: ReshError("Cannot connect"))
            } else {
                controller.presentLoading()
                if state == "ready" {
                    controller.prepare(service: service, snapshot: RexSnapshot(client: "client:test", rexAppPID: 1,
                        sessions: [RexSession(sessionID: "s", label: "Session")]))
                }
            }
            return true
        }
        #expect(controller.toggle(open: present))
        while let task = controller.positioningTask {
            try Task.checkCancellation()
            await task.value
        }
        #expect(controller.panel.isVisible)
        controller.model.query = "session"
        #expect(controller.toggle(open: present))
        #expect(!controller.panel.isVisible && !controller.model.isOpening && controller.model.query.isEmpty)
        #expect(controller.toggle(open: present))
        #expect(controller.panel.isVisible)
    }

    @Test(arguments: [("unchanged", false), ("moved", false), ("disconnected", false), ("moved", true)])
    @MainActor func launcherUpdatesDisplayWithoutInterruptingInput(_ change: String, resolveClient: Bool) async throws {
        _ = NSApplication.shared
        let primary = ScreenStub(1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let secondary = ScreenStub(2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        var screens = [primary, secondary]
        let frames = WindowFrameStub([CGRect(x: 100, y: 100, width: 800, height: 600)]
            + (resolveClient ? [nil] : [])
            + [CGRect(x: change == "unchanged" ? 100 : 1600, y: 100, width: 800, height: 600)])
        let tools = Tools(rex: "/not/rex", zoxide: nil, fd: nil, rexApp: "/not/Rex.app")
        let service = ReshService(client: RexClient(tools: tools, target: RexTarget(clientID: "client:test")), stateURL: nil)
        let sessions = [RexSession(sessionID: "a", label: "Session A"), RexSession(sessionID: "b", label: "Session B")]
        let controller = PanelController(service: service, tools: tools, sessions: sessions,
            configurationURL: ConfigurationFile.emptyFixture,
            readWindowFrame: { _ in frames.read() }, readScreens: { screens },
            readWindowVisibility: { _ in true }, readTheme: { _, _ in .fixture })
        defer { frames.ready.signal(); controller.dismiss(focusRex: false); controller.model.clear() }
        controller.presentLoading()
        #expect(controller.panel.isVisible && controller.panel.isKeyWindow)
        frames.ready.signal()
        await controller.positioningTask?.value
        #expect(controller.panel.isVisible)
        controller.dismiss(focusRex: false)
        if change == "disconnected" { screens = [secondary] }
        controller.presentLoading()
        #expect(controller.panel.isVisible)
        if change == "disconnected" {
            frames.ready.signal()
            await controller.positioningTask?.value
            #expect(controller.panel.isVisible && controller.panel.frame.minX >= secondary.frame.minX)
            return
        }
        #expect(controller.panel.isKeyWindow)
        if resolveClient {
            frames.ready.signal()
            await controller.positioningTask?.value
        }
        controller.model.query = "session"
        let json = """
        {"bindings":[{"keys":["ctrl+[KeyB]","[KeyJ]"],"mode":"resh","action":"resh_next"}],
         "modes":[{"name":"resh","exclusive":false}]}
        """
        controller.model.receive(.success(.keymap(Keymap(try JSONDecoder().decode(RexKeymap.self, from: Data(json.utf8))))))
        let prefix = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: controller.panel.windowNumber, context: nil, characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        #expect(controller.handle(prefix))
        let origin = controller.panel.frame.origin
        let responder = controller.panel.firstResponder
        let selected = controller.model.selected?.id
        if resolveClient {
            controller.prepare(service: service, snapshot: RexSnapshot(client: "client:test", rexAppPID: 42, sessions: sessions))
        }
        frames.ready.signal()
        await controller.positioningTask?.value
        #expect(controller.panel.isVisible && controller.panel.isKeyWindow)
        #expect(controller.panel.firstResponder === responder)
        #expect(controller.model.query == "session" && controller.model.selected?.id == selected)
        if change == "moved" { #expect(controller.panel.frame.minX >= secondary.frame.minX) }
        else { #expect(controller.panel.frame.origin == origin) }
        let suffix = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: controller.panel.windowNumber, context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
        #expect(controller.handle(suffix))
        #expect(controller.model.selection == 1)
    }

    @Test @MainActor func launcherDismissalCancelsDisplayCorrection() async throws {
        _ = NSApplication.shared
        let primary = ScreenStub(1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let secondary = ScreenStub(2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        let frames = WindowFrameStub([
            CGRect(x: 100, y: 100, width: 800, height: 600),
            CGRect(x: 1600, y: 100, width: 800, height: 600),
            CGRect(x: 100, y: 100, width: 800, height: 600),
        ])
        let tools = Tools(rex: "/not/rex", zoxide: nil, fd: nil, rexApp: "/not/Rex.app")
        let service = ReshService(client: RexClient(tools: tools, target: RexTarget(clientID: "client:test")), stateURL: nil)
        let controller = PanelController(service: service, tools: tools,
            configurationURL: ConfigurationFile.emptyFixture,
            readWindowFrame: { _ in frames.read() }, readScreens: { [primary, secondary] },
            readWindowVisibility: { _ in true }, readTheme: { _, _ in .fixture })
        defer { frames.ready.signal(); controller.dismiss(focusRex: false); controller.model.clear() }
        controller.presentLoading()
        frames.ready.signal()
        await controller.positioningTask?.value
        try await frames.waitUntilStarted()
        controller.dismiss(focusRex: false)
        controller.presentLoading()
        try await frames.waitUntilStarted()
        let origin = controller.panel.frame.origin
        let positioning = controller.positioningTask
        controller.dismiss(focusRex: false)
        frames.ready.signal()
        await positioning?.value
        #expect(!controller.panel.isVisible && controller.panel.frame.origin == origin)
        controller.presentLoading()
        #expect(controller.panel.isVisible && controller.panel.frame.origin == origin)
        frames.ready.signal()
        await controller.positioningTask?.value
        #expect(controller.panel.frame.origin == origin)
    }

    @Test @MainActor func pickerKeymapUpdatesKeepSearchAndSelection() throws {
        _ = NSApplication.shared
        let tools = Tools(rex: "/not/rex", zoxide: nil, fd: nil, rexApp: "/not/Rex.app")
        let service = ReshService(client: RexClient(tools: tools, target: RexTarget(clientID: "client:test")), stateURL: nil)
        let controller = PanelController(service: service, tools: tools, configurationURL: ConfigurationFile.emptyFixture,
            readTheme: { _, _ in .fixture })
        defer { controller.model.clear() }
        controller.prepare(service: service, snapshot: RexSnapshot(client: "client:test", rexAppPID: 1,
            sessions: [RexSession(sessionID: "a", label: "Session A"), RexSession(sessionID: "b", label: "Session B")]))
        controller.model.query = "session"
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
        for (action, expectedSelection) in [("resh_next", 1), ("resh_previous", 0)] {
            let json = """
            {"bindings":[{"keys":["ctrl+[KeyJ]"],"mode":"resh","action":"\(action)"}],
             "modes":[{"name":"resh","exclusive":false}]}
            """
            let map = Keymap(try JSONDecoder().decode(RexKeymap.self, from: Data(json.utf8)))
            let selection = controller.model.selection
            controller.model.receive(.success(.keymap(map)))
            #expect(controller.model.selection == selection && controller.model.query == "session")
            #expect(controller.handle(event))
            #expect(controller.model.selection == expectedSelection)
        }
    }

    @Test(arguments: ["left", "right", "above", "below"])
    func launcherFollowsRexDisplay(_ arrangement: String) {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary: CGRect
        let window: CGRect
        switch arrangement {
        case "left":
            secondary = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
            window = CGRect(x: -1700, y: 0, width: 1200, height: 800)
        case "right":
            secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
            window = CGRect(x: 1600, y: 0, width: 1200, height: 800)
        case "above":
            secondary = CGRect(x: 0, y: 900, width: 1920, height: 1080)
            window = CGRect(x: 200, y: -1000, width: 1200, height: 800)
        default:
            secondary = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
            window = CGRect(x: 200, y: 1000, width: 1200, height: 800)
        }
        #expect(PanelPlacement.screenIndex(windowFrame: window, screens: [primary, secondary]) == 1)
    }

    @Test func launcherUsesLargestWindowOverlap() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900),
            CGRect(x: 1440, y: 0, width: 1920, height: 1080)]
        #expect(PanelPlacement.screenIndex(windowFrame: CGRect(x: 1300, y: 100, width: 600, height: 600), screens: screens) == 1)
        #expect(PanelPlacement.screenIndex(windowFrame: CGRect(x: 1000, y: 100, width: 600, height: 600), screens: screens) == 0)
    }

    @Test(arguments: [false, true])
    @MainActor func rexActionsUseCallingContext(_ refused: Bool) async throws {
        _ = NSApplication.shared
        var calls = 0
        let stub = try CommandStub { arguments in
            #expect(arguments.contains("dev_layout"))
            for (flag, value) in [("-C", "client:test"), ("-s", "a"), ("--server", "home")] {
                let index = try #require(arguments.firstIndex(of: flag))
                #expect(arguments[index + 1] == value)
            }
            let index = try #require(arguments.firstIndex(of: "--args"))
            let args = try JSONDecoder().decode([String: KeyArgument].self, from: Data(arguments[index + 1].utf8))
            #expect(args["layout"] == .object(["paths": .array([.string("src"), .null]),
                "scale": .number(0.5), "count": .integer(2), "focus": .boolean(true)]))
            calls += 1
            if refused { throw ReshError("Action refused") }
            return [:]
        }
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test", server: "home"), runner: stub), stateURL: nil)
        let controller = PanelController(service: service, tools: stub.tools, configurationURL: ConfigurationFile.emptyFixture,
            readTheme: { _, _ in .fixture })
        defer { controller.model.clear() }
        controller.prepare(service: service, snapshot: RexSnapshot(client: "client:test", rexAppPID: 1,
            sessions: [RexSession(sessionID: "a", label: "Current"), RexSession(sessionID: "b", label: "Other")]), currentSessionID: "a")
        let json = """
        {"bindings":[{"keys":["ctrl+[KeyJ]"],"mode":"resh","action":"dev_layout",
          "args":{"layout":{"paths":["src",null],"scale":0.5,"count":2,"focus":true}}}],
         "modes":[{"name":"resh","exclusive":false}]}
        """
        controller.model.receive(.success(.keymap(Keymap(try JSONDecoder().decode(RexKeymap.self, from: Data(json.utf8))))))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
        #expect(controller.handle(event))
        await controller.model.actionTask?.value
        #expect(calls == 1 && controller.model.selected?.id == "b" && controller.model.sessionCount == 2)
        #expect((controller.model.error != nil) == refused)
    }

    @Test func launcherReplacesOutdatedService() throws {
        var running: [String: Any]? = ["version": "0.0.1"]
        var lifecycle: [String] = []
        let stub = try CommandStub { arguments in
            if arguments.contains("resh_serve") {
                lifecycle.append("start")
                running = ["version": ServiceLauncher.version]
            }
            return [:]
        }
        let launcher = ServiceLauncher(directory: stub.directory, runner: stub, send: { request in
            if request.operation == "quit" {
                lifecycle.append("quit")
                running = nil
            }
            return running
        })
        let environment = ["RESH_REX_BIN": "/usr/bin/true", "RESH_REX_APP": stub.directory.path]

        try launcher.start(.ifStopped, executable: "/installed/resh", configurationPath: nil, environment: environment)
        #expect(lifecycle.isEmpty)
        try launcher.start(.requireCurrentVersion, executable: "/installed/resh", configurationPath: nil, environment: environment)
        #expect(lifecycle == ["quit", "start"])
        try launcher.start(.requireCurrentVersion, executable: "/installed/resh", configurationPath: nil, environment: environment)
        #expect(lifecycle == ["quit", "start"])
    }

    @Test(arguments: [false, true])
    @MainActor func launcherCommandsUseResidentState(_ cached: Bool) async throws {
        var created = false
        var createdPath: String?
        let stub = try CommandStub { arguments in
            if arguments.contains("client") {
                return ["clients": [["client_id": "client:test", "info": ["kind": "app", "platform": "macos"]]]]
            }
            if arguments.contains("ls") {
                var sessions = [["session_id": "a", "label": "First"]]
                if created { sessions.append(["session_id": "b", "label": "Project"]) }
                return ["sessions": sessions]
            }
            if arguments.contains("session.create") {
                let value = try #require(try JSONSerialization.jsonObject(with: Data(arguments.last!.utf8)) as? [String: Any])
                let windows = try #require(value["initial_windows"] as? [[String: Any]])
                let block = try #require((windows.first?["layout"] as? [String: Any])?["block"] as? [String: Any])
                let options = try #require(block["options"] as? [String: Any])
                #expect(value["label"] as? String == "Project")
                #expect(options["initial_input"] as? String == "true\n")
                createdPath = options["cwd"] as? String
                created = true
                return ["session_id": "b"]
            }
            if arguments.contains("session.select") { return [:] }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let folder = stub.directory.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = stub.directory.appendingPathComponent("config.toml")
        try """
        [[session]]
        name = "Project"
        path = "project"
        startup_command = "true"
        """.write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub),
            stateURL: stub.directory.appendingPathComponent("state.json"))
        let commands = LauncherCommands(service: service, configuration: try ConfigurationFile.load(config),
            sessions: cached ? ReshService.candidates(from: [RexSession(sessionID: "a", label: "First")]) : [])
        try "".write(to: config, atomically: true, encoding: .utf8)
        var last = LauncherRequest(operation: "last", client: "client:test", currentSessionID: "a")
        #expect(try await commands.run(last).isEmpty)
        let connected = try await commands.run(LauncherRequest(operation: "connect", client: "client:test", currentSessionID: "a", path: ".", cwd: folder.path))
        #expect(connected["session_id"] as? String == "b")
        #expect(connected["path"] as? String == folder.resolvingSymlinksInPath().path)
        #expect(createdPath == folder.resolvingSymlinksInPath().path)
        #expect(service.recentSessionIDs() == ["b", "a"])
        last.currentSessionID = "b"
        #expect(try await commands.run(last)["session_id"] as? String == "a")
        #expect(service.recentSessionIDs() == ["a", "b"])
        last.currentSessionID = "a"
        #expect(try await commands.run(last)["session_id"] as? String == "b")
        #expect(service.recentSessionIDs() == ["b", "a"])
        await #expect(throws: ReshError.self) {
            try await commands.run(LauncherRequest(operation: "connect", client: "client:test", path: "missing", cwd: folder.path))
        }
        #expect(service.recentSessionIDs() == ["b", "a"])
    }

    @Test(arguments: [false, true])
    @MainActor func liveUpdatesPreserveSearchAndSelection(_ floatUnread: Bool) async throws {
        let stub = try CommandStub { _ in [:] }
        let config = stub.directory.appendingPathComponent("config.toml")
        try (floatUnread ? "" : "float_unread_sessions = false").write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(), runner: stub), stateURL: nil)
        let sessions = [RexSession(sessionID: "first", label: "Session one"), RexSession(sessionID: "second", label: "Session two")]
        let model = SearchModel(service: service, tools: stub.tools, sessions: sessions, configurationURL: config,
            readTheme: { _, _ in .fixture }, readPreferences: { ["Workspace.programActivitySeen": [:]] })
        defer { model.clear() }
        model.query = "session"; model.selection = 1
        let record = RexAttentionRecord(sessionID: "second", blockID: "synthetic", state: "done", updatedAt: "2026-10-22T17:59:59Z")
        model.updateAttention([record])
        await model.attentionTask?.value
        #expect(model.attentionSessionIDs == ["second"])
        #expect(model.results.map(\.id) == (floatUnread ? ["second", "first"] : ["first", "second"]))
        #expect(model.query == "session" && model.selected?.id == "second")
        model.receive(.success(.sessions([
            RexSession(sessionID: "new", label: "Session new"), sessions[0],
            RexSession(sessionID: "second", label: "Session renamed"),
        ])))
        #expect(model.sessionCount == 3 && model.results.count == 3)
        #expect(model.selected?.id == "second" && model.selected?.title == "Session renamed")
        #expect(model.query == "session")
        model.receive(.success(.sessions([])))
        #expect(model.results.isEmpty && model.sessionCount == 0 && model.selection == 0)
        model.updateAttention([record])
        let pending = model.attentionTask
        model.clear()
        await pending?.value
        #expect(model.attentionSessionIDs.isEmpty)
        model.prepare(service: service, sessions: sessions)
        #expect(model.attentionSessionIDs.isEmpty)
    }

    @Test @MainActor func unreadSessionsFollowPinsAndCurrentSession() async throws {
        _ = NSApplication.shared
        let stub = try CommandStub { _ in [:] }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(), runner: stub), stateURL: nil)
        let sessions = ["read", "unread", "current", "pinned", "other"].map { RexSession(sessionID: $0, label: "Session " + $0) }
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: config,
            readTheme: { _, _ in .fixture }, readPreferences: { ["Workspace.programActivitySeen": [:]] }, readFocusedSession: { _ in nil })
        defer { model.clear() }
        model.prepare(service: service, sessions: sessions, currentSessionID: "current")
        let view = PanelView(model: model)
        let panel = LauncherPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        view.layoutSubtreeIfNeeded()
        let tables = view.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }
        let table = try #require(tables.first)
        model.selection = try #require(model.results.firstIndex { $0.id == "pinned" })
        model.togglePin()
        model.query = "session"
        model.selection = try #require(model.results.firstIndex { $0.id == "read" })
        model.updateAttention(["pinned", "current", "unread", "other"].map {
            RexAttentionRecord(sessionID: $0, blockID: $0, state: "blocked", updatedAt: "2026-10-31T12:00:00Z")
        })
        await model.attentionTask?.value
        #expect(model.results.map(\.id) == ["pinned", "current", "unread", "other", "read"])
        #expect(model.selected?.id == "read" && model.query == "session")
        #expect(table.selectedRow == model.selection)
        #expect(model.results.indices.map { (table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? SessionCellView)?.textField?.stringValue }
            == model.results.map { Optional($0.title) })
        model.query = "unread"
        #expect(model.results.map(\.id) == ["unread"])
        model.query = "missing"
        #expect(model.results.isEmpty)
        model.query = ""
        model.selection = try #require(model.results.firstIndex { $0.id == "read" })
        model.updateAttention([])
        #expect(model.results.map(\.id) == ["pinned", "current", "read", "unread", "other"])
        #expect(model.selected?.id == "read" && table.selectedRow == model.selection)
    }

    @Test @MainActor func agentSelectionDismissesPicker() async throws {
        let stub = try RexBridgeStub()
        let connection = RexDataConnection(tools: stub.tools, openTransport: { stub.openTransport(server: $0) })
        defer { connection.stop(); connection.waitUntilStopped() }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools,
            target: RexTarget(clientID: "client:test", server: "home"), runner: stub, apiCaller: connection), stateURL: nil)
        let model = SearchModel(service: service, tools: stub.tools, sessions: [RexSession(sessionID: "b", label: "Beta")],
            configurationURL: config, readTheme: { _, _ in .fixture })
        defer { model.clear() }
        model.updateAttention([RexAttentionRecord(sessionID: "b", blockID: "pane", state: "idle",
            updatedAt: "2026-10-31T12:00:00Z", app: "opencode", title: "Task", windowID: "tab")])
        model.changeScope(.agents)
        var dismissalRequested = false
        model.onDismiss = { _ in dismissalRequested = true }
        await model.openSelection()?.value
        #expect(dismissalRequested)
    }

    @Test(arguments: [false, true])
    @MainActor func focusChangesKeepHistoryBetweenPresentations(_ presented: Bool) async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") { return ["hosts": []] }
            if arguments.contains("kill") { return [:] }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub),
            stateURL: stub.directory.appendingPathComponent("state.json"))
        let selectedService = service.at(RexTarget(clientID: "client:test"))
        var focus = "s"
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: config,
            readTheme: { _, _ in .fixture }, readFocusedSession: { _ in focus })
        defer { model.clear() }
        model.loadInitial()
        await model.loadingTask?.value
        await model.hostsTask?.value
        model.prepare(service: selectedService, sessions: [RexSession(sessionID: "s", label: "First")],
            rexAppPID: 42, currentSessionID: focus)
        try await waitForValue(model.catalog.$recentSessionIDs) { $0 == ["s"] }
        #expect(model.results.map(\.title) == ["First"])
        model.query = "first"
        model.endPresentation()
        #expect(model.query.isEmpty && model.results.map(\.title) == ["First"])
        let sessions = [RexSession(sessionID: "s", label: "Renamed"), RexSession(sessionID: "new", label: "New")]
        model.receive(.success(.sessions(sessions)))
        #expect(model.results.map(\.title) == ["Renamed", "New"])
        #expect(selectedService.recentSessionIDs() == ["s"])
        focus = "new"
        if presented { model.prepare(service: selectedService, sessions: sessions, rexAppPID: 42, currentSessionID: focus) }
        else { model.refreshFocus() }
        try await waitForValue(model.catalog.$recentSessionIDs) { $0 == ["new", "s"] }
        #expect(model.catalog.recentSessionIDs == ["new", "s"])
        if presented {
            #expect(model.results.map(\.title) == ["New", "Renamed"])
            #expect(model.numberedRows.map { model.results[$0].id } == ["s"])
        }
        for sessionID in ["s", "new"] {
            focus = sessionID
            model.refreshFocus()
            let recent = sessionID == "s" ? ["s", "new"] : ["new", "s"]
            try await waitForValue(model.catalog.$recentSessionIDs) { $0 == recent }
            #expect(model.catalog.recentSessionIDs == recent)
        }
        #expect(!model.isLoading)
        if presented { model.selection = 0; await model.deleteSelection()?.value }
        else {
            model.receive(.success(.sessions([sessions[0]])))
        }
        #expect(model.results.map(\.id) == ["s"] && model.currentCandidateID == nil)
        focus = "s"
        model.refreshFocus()
        try await waitForValue(model.catalog.$recentSessionIDs) { $0 == ["s"] }
        #expect(model.results.map(\.id) == ["s"] && !model.isConnecting)
        if presented { #expect(model.currentCandidateID == "s" && model.numberedRows.isEmpty) }
        #expect(selectedService.recentSessionIDs() == ["s"])
    }

    @Test(arguments: [
        ("client.perform", "Remote Control disabled", "Enable Remote Control in Rex Settings → General → Client Info to switch sessions."),
        ("client.perform", "unexpected EOF", "Lost connection to Rex."),
        ("client.perform", "client did not answer (status=504 code=timeout)", "Request timed out."),
        ("session.create", "server already has its maximum of 64 sessions; destroy one before creating another",
            "Session limit reached."),
    ])
    @MainActor func sessionErrorMessages(_ method: String, _ failure: String, _ message: String) async throws {
        let stub = try RexBridgeStub()
        let connection = RexDataConnection(tools: stub.tools, openTransport: {
            stub.openTransport(server: $0, errors: [method: failure])
        })
        defer { connection.stop(); connection.waitUntilStopped() }
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test", server: "home"),
            runner: stub, apiCaller: connection), stateURL: nil)
        let model = SearchModel(service: service, tools: stub.tools, sessions: [RexSession(sessionID: "a", label: "Work")],
            configurationURL: ConfigurationFile.emptyFixture, readTheme: { _, _ in .fixture })
        defer { model.clear() }
        if method == "session.create" { model.query = "Scratch" }
        await model.openSelection()?.value
        #expect(model.error == message)
        #expect(!model.isConnecting && service.recentSessionIDs().isEmpty)
    }

    @Test(arguments: ["edit", "reopen"])
    @MainActor func failedSessionSelection(_ nextAction: String) async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("session.select") {
                throw ReshError("Remote Control disabled", userMessage: "Enable Remote Control")
            }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub),
            stateURL: nil)
        let sessions = [RexSession(sessionID: "a", label: "Work"), RexSession(sessionID: "b", label: "Home")]
        let model = SearchModel(service: service, tools: stub.tools, sessions: sessions,
            configurationURL: ConfigurationFile.emptyFixture, readTheme: { _, _ in .fixture })
        defer { model.clear() }
        model.query = "work"
        await model.openSelection()?.value
        #expect(model.error != nil && model.selected?.id == "a")
        if nextAction == "edit" {
            model.query = "home"
            #expect(model.error == nil && model.selected?.id == "b")
        } else {
            let attempt = try #require(model.openSelection())
            #expect(model.error == nil && model.query == "work")
            await attempt.value
            #expect(model.error != nil && model.selected?.id == "a")
        }
    }

    @Test @MainActor func restoredStateWaitsForCompleteCatalog() async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                return ["hosts": [["host": ["id": "build", "label": "build", "endpoints": ["https://build.example"]]]]]
            }
            return [:]
        }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let stateURL = stub.directory.appendingPathComponent("state.json")
        try Data("""
        {"version":1,"recentSessions":["closed","remote","local"],"pinnedSessions":[
            "closed","remote","remote-closed","local"
        ]}
        """.utf8).write(to: stateURL)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub),
            stateURL: stateURL)
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: config,
            readTheme: { _, _ in .fixture }, readFocusedSession: { _ in nil })
        defer { model.clear() }
        #expect(model.pinnedSessionIDs == ["closed", "remote", "remote-closed", "local"])
        model.loadInitial()
        await model.loadingTask?.value
        await model.hostsTask?.value
        let host = try #require(model.hosts.first)
        model.receive(.success(.sessions([RexSession(sessionID: "local", label: "Local")])))
        model.receive(.failure(ReshError("Connection timed out")), host: host)
        await model.catalog.refreshState().value
        #expect(model.catalog.recentSessionIDs == ["closed", "remote", "local"])
        #expect(model.pinnedSessionIDs == ["closed", "remote", "remote-closed", "local"])
        model.receive(.success(.sessions([RexSession(sessionID: "remote", label: "Remote")])), host: host)
        try await waitForValue(model.catalog.$recentSessionIDs) { $0 == ["remote", "local"] }
        #expect(model.catalog.recentSessionIDs == ["remote", "local"])
        #expect(model.pinnedSessionIDs == ["remote", "local"])
        let restarted = ReshService(client: RexClient(tools: stub.tools, target: RexTarget()), stateURL: stateURL)
        #expect(restarted.recentSessionIDs() == ["remote", "local"])
        #expect(restarted.pinnedSessionIDs() == ["remote", "local"])
    }

    @Test @MainActor func remotePinsSurviveHostReconnect() async throws {
        var available = true
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                if !available { return ["hosts": [], "warnings": ["build is unavailable"]] }
                return ["hosts": [["host": ["id": "build", "label": "build", "endpoints": ["https://build.example"]]]]]
            }
            if arguments.contains("actions") { return ["actions": []] }
            return [:]
        }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let stateURL = stub.directory.appendingPathComponent("state.json")
        let client = RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub)
        let service = ReshService(client: client, stateURL: stateURL)
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: config,
            readTheme: { _, _ in .fixture }, readFocusedSession: { _ in nil })
        defer { model.clear() }
        model.loadInitial()
        await model.hostsTask?.value
        let host = try #require(model.hosts.first)
        model.receive(.success(.sessions([RexSession(sessionID: "local", label: "Local")])))
        model.receive(.success(.sessions([RexSession(sessionID: "remote", label: "Remote")])), host: host)
        model.selection = try #require(model.results.firstIndex { $0.sessionID == "remote" })
        model.togglePin()
        #expect(model.pinnedSessionIDs == ["remote"] && model.results.first?.sessionID == "remote")
        available = false
        model.receive(.success(.hostsChanged))
        await model.hostsTask?.value
        #expect(model.hosts.isEmpty && model.results.map(\.sessionID) == ["local"])
        #expect(ReshService(client: client, stateURL: stateURL).pinnedSessionIDs() == ["remote"])
        available = true
        model.receive(.success(.hostsChanged))
        await model.hostsTask?.value
        model.receive(.success(.sessions([RexSession(sessionID: "remote", label: "Renamed")])), host: host)
        #expect(model.pinnedSessionIDs == ["remote"] && model.results.first?.title == "Renamed")
        model.receive(.success(.destroyed("remote")), host: host)
        #expect(model.pinnedSessionIDs.isEmpty)
        #expect(ReshService(client: client, stateURL: stateURL).pinnedSessionIDs().isEmpty)
    }

    @Test @MainActor func previousSessionAfterRemoteFocus() async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                return ["hosts": [["host": ["id": "host:build", "label": "build", "endpoints": ["ssh://build"]]]]]
            }
            if arguments.contains("actions") { return ["actions": []] }
            if arguments.contains("ls") {
                let id = arguments.contains("home") ? "home" : "work"
                return ["sessions": [["session_id": id, "label": id.capitalized]]]
            }
            if arguments.contains("client") {
                return ["clients": [["client_id": arguments.contains("home") ? "client:home" : "client:build",
                    "info": ["kind": "app", "platform": "macos", "label": "Laptop"]]]]
            }
            if arguments.contains("session.select") {
                #expect(arguments.contains("build") && arguments.contains("client:build"))
                return [:]
            }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let target = RexTarget(clientID: "client:home", server: "home", remoteHosts: [])
        let service = ReshService(client: RexClient(tools: stub.tools, target: target, runner: stub), stateURL: nil)
        var focus = "home"
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: ConfigurationFile.emptyFixture,
            readTheme: { _, _ in .fixture }, readFocusedSession: { _ in focus })
        defer { model.clear() }
        model.loadInitial()
        await model.hostsTask?.value
        let host = try #require(model.hosts.first)
        model.prepare(service: service, sessions: [RexSession(sessionID: "home", label: "Home")], rexAppPID: 42)
        model.endPresentation()
        model.receive(.success(.sessions([RexSession(sessionID: "work", label: "Work")])), host: host)
        focus = "work"
        model.refreshFocus()
        try await waitForValue(model.catalog.$recentSessionIDs) { $0.first == "work" }
        focus = "home"
        model.refreshFocus()
        try await waitForValue(model.catalog.$recentSessionIDs) { $0 == ["home", "work"] }

        model.prepare(service: service, sessions: [RexSession(sessionID: "home", label: "Home")], currentSessionID: focus)
        model.openPreviousSession()
        try await waitForValue(model.$isConnecting) { !$0 }
        #expect(model.error == nil && model.currentCandidateID == "home")
        model.endPresentation()

        let last = LauncherRequest(operation: "last", client: target.clientID, currentSessionID: focus, remoteHosts: [])
        let cold = LauncherCommands(service: service, configuration: .defaults)
        #expect(try await cold.run(last).isEmpty)
        #expect(service.recentSessionIDs() == ["home", "work"])
        let commands = LauncherCommands(service: service, configuration: .defaults, sessions: model.catalogSessions)
        var reconnected = last
        reconnected.remoteHosts = ["build"]
        #expect(try await commands.run(reconnected)["session_id"] as? String == "work")
    }

    @Test(arguments: ["Enter", "⌘L"])
    @MainActor func switchFromUnavailableHost(_ action: String) async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("home"), arguments.contains("ls") {
                return ["sessions": [["session_id": "local", "label": "Local"]]]
            }
            if arguments.contains("session.select") { return [:] }
            throw ReshError("Host unavailable")
        }
        let target = RexTarget(clientID: "client:home", server: "home", remoteHosts: ["build"])
        let service = ReshService(client: RexClient(tools: stub.tools, target: target, runner: stub), stateURL: nil)
        if action == "Enter" {
            let model = SearchModel(service: service, tools: stub.tools, configurationURL: ConfigurationFile.emptyFixture,
                readTheme: { _, _ in .fixture }, readFocusedSession: { _ in nil })
            defer { model.clear() }
            model.prepare(service: service, sessions: [RexSession(sessionID: "local", label: "Local")], currentSessionID: "remote")
            await model.openSelection()?.value
        } else {
            await service.recordVisit(sessionID: "local", observedAt: .now, initial: true)
            let commands = LauncherCommands(service: service, configuration: .defaults)
            let request = LauncherRequest(operation: "last", client: target.clientID, currentSessionID: "remote", remoteHosts: target.remoteHosts)
            #expect(try await commands.run(request)["session_id"] as? String == "local")
        }
        #expect(service.recentSessionIDs() == ["local", "remote"])
    }

    @Test @MainActor func pickerFollowsTheCallingAppsConnections() async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                return ["hosts": ["build", "alias"].map { ["host": ["label": $0, "endpoints": ["ssh://build"]]] }]
            }
            return ["actions": []]
        }
        let target = RexTarget(clientID: "client:local", remoteHosts: ["alias"])
        let service = ReshService(client: RexClient(tools: stub.tools, target: target, runner: stub), stateURL: nil)
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: ConfigurationFile.emptyFixture,
            readTheme: { _, _ in .fixture }, readFocusedSession: { _ in nil })
        defer { model.clear() }
        model.loadInitial()
        await model.hostsTask?.value
        let host = try #require(model.hosts.first)
        let local = [RexSession(sessionID: "local", label: "Local")]
        model.receive(.success(.sessions(local)))
        model.receive(.success(.sessions([RexSession(sessionID: "work", label: "Work")])), host: host)
        try await waitForValue(model.$isRemoteLoading) { !$0 }
        model.configure(target: RexTarget(clientID: target.clientID, remoteHosts: []))
        #expect(model.results.map(\.sessionID) == ["local"])
        model.endPresentation()

        let loading = Publishers.Merge3(model.$isLoading, model.$isRemoteLoading, model.$isConnecting).sink { #expect(!$0) }
        defer { loading.cancel() }
        model.configure(target: target)
        model.prepare(service: service, sessions: local, currentSessionID: "local")
        #expect(model.results.map(\.sessionID) == ["local", "work"])
        #expect(model.selected?.sessionID == "work")
        model.togglePin()
        model.receive(.success(.clients([])), host: host)
        #expect(model.results.map(\.sessionID) == ["local"])
        #expect(model.pinnedSessionIDs == ["work"])
        model.endPresentation()
        model.configure(target: target)
        model.prepare(service: service, sessions: local, currentSessionID: "local")
        #expect(model.results.map(\.sessionID) == ["work", "local"])
    }

    @Test @MainActor func hostUpdatesPreserveSelection() async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                return ["hosts": [["host": ["id": "host:build", "label": "build", "endpoints": ["https://build.example"]]]]]
            }
            if arguments.contains("actions") { return ["actions": []] }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(), runner: stub), stateURL: nil)
        let local = RexSession(sessionID: "local", label: "api")
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let model = SearchModel(service: service, tools: stub.tools, sessions: [local],
            recentSessionIDs: ["local", "remote"], configurationURL: config,
            readTheme: { _, _ in .fixture }, readPreferences: { ["Workspace.programActivitySeen": [:]] })
        defer { model.clear() }
        model.loadInitial()
        await model.loadingTask?.value
        await model.hostsTask?.value
        let host = try #require(model.hosts.first)
        model.receive(.success(.sessions([RexSession(sessionID: "remote", label: "api")])), host: host)
        #expect(model.results.count == 2 && model.showsHosts)
        #expect(model.results.map(\.id) == ["local", "host:build/remote"])
        model.query = "api"
        model.selection = try #require(model.results.firstIndex { $0.host == host })
        let selectedID = model.selected?.id
        model.receive(.success(.sessions([RexSession(sessionID: "another", label: "api"), local])))
        #expect(model.selected?.id == selectedID && model.query == "api")
        model.receive(.success(.records([RexAttentionRecord(sessionID: "remote", blockID: "b", state: "done",
            updatedAt: "2026-10-23T12:00:00Z", app: "codex")])), host: host)
        await model.attentionTask?.value
        #expect(model.attentionSessionIDs == [Candidate.identity("remote", host: host)])
        #expect(model.attentionAgentIDs == [RexAgent.identity(sessionID: "remote", blockID: "b", host: host)])
        #expect(model.results.map(\.id) == ["host:build/remote", "local", "another"])
        #expect(model.selected?.id == selectedID && model.query == "api")
        model.receive(.success(.sessions([RexSession(sessionID: "new", label: "api")])), host: host)
        #expect(model.sessionCount == 3)
        try await waitForValue(model.$visibleSources) { $0.map(\.id) == [.sessions] }
        #expect(model.visibleSources.map(\.id) == [.sessions])
    }

    @Test(arguments: [SearchScope.sessions, .agents], [false, true])
    @MainActor func pickerRowMetadata(scope: SearchScope, multipleHosts: Bool) async throws {
        _ = NSApplication.shared
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                return ["hosts": multipleHosts
                    ? [["host": ["id": "host:build", "label": "build", "endpoints": ["https://build.example"]]]]
                    : []]
            }
            if arguments.contains("actions") { return ["actions": []] }
            throw ReshError("Unexpected command: \(arguments)")
        }
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(), runner: stub), stateURL: nil)
        let sessions = [RexSession(sessionID: "work", label: "Work"), RexSession(sessionID: "notes", label: "Notes")]
        let model = SearchModel(service: service, tools: stub.tools, sessions: sessions,
            configurationURL: ConfigurationFile.emptyFixture, readTheme: { _, _ in .fixture }, readPreferences: { [:] })
        defer { model.clear() }
        let view = PanelView(model: model)
        model.loadInitial()
        await model.hostsTask?.value
        model.updateAttention(sessions.map {
            RexAttentionRecord(sessionID: $0.sessionID, blockID: "pane", state: "idle",
                updatedAt: "2026-10-31T12:00:00Z", app: "opencode", title: "Task")
        })
        model.changeScope(scope)
        view.layoutSubtreeIfNeeded()
        let tables = view.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }
        let table = try #require(tables.first)
        #expect(model.results.count == 2)
        for selection in model.results.indices {
            model.selection = selection
            for row in model.results.indices {
                let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SessionCellView)
                let showsMetadata = row == selection && (multipleHosts || scope == .agents)
                #expect(cell.metadataLabel.isHidden == !showsMetadata)
                if showsMetadata {
                    let host = multipleHosts ? "This Mac" : ""
                    let session = model.results[row].agent?.sessionTitle
                    let metadata = session.map { $0 + (multipleHosts ? " | " + host : "") } ?? host
                    #expect(cell.metadataLabel.stringValue == metadata)
                }
                #expect(cell.accessibilityLabel()?.contains(", This Mac") == (multipleHosts && row == selection))
            }
        }
    }

    @Test(arguments: ["none", "local", "remote", "projects", "custom", "agents", "remote agents"])
    @MainActor func sourceAvailability(_ scenario: String) async throws {
        var enabled = scenario == "remote"
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") {
                return ["hosts": ["first", "second"].map { ["host": ["id": $0, "label": $0, "endpoints": ["https://" + $0]]] }]
            }
            if arguments.contains("actions") {
                let index = try #require(arguments.firstIndex(of: "--server"))
                return ["actions": arguments[index + 1] == "first" ? [] : [
                    ["name": "resh_info", "kind": "lua"], ["name": "resh_query", "kind": "lua"],
                ]]
            }
            if arguments.contains("resh_info") { return ["version": 1, "functions": enabled ? ["resolve", "zoxide"] : []] }
            return [:]
        }
        let config = stub.directory.appendingPathComponent("config.toml")
        let text = scenario == "projects" ? "[[session]]\nname = 'Project'\npath = '.'\n"
            : scenario == "custom" ? "source_order = ['Find']\ninitial_source = 'Find'\n" : ""
        try text.write(to: config, atomically: true, encoding: .utf8)
        let tools = Tools(rex: stub.tools.rex, zoxide: nil, fd: scenario == "local" ? "/usr/bin/true" : nil, rexApp: stub.tools.rexApp)
        let model = SearchModel(service: ReshService(client: RexClient(tools: tools, target: RexTarget(), runner: stub), stateURL: nil),
            tools: tools, configurationURL: config, readTheme: { _, _ in .fixture })
        defer { model.clear() }
        let expected: [SearchScope]
        switch scenario {
        case "local": expected = [.sessions, .find]
        case "remote": expected = [.sessions, .directories]
        case "projects": expected = [.sessions, .configs]
        case "agents", "remote agents": expected = [.sessions, .agents]
        case "custom": expected = [.find]
        default: expected = [.sessions]
        }
        model.loadInitial()
        await model.loadingTask?.value
        await model.hostsTask?.value
        if scenario == "agents" || scenario == "remote agents" {
            #expect(!model.visibleSources.contains { $0.id == .agents })
            let firstHost = try #require(model.hosts.first)
            let host = scenario == "remote agents" ? firstHost : nil
            model.receive(.success(.sessions([RexSession(sessionID: "work", label: "Work")])), host: host)
            model.receive(.success(.records([RexAttentionRecord(sessionID: "work", blockID: "pane", state: "idle",
                updatedAt: "2026-10-31T12:00:00Z", app: "new-agent")])), host: host)
        }
        try await waitForValue(model.$visibleSources) { $0.map(\.id) == expected }
        if scenario != "remote agents" {
            for host in model.hosts { model.receive(.success(.sessions([])), host: host) }
        }
        for source in Array(expected.dropFirst()) + [expected[0]] {
            model.cycleSource(1)
            #expect(model.scope == source)
            await model.loadingTask?.value
        }
        for source in Array(expected.dropFirst().reversed()) + [expected[0]] {
            model.cycleSource(-1)
            #expect(model.scope == source)
            await model.loadingTask?.value
        }
        if scenario == "remote" {
            model.changeScope(.directories)
            await model.loadingTask?.value
            try await waitForValue(model.$isRemoteLoading) { !$0 }
            #expect(model.results.isEmpty && model.visibleSources.map(\.id) == expected)
            enabled = false
            let host = try #require(model.hosts.first { $0.label == "second" })
            model.receive(.success(.capabilitiesChanged), host: host)
            try await waitForValue(model.$visibleSources) { $0.map(\.id) == [.sessions] }
            #expect(model.scope == .sessions)
            model.changeScope(.directories)
            model.cycleSource(1)
            #expect(model.scope == .sessions)
        }
        if scenario == "agents" || scenario == "remote agents" {
            model.changeScope(.agents)
            model.query = "missing"
            #expect(model.results.isEmpty && model.visibleSources.map(\.id) == expected)
            let firstHost = try #require(model.hosts.first)
            let host = scenario == "remote agents" ? firstHost : nil
            model.receive(.success(.records([])), host: host)
            #expect(model.scope == .sessions && !model.visibleSources.contains { $0.id == .agents })
        }
    }

    @Test(arguments: ["Agents", "Recent", "Find", "Projects", "Folders", "All"])
    @MainActor func initialSourcesStayVisible(_ name: String) async throws {
        let stub = try CommandStub { arguments in
            if arguments.contains("hosts") { return ["hosts": []] }
            return [:]
        }
        let config = stub.directory.appendingPathComponent("config.toml")
        try """
        initial_source = "\(name)"
        [[sources]]
        name = "Folders"
        type = "paths"
        [[sources]]
        name = "All"
        type = "union"
        sources = ["Folders"]
        """.write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(), runner: stub), stateURL: nil)
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: config,
            readTheme: { _, _ in .fixture })
        defer { model.clear() }
        let initial = SearchScope(rawValue: name)
        let sources: [SearchScope] = [.sessions, initial]
        try #require(model.isConfigurationReady)
        #expect(model.scope == initial)
        #expect(model.visibleSources.contains { $0.id == initial })
        model.startBackground()
        await model.loadingTask?.value
        await model.hostsTask?.value
        let sessions = [RexSession(sessionID: "work", label: "Work")]
        model.prepare(service: service, sessions: sessions)
        await model.loadingTask?.value
        #expect(model.scope == initial && model.results.isEmpty)
        #expect(model.visibleSources.map(\.id) == sources)
        model.changeScope(.sessions)
        #expect(model.results.map(\.title) == ["Work"])
        model.changeScope(initial)
        await model.loadingTask?.value
        #expect(model.scope == initial && model.results.isEmpty)
        if name == "Agents" {
            model.receive(.success(.records([])))
            #expect(model.scope == initial && model.emptyMessage == "No agents")
            model.receive(.success(.records([RexAttentionRecord(sessionID: "work", blockID: "pane", state: "working",
                updatedAt: "2026-10-31T12:00:00Z", app: "opencode", title: "Task")])))
            #expect(model.scope == initial && model.results.map(\.blockID) == ["pane"])
            model.receive(.success(.records([])))
            #expect(model.scope == initial && model.results.isEmpty && model.emptyMessage == "No agents")
            #expect(model.visibleSources.map(\.id) == sources)
        }
        model.endPresentation()
        model.prepare(service: service, sessions: sessions)
        await model.loadingTask?.value
        #expect(model.scope == initial && model.visibleSources.map(\.id) == sources)
    }

    @Test @MainActor func agentsFollowSessionHistoryAndPaneOrder() async throws {
        let stub = try CommandStub { _ in [:] }
        let config = stub.directory.appendingPathComponent("config.toml")
        try "".write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(clientID: "client:test"), runner: stub), stateURL: nil)
        let sessions = [RexSession(sessionID: "a", label: "Alpha"), RexSession(sessionID: "b", label: "Beta")]
        let model = SearchModel(service: service, tools: stub.tools, configurationURL: config,
            readTheme: { _, _ in .fixture })
        defer { model.clear() }
        model.prepare(service: service, sessions: sessions, recentSessionIDs: ["b", "a"], currentSessionID: "a")
        func report(_ session: String, _ block: String, _ window: Int, _ pane: Int, app: String = "opencode",
                    title: String = "Task", id: String? = nil, state: String = "working") -> RexAttentionRecord {
            RexAttentionRecord(sessionID: session, blockID: block, recordID: id, state: state, updatedAt: "2026-10-31T12:00:00Z",
                app: app, title: title, terminalTitle: (app == "opencode" ? "OC" : app) + " | Current task",
                windowID: "w\(window)", windowIndex: window, paneIndex: pane)
        }
        var records = [report("a", "first", 1, 1), report("b", "tenth", 10, 1), report("b", "right", 2, 2),
            report("b", "left", 2, 1, state: "idle"), report("b", "left", 2, 1, title: "Background task", id: "worker"),
            report("a", "other", 1, 2, app: "new-agent")]
        model.updateAttention(records)
        model.changeScope(.agents)
        #expect(model.results.map(\.blockID) == ["left", "right", "tenth", "first", "other"])
        #expect(model.results.first?.title == "Beta / OC | Current task")
        #expect(model.results.last?.title == "Alpha / new-agent | Current task")
        #expect(model.workingAgentIDs.count == 5)
        model.query = "task"
        model.selection = 1
        let selected = model.selected?.id
        records[2] = report("b", "right", 2, 2, title: "Renamed task", state: "idle")
        model.updateAttention(records)
        #expect(model.selected?.id == selected && model.query == "task")
        #expect(!model.workingAgentIDs.contains(try #require(selected)))
        #expect(model.results.map(\.blockID) == ["left", "right", "tenth", "first", "other"])
        model.prepare(service: service, sessions: sessions, recentSessionIDs: ["a", "b"])
        model.changeScope(.agents)
        #expect(model.results.map(\.blockID) == ["first", "other", "left", "right", "tenth"])
    }

    @Test @MainActor func agentSearchRelevance() throws {
        let stub = try CommandStub { _ in [:] }
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(), runner: stub), stateURL: nil)
        let model = SearchModel(service: service, tools: stub.tools,
            sessions: [RexSession(sessionID: "work", label: "Work")], configurationURL: ConfigurationFile.emptyFixture,
            readTheme: { _, _ in .fixture }, readPreferences: { [:] })
        defer { model.clear() }
        let titles = ["Pipeline analysis", "Plan parser", "Plan docs", "Release notes"]
        model.updateAttention(titles.enumerated().map { index, title in
            RexAttentionRecord(sessionID: "work", blockID: "pane\(index)", state: "working",
                updatedAt: "2026-10-31T12:00:00Z", app: "opencode", title: title, paneIndex: index)
        })
        model.changeScope(.agents)
        #expect(model.results.map(\.agent?.title) == titles)
        model.query = "plan"
        #expect(model.results.map(\.agent?.title) == ["Plan parser", "Plan docs", "Pipeline analysis"])
        #expect(model.selected?.agent?.title == "Plan parser")
        model.query = ""
        #expect(model.results.map(\.agent?.title) == titles)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor func agentUnreadIndicatorsFollowPaneReceipts(seen: Bool, floatUnread: Bool) async throws {
        let stub = try CommandStub { _ in [:] }
        let config = stub.directory.appendingPathComponent("config.toml")
        try ("initial_source = 'Agents'\n" + (floatUnread ? "float_unread_sessions = false" : "float_unread_agents = false"))
            .write(to: config, atomically: true, encoding: .utf8)
        let service = ReshService(client: RexClient(tools: stub.tools, target: RexTarget(), runner: stub), stateURL: nil)
        let time = "2026-10-31T12:00:00Z"
        let date = try Date.ISO8601FormatStyle().parse(time)
        let model = SearchModel(service: service, tools: stub.tools,
            sessions: [RexSession(sessionID: "work", label: "Work")], configurationURL: config,
            readTheme: { _, _ in .fixture }, readPreferences: {
                var receipts: [[String: Any]] = [["block": "read", "record": "", "date": date]]
                if seen {
                    receipts += [["block": "unread", "record": "", "date": date],
                                 ["block": "unread", "record": "worker", "date": date]]
                }
                return ["Workspace.programActivitySeen": ["receipts": receipts,
                    "alerted": [["block": "unread", "record": "", "date": date]]]]
            })
        defer { model.clear() }
        func report(_ block: String, state: String, id: String? = nil) -> RexAttentionRecord {
            RexAttentionRecord(sessionID: "work", blockID: block, recordID: id, state: state, updatedAt: time, app: "opencode")
        }
        model.updateAttention([report("read", state: "done"), report("unread", state: "idle"),
            report("unread", state: "blocked", id: "worker"), report("working", state: "working"), report("idle", state: "idle")])
        let selectedID = model.selected?.id
        await model.attentionTask?.value
        let unread = RexAgent.identity(sessionID: "work", blockID: "unread")
        #expect(model.attentionSessionIDs == (seen ? [] : ["work"]))
        #expect(model.attentionAgentIDs == (seen ? [] : [unread]))
        #expect(model.results.map(\.blockID) == (floatUnread && !seen ? ["unread", "idle", "read", "working"] : ["idle", "read", "unread", "working"]))
        #expect(model.selected?.id == selectedID)
    }
}
