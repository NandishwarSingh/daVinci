import Foundation

/// App-runner checks for P12.4. They use the same pure origin rules the
/// coordinator uses and a fake workspace, so no window or network is needed.
@MainActor
public enum OpenHereChecks {
    public static func run(_ check: (String, Bool) -> Void) {
        originChecks(check)
        routingChecks(check)
        allLinksChecks(check)
        failureChecks(check)
    }

    private static func originChecks(_ check: (String, Bool) -> Void) {
        func origin(_ text: String) -> BrowserOrigin? {
            guard let url = URL(string: text) else { return nil }
            return BrowserOrigin(url: url)
        }

        check("open here origin: localhost is loopback", origin("http://localhost:3000")?.isLoopback == true)
        check("open here origin: localhost default port is 80", origin("http://localhost")?.port == 80)
        check("open here origin: https default port is 443", origin("https://localhost")?.port == 443)
        check("open here origin: 127.0.0.1 is loopback", origin("http://127.0.0.1:8080")?.isLoopback == true)
        check("open here origin: whole 127/8 is loopback", origin("http://127.9.8.7")?.isLoopback == true)
        check("open here origin: short 127 form is loopback", origin("http://127.1:3000")?.isLoopback == true)
        check(
            "open here origin: short 127 form equals the full address",
            origin("http://127.1:3000") == origin("http://127.0.0.1:3000")
        )
        check("open here origin: bare 127 is not loopback", origin("http://127")?.isLoopback == false)
        check(
            "open here origin: leading zeros compare equal",
            origin("http://127.000.000.001:3000") == origin("http://127.0.0.1:3000")
        )
        check("open here origin: 128.0.0.1 is not loopback", origin("http://128.0.0.1")?.isLoopback == false)
        check("open here origin: IPv6 loopback is loopback", origin("http://[::1]:3000")?.isLoopback == true)
        check(
            "open here origin: expanded IPv6 loopback is loopback",
            origin("http://[0:0:0:0:0:0:0:1]:3000")?.isLoopback == true
        )
        check(
            "open here origin: IPv4-mapped loopback is loopback",
            origin("http://[::ffff:127.0.0.1]")?.isLoopback == true
        )
        check(
            "open here origin: localhost lookalike is not loopback",
            origin("http://localhost.example.com")?.isLoopback == false
        )
        check(
            "open here origin: numeric lookalike is not loopback",
            origin("http://127.0.0.1.example.com")?.isLoopback == false
        )
        check("open here origin: trailing dot is localhost", origin("http://localhost.:3000")?.isLoopback == true)
        check("open here origin: non-web schemes have no origin", origin("ftp://localhost") == nil)
        check("open here origin: file has no origin", origin("file:///tmp/index.html") == nil)

        let defaultPort = origin("http://LOCALHOST")
        let explicitPort = origin("http://localhost:80")
        check("open here origin: case and default port compare equal", defaultPort == explicitPort)
        check(
            "open here origin: trailing dot compares equal",
            origin("http://LOCALHOST.:80") == origin("http://localhost")
        )
        check(
            "open here origin: scheme changes the origin",
            origin("http://localhost:3000") != origin("https://localhost:3000")
        )
        check(
            "open here origin: port changes the origin",
            origin("http://localhost:3000") != origin("http://localhost:3001")
        )
        check(
            "open here origin: expanded IPv6 equals compressed loopback",
            origin("http://[0:0:0:0:0:0:0:1]") == origin("http://[::1]")
        )
    }

    private static func routingChecks(_ check: (String, Bool) -> Void) {
        let terminal = UUID()
        let newPane = UUID()
        let host = FakeOpenHereHost(nextPane: newPane)
        let coordinator = OpenHereCoordinator(host: host)

        let opened = coordinator.open(URL(string: "http://localhost:3000/app")!, from: terminal)
        check(
            "open here: loopback opens beside the terminal",
            opened == .openedBeside(terminal: terminal, pane: newPane)
        )
        check("open here: loopback did not go to the system", host.external.isEmpty)
        check("open here: host receives the terminal context", host.created.first?.terminal == terminal)
        check(
            "open here: host receives the URL",
            host.created.first?.url.absoluteString == "http://localhost:3000/app"
        )
        check("open here: a new pane was added", host.panes.count == 1)

        let appended = coordinator.open(URL(string: "http://localhost:3000/other")!, from: terminal)
        check("open here: same origin reuses the pane", appended == .reused(pane: newPane))
        check("open here: reuse focuses the pane", host.focused == [newPane])
        check("open here: reuse creates nothing", host.created.count == 1)

        let otherPort = coordinator.open(URL(string: "http://localhost:3001")!, from: terminal)
        check(
            "open here: a different port opens beside",
            otherPort != .reused(pane: newPane) && host.created.count == 2
        )
        let otherScheme = coordinator.open(URL(string: "https://localhost:3000")!, from: terminal)
        check(
            "open here: a different scheme opens beside",
            otherScheme != .reused(pane: newPane) && host.created.count == 3
        )

        let defaultPortPane = UUID()
        let defaultHost = FakeOpenHereHost(nextPane: defaultPortPane)
        defaultHost.panes = [OpenHerePane(id: defaultPortPane, url: URL(string: "http://LOCALHOST:80/"))]
        let defaultCoordinator = OpenHereCoordinator(host: defaultHost)
        let defaultReuse = defaultCoordinator.open(URL(string: "http://localhost/")!, from: terminal)
        check("open here: default port and case reuse", defaultReuse == .reused(pane: defaultPortPane))
        check("open here: default port reuse creates nothing", defaultHost.created.isEmpty)

        let blank = UUID()
        let blankHost = FakeOpenHereHost(nextPane: blank)
        blankHost.panes = [OpenHerePane(id: blank, url: nil)]
        let blankCoordinator = OpenHereCoordinator(host: blankHost)
        let blankResult = blankCoordinator.open(URL(string: "http://localhost:3000")!, from: nil)
        check("open here: a pane with no page never matches", blankResult == .openedBeside(terminal: nil, pane: blank))
        check("open here: no terminal still opens beside", blankHost.created.first?.terminal == nil)

        let external = FakeOpenHereHost(nextPane: UUID())
        let externalCoordinator = OpenHereCoordinator(host: external)
        let remote = externalCoordinator.open(URL(string: "https://example.com/docs")!, from: terminal)
        check(
            "open here: a remote link uses the default browser",
            remote == .openedExternal(URL(string: "https://example.com/docs")!)
        )
        check("open here: a remote link creates no pane", external.created.isEmpty)
        check("open here: mail goes to the default application", externalCoordinator.open(
            URL(string: "mailto:team@example.com")!,
            from: terminal
        ) == .openedExternal(URL(string: "mailto:team@example.com")!))
        let file = URL(fileURLWithPath: "/tmp/notes.md")
        check(
            "open here: a file uses its default application",
            externalCoordinator.open(.file(file), from: terminal) == .openedExternal(file)
        )

        let lookalike = UUID()
        let lookalikeHost = FakeOpenHereHost(nextPane: lookalike)
        lookalikeHost.panes = [OpenHerePane(id: lookalike, url: URL(string: "http://localhost.example.com:3000"))]
        let lookalikeCoordinator = OpenHereCoordinator(host: lookalikeHost)
        let lookalikeResult = lookalikeCoordinator.open(URL(string: "http://localhost:3000")!, from: terminal)
        check(
            "open here: a lookalike host is not reused",
            lookalikeResult == .openedBeside(terminal: terminal, pane: lookalike)
        )
        check("open here: a lookalike host creates a pane", lookalikeHost.created.count == 1)
    }

    private static func allLinksChecks(_ check: (String, Bool) -> Void) {
        let terminal = UUID()
        let firstPane = UUID()
        let docsURL = URL(string: "https://example.com/docs")!
        let otherPathURL = URL(string: "https://example.com/guide")!
        let otherOriginURL = URL(string: "https://other.example.com/")!

        let host = FakeOpenHereHost(nextPane: firstPane)
        let coordinator = OpenHereCoordinator(host: host, policy: .all)

        let opened = coordinator.open(docsURL, from: terminal)
        check(
            "open here all: remote web link opens beside the terminal",
            opened == .openedBeside(terminal: terminal, pane: firstPane)
        )
        check("open here all: remote web link stays out of the system browser", host.external.isEmpty)

        let reused = coordinator.open(otherPathURL, from: terminal)
        check("open here all: same remote origin reuses the pane", reused == .reused(pane: firstPane))
        check("open here all: reuse creates no second pane", host.created.count == 1)

        let secondPane = UUID()
        host.nextPane = secondPane
        let other = coordinator.open(otherOriginURL, from: terminal)
        check(
            "open here all: a different remote origin opens beside",
            other == .openedBeside(terminal: terminal, pane: secondPane)
        )

        let mail = URL(string: "mailto:team@example.com")!
        check(
            "open here all: mail still goes to the default application",
            coordinator.open(mail, from: terminal) == .openedExternal(mail)
        )
        let ftp = URL(string: "ftp://example.com/archive")!
        check(
            "open here all: non-web scheme still goes to the default application",
            coordinator.open(ftp, from: terminal) == .openedExternal(ftp)
        )
        let file = URL(fileURLWithPath: "/tmp/notes.md")
        check(
            "open here all: a file still uses its default application",
            coordinator.open(.file(file), from: terminal) == .openedExternal(file)
        )

        let livePane = UUID()
        let liveHost = FakeOpenHereHost(nextPane: livePane)
        let liveCoordinator = OpenHereCoordinator(host: liveHost)
        check(
            "open here all: default policy keeps remote links external",
            liveCoordinator.open(docsURL, from: terminal) == .openedExternal(docsURL)
        )
        liveCoordinator.policy = .all
        let afterToggle = liveCoordinator.open(docsURL, from: terminal)
        check(
            "open here all: switching policy to all takes effect live",
            afterToggle == .openedBeside(terminal: terminal, pane: livePane)
        )

        let refusing = FakeOpenHereHost(nextPane: nil)
        check(
            "open here all: a refused remote pane falls back to the default browser",
            OpenHereCoordinator(host: refusing, policy: .all).open(docsURL, from: terminal)
                == .openedExternal(docsURL)
        )
        let nothing = FakeOpenHereHost(nextPane: nil)
        nothing.refuseExternal = true
        check(
            "open here all: two refusals are a rejection",
            OpenHereCoordinator(host: nothing, policy: .all).open(docsURL, from: terminal) == .rejected
        )
    }

    private static func failureChecks(_ check: (String, Bool) -> Void) {
        let terminal = UUID()
        let url = URL(string: "http://127.0.0.1:3000")!

        let refusing = FakeOpenHereHost(nextPane: nil)
        refusing.refuseExternal = false
        let refusedPane = OpenHereCoordinator(host: refusing).open(url, from: terminal)
        check(
            "open here: a refused pane falls back to the default browser",
            refusedPane == .openedExternal(url)
        )
        check("open here: the fallback really opens externally", refusing.external == [url])

        let nothing = FakeOpenHereHost(nextPane: nil)
        nothing.refuseExternal = true
        let rejected = OpenHereCoordinator(host: nothing).open(url, from: terminal)
        check("open here: two refusals are a rejection", rejected == .rejected)
    }
}

@MainActor
private final class FakeOpenHereHost: OpenHereHost {
    var panes: [OpenHerePane] = []
    var created: [(terminal: UUID?, url: URL)] = []
    var focused: [UUID] = []
    var external: [URL] = []
    var nextPane: UUID?
    var refuseExternal = false

    init(nextPane: UUID?) {
        self.nextPane = nextPane
    }

    func openHereBrowserPanes() -> [OpenHerePane] {
        panes
    }

    func openBrowserPane(beside terminal: UUID?, url: URL) -> UUID? {
        guard let id = nextPane else { return nil }
        created.append((terminal, url))
        panes.append(OpenHerePane(id: id, url: url))
        return id
    }

    func focusPane(_ pane: UUID) {
        focused.append(pane)
    }

    func openExternal(_ url: URL) -> Bool {
        external.append(url)
        return !refuseExternal
    }
}
