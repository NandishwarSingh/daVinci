import Foundation

/// One browser pane the workspace already has open. The workspace supplies
/// this snapshot to the coordinator; the coordinator never owns a pane.
public struct OpenHerePane: Equatable, Sendable {
    public let id: UUID
    public let url: URL?

    public init(id: UUID, url: URL?) {
        self.id = id
        self.url = url
    }
}

/// A link the app can route.
///
/// A file belongs to the default application for its type, while a URL is
/// either a loopback page that stays beside the terminal or an external page.
public enum OpenHereTarget: Equatable, Sendable {
    case url(URL)
    case file(URL)

    public var url: URL {
        switch self {
        case .url(let url): return url
        case .file(let url): return url
        }
    }

    public var isWebURL: Bool {
        if case .url = self { return true }
        return false
    }
}

/// What the coordinator did with a target.
public enum OpenHereOutcome: Equatable, Sendable {
    /// An existing browser pane already showed this origin.
    case reused(pane: UUID)
    /// A new browser pane was placed beside `terminal` (or in the active tab
    /// when the terminal is unknown).
    case openedBeside(terminal: UUID?, pane: UUID)
    /// The default browser or the file's default application took it.
    case openedExternal(URL)
    /// Nothing accepted the target.
    case rejected
}

/// The workspace seam for "Open here".
///
/// The workspace owns panes and their placement; the coordinator only decides
/// whether a target belongs in a pane and asks the host to place or focus it.
/// All three mutating calls happen before the result is returned, so the
/// outcome always describes work that really happened.
@MainActor
public protocol OpenHereHost: AnyObject {
    /// Browser panes in the workspace, with their current live or requested
    /// URL. A pane with no page yet has a nil URL and never matches an origin.
    func openHereBrowserPanes() -> [OpenHerePane]

    /// Split `terminal` and load `url` in a new browser pane. A nil terminal
    /// means the active tab. Returns the new pane or nil when the workspace
    /// refused, for example because its pane limit was reached.
    func openBrowserPane(beside terminal: UUID?, url: URL) -> UUID?

    /// Select the pane and its tab. Called only for a reuse hit.
    func focusPane(_ pane: UUID)

    /// Hand a URL to the system default browser or file application.
    @discardableResult
    func openExternal(_ url: URL) -> Bool
}

/// Which web URLs `OpenHereCoordinator` keeps inside a browser pane.
public enum OpenHereLinkPolicy: String, CaseIterable, Sendable {
    /// Only loopback origins (`localhost`, `127.0.0.0/8`, `[::1]`) stay in the app.
    case loopback
    /// Any valid `http` or `https` URL opens in a browser pane.
    case all
}

/// Routes a Command-click or `davinci open` request.
///
/// With the default `loopback` policy, only loopback web URLs stay in the app;
/// with `all`, every valid `http` or `https` URL does. In either case the
/// coordinator reuses a browser pane already on the same origin, otherwise asks
/// the host to open one beside the terminal. Files and non-web schemes always go
/// to the operating system. When the workspace cannot place a web page, the
/// default browser is the fallback, so one click never silently does nothing.
@MainActor
public final class OpenHereCoordinator {
    public let host: any OpenHereHost
    public var policy: OpenHereLinkPolicy

    public init(host: any OpenHereHost, policy: OpenHereLinkPolicy = .loopback) {
        self.host = host
        self.policy = policy
    }

    @discardableResult
    public func open(_ url: URL, from terminal: UUID?) -> OpenHereOutcome {
        open(.url(url), from: terminal)
    }

    @discardableResult
    public func open(_ target: OpenHereTarget, from terminal: UUID?) -> OpenHereOutcome {
        guard target.isWebURL,
              let origin = BrowserOrigin(url: target.url),
              policy == .all || origin.isLoopback
        else {
            return external(target.url)
        }

        if let existing = host.openHereBrowserPanes().first(where: { pane in
            guard let url = pane.url, let paneOrigin = BrowserOrigin(url: url) else { return false }
            return paneOrigin == origin
        }) {
            host.focusPane(existing.id)
            return .reused(pane: existing.id)
        }

        if let pane = host.openBrowserPane(beside: terminal, url: target.url) {
            return .openedBeside(terminal: terminal, pane: pane)
        }
        return external(target.url)
    }

    private func external(_ url: URL) -> OpenHereOutcome {
        host.openExternal(url) ? .openedExternal(url) : .rejected
    }
}
