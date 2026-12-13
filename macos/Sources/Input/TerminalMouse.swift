import AppKit

/// Mouse actions in the daemon's `MOUSE` wire order.
public enum TerminalMouseAction: UInt8, Equatable, Sendable {
    case press = 0
    case release = 1
    case motion = 2
}

/// Mouse buttons in the daemon's `MOUSE` wire order. `.none` is motion with
/// no button held.
public enum TerminalMouseButton: UInt8, CaseIterable, Equatable, Sendable {
    case none = 0
    case left = 1
    case right = 2
    case middle = 3
    case four = 4
    case five = 5
    case six = 6
    case seven = 7
    case eight = 8
    case nine = 9
    case ten = 10
    case eleven = 11
}

/// One mouse event in the shape of the daemon's `MOUSE` payload. Coordinates
/// are surface-space pixels with a top-left origin, exactly what the engine's
/// mouse encoder expects. The app never chooses an escape sequence; the daemon
/// reads its authoritative tracking mode and output format.
public struct TerminalMouseEvent: Equatable, Sendable {
    public var action: TerminalMouseAction
    public var button: TerminalMouseButton
    public var mods: TerminalModifiers
    public var x: Float
    public var y: Float

    public init(
        action: TerminalMouseAction,
        button: TerminalMouseButton,
        mods: TerminalModifiers = [],
        x: Float,
        y: Float
    ) {
        self.action = action
        self.button = button
        self.mods = mods
        self.x = x
        self.y = y
    }
}

/// Authoritative mouse tracking mode. The daemon owns the real value; the view
/// uses its copy only to decide between program reporting and local selection
/// or scrollback. Encoding for every mode still happens in the daemon.
public enum TerminalMouseTracking: String, CaseIterable, Equatable, Sendable {
    /// Mouse reporting off. Selection and scrollback are local.
    case none
    /// X10 mode (9): press only.
    case x10
    /// Normal mode (1000): press and release.
    case normal
    /// Button-event mode (1002): press, release and drag.
    case button
    /// Any-event mode (1003): press, release, drag and bare motion.
    case any

    /// Whether the program receives button presses at all.
    public var reportsButtons: Bool { self != .none }

    /// Whether the program receives button releases. X10 reports presses
    /// only, so a release must stay local.
    public var reportsRelease: Bool {
        switch self {
        case .normal, .button, .any: true
        case .none, .x10: false
        }
    }

    /// Whether motion with a held button reaches the program.
    public var reportsDrag: Bool { self == .button || self == .any }

    /// Whether bare motion, with no button, reaches the program.
    public var reportsMotion: Bool { self == .any }
}

/// A cell boundary in the visible viewport. Selection adapters map this to
/// their retained line identity; the mouse layer never guesses at line IDs.
public struct TerminalMouseCell: Equatable, Sendable {
    public var column: Int
    public var row: Int

    public init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }
}

/// One pointer position after converting from a y-up AppKit view to the
/// engine's top-left surface coordinates.
public struct TerminalMouseLocation: Equatable, Sendable {
    public var cell: TerminalMouseCell
    public var x: Float
    public var y: Float

    public init(cell: TerminalMouseCell, x: Float, y: Float) {
        self.cell = cell
        self.x = x
        self.y = y
    }
}

/// Maps points in a y-up AppKit view onto the engine's pixel surface. Row zero
/// is the top row, matching `TerminalMetrics`. Cells are clamped to the grid
/// so a pointer just outside the view still names a sensible cell.
public struct TerminalMouseGeometry: Equatable, Sendable {
    public var bounds: CGRect
    public var columns: Int
    public var rows: Int
    public var cellWidth: CGFloat
    public var cellHeight: CGFloat

    public init(
        bounds: CGRect,
        columns: Int,
        rows: Int,
        cellWidth: CGFloat,
        cellHeight: CGFloat
    ) {
        self.bounds = bounds
        self.columns = max(1, columns)
        self.rows = max(1, rows)
        self.cellWidth = max(1, cellWidth)
        self.cellHeight = max(1, cellHeight)
    }

    public var pixelWidth: CGFloat {
        CGFloat(columns) * cellWidth
    }

    public var pixelHeight: CGFloat {
        CGFloat(rows) * cellHeight
    }

    public func surfacePoint(for point: CGPoint, viewIsFlipped: Bool) -> CGPoint {
        let x = point.x - bounds.minX
        let y = viewIsFlipped ? point.y - bounds.minY : bounds.maxY - point.y
        return CGPoint(
            x: min(max(0, x), max(0, pixelWidth - 1)),
            y: min(max(0, y), max(0, pixelHeight - 1))
        )
    }

    public func location(for point: CGPoint, viewIsFlipped: Bool) -> TerminalMouseLocation {
        let surface = surfacePoint(for: point, viewIsFlipped: viewIsFlipped)
        let column = min(max(Int(floor(surface.x / cellWidth)), 0), columns - 1)
        let row = min(max(Int(floor(surface.y / cellHeight)), 0), rows - 1)
        return TerminalMouseLocation(
            cell: TerminalMouseCell(column: column, row: row),
            x: Float(surface.x),
            y: Float(surface.y)
        )
    }
}

/// Sends raw mouse events to the client, which forwards them to the daemon.
/// The adapter owns sequence numbers and may drop the event when detached.
@MainActor
public protocol TerminalMouseSink: AnyObject {
    func sendMouse(_ event: TerminalMouseEvent)
}

/// Receives a local drag selection. Shift and every mode with reporting off
/// route here instead of to the program.
@MainActor
public protocol TerminalMouseSelectionSink: AnyObject {
    func beginSelection(at cell: TerminalMouseCell, clickCount: Int)
    /// Modifiers are supplied so a Shift-click can extend an existing range
    /// and Option-drag can start a block. The default keeps older sinks simple.
    func beginSelection(
        at cell: TerminalMouseCell,
        clickCount: Int,
        modifiers: TerminalModifiers
    )
    func extendSelection(to cell: TerminalMouseCell)
    func endSelection(at cell: TerminalMouseCell)
}

extension TerminalMouseSelectionSink {
    public func beginSelection(
        at cell: TerminalMouseCell,
        clickCount: Int,
        modifiers: TerminalModifiers
    ) {
        beginSelection(at: cell, clickCount: clickCount)
    }
}

/// Receives local scrollback movement. Momentum deltas arrive as fractional
/// lines so a smooth scroll model can ease them without losing motion.
@MainActor
public protocol TerminalMouseScrollSink: AnyObject {
    func scrollTerminal(byLines lines: Double)
}

/// Receives a middle click the program did not ask for. The host pastes the
/// clipboard through its ordinary paste path, so chunking and bracketed paste
/// stay where Edit > Paste already handles them.
@MainActor
public protocol TerminalMousePasteSink: AnyObject {
    func pasteFromMiddleClick()
}

/// Routes AppKit pointer and wheel events without encoding anything. Program
/// reporting always goes to the daemon as a raw event. Local selection wins
/// when Shift is held or reporting is off, and with reporting off a middle
/// click pastes. Wheel input scrolls scrollback in
/// the primary screen and becomes cursor keys in the alternate screen, where
/// there is no history; momentum events follow the same path.
@MainActor
public final class TerminalMouseController {
    public weak var mouseSink: (any TerminalMouseSink)?
    public weak var keySink: (any TerminalInputSink)?
    public weak var selectionSink: (any TerminalMouseSelectionSink)?
    public weak var scrollSink: (any TerminalMouseScrollSink)?
    public weak var pasteSink: (any TerminalMousePasteSink)?

    /// The mirror's copy of the daemon's authoritative tracking mode.
    public var tracking: TerminalMouseTracking = .none
    /// Whether the attached screen has no scrollback.
    public var alternateScreen = false
    /// Shift is the conventional bypass. Keep it configurable for tests and
    /// for hosts that add their own selection modifier.
    public var shiftBypassesToSelection = true

    private var pressedButton: TerminalMouseButton?
    private var selecting = false
    private var wheelRemainder = 0.0
    private var alternateRemainder = 0.0

    public init() {}

    /// Route one pointer event. Only the parts the current tracking mode
    /// reports reach the program; the daemon still re-reads its authoritative
    /// modes and decides the final escape sequence.
    public func handlePointer(
        action: TerminalMouseAction,
        button: TerminalMouseButton,
        mods: TerminalModifiers = [],
        location: TerminalMouseLocation,
        clickCount: Int = 1
    ) {
        let bypass = shiftBypassesToSelection && mods.contains(.shift)
        let selectionWins = bypass || tracking == .none

        switch action {
        case .press:
            if button == .left, selectionWins {
                pressedButton = nil
                selecting = true
                selectionSink?.beginSelection(
                    at: location.cell,
                    clickCount: max(1, clickCount),
                    modifiers: mods
                )
                return
            }
            // Once the program asks for buttons the middle click is its input,
            // Shift included, so only reporting off turns it into a paste.
            if button == .middle, tracking == .none {
                pasteSink?.pasteFromMiddleClick()
                return
            }
            guard tracking.reportsButtons else { return }
            pressedButton = button
            send(.press, button: button, mods: mods, location: location)

        case .motion:
            if selecting {
                selectionSink?.extendSelection(to: location.cell)
                return
            }
            if let held = pressedButton {
                guard tracking.reportsDrag else { return }
                send(.motion, button: held, mods: mods, location: location)
            } else {
                guard tracking.reportsMotion else { return }
                send(.motion, button: .none, mods: mods, location: location)
            }

        case .release:
            if selecting {
                guard button == .left else { return }
                selecting = false
                selectionSink?.endSelection(at: location.cell)
                return
            }
            if pressedButton == button {
                pressedButton = nil
            }
            guard tracking.reportsRelease else { return }
            send(.release, button: button, mods: mods, location: location)
        }
    }

    /// Route one wheel or momentum step. `deltaLines` is positive when the
    /// content should move down (the user scrolled up). The fractional part of
    /// precise trackpad deltas is retained across calls, so slow momentum does
    /// not stall and opposite directions still cancel.
    public func handleScroll(
        deltaLines: Double,
        location: TerminalMouseLocation,
        mods: TerminalModifiers = []
    ) {
        guard deltaLines.isFinite, deltaLines != 0 else { return }
        let bypass = shiftBypassesToSelection && mods.contains(.shift)

        if tracking.reportsButtons, !bypass {
            wheelRemainder += deltaLines
            let lines = wholeLines(&wheelRemainder)
            guard lines != 0 else { return }
            let button: TerminalMouseButton = lines > 0 ? .four : .five
            for _ in 0..<abs(lines) {
                send(.press, button: button, mods: mods, location: location)
            }
            return
        }

        if alternateScreen {
            alternateRemainder += deltaLines
            let lines = wholeLines(&alternateRemainder)
            guard lines != 0 else { return }
            // The daemon turns these into the correct cursor sequence for the
            // program's current cursor-key mode.
            let key: UInt32 = lines > 0 ? 78 : 75
            for _ in 0..<abs(lines) {
                keySink?.send(.key(TerminalKeyEvent(action: .press, key: key)))
            }
            return
        }

        scrollSink?.scrollTerminal(byLines: deltaLines)
    }

    private func send(
        _ action: TerminalMouseAction,
        button: TerminalMouseButton,
        mods: TerminalModifiers,
        location: TerminalMouseLocation
    ) {
        mouseSink?.sendMouse(
            TerminalMouseEvent(
                action: action,
                button: button,
                mods: mods,
                x: location.x,
                y: location.y
            )
        )
    }

    /// Returns whole lines and leaves the fraction in `remainder`. Using the
    /// sign of the accumulated value keeps sub-line momentum events honest.
    private func wholeLines(_ remainder: inout Double) -> Int {
        let lines = Int(remainder)
        remainder -= Double(lines)
        return lines
    }
}
