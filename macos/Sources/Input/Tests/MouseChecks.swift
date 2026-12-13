import AppKit

@MainActor
enum MouseChecks {
    private static let bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
    private static let geometry = TerminalMouseGeometry(
        bounds: bounds,
        columns: 80,
        rows: 24,
        cellWidth: 1,
        cellHeight: 2
    )

    static func run(_ check: (String, Bool) -> Void) {
        geometryChecks(check)
        trackingChecks(check)
        shiftChecks(check)
        wheelChecks(check)
        alternateScreenChecks(check)
        momentumChecks(check)
        pasteChecks(check)
        hostChecks(check)
    }

    private static func location(_ column: Int, _ row: Int) -> TerminalMouseLocation {
        let surfaceX = CGFloat(column) + 0.5
        let surfaceY = (CGFloat(row) + 0.5) * 2
        return geometry.location(
            for: CGPoint(x: surfaceX, y: bounds.maxY - surfaceY),
            viewIsFlipped: false
        )
    }

    private static func cell(_ column: Int, _ row: Int) -> TerminalMouseCell {
        TerminalMouseCell(column: column, row: row)
    }

    private static func geometryChecks(_ check: (String, Bool) -> Void) {
        let topLeft = location(0, 0)
        check(
            "mouse geometry: top-left pixel and cell",
            topLeft.cell == cell(0, 0) && topLeft.x == 0.5 && topLeft.y == 1
        )
        let bottomRight = location(79, 23)
        check(
            "mouse geometry: bottom-right pixel and cell",
            bottomRight.cell == cell(79, 23)
                && bottomRight.x == 79
                && bottomRight.y == 47
        )

        let clampedNegative = geometry.location(
            for: CGPoint(x: -10, y: bounds.maxY + 10),
            viewIsFlipped: false
        )
        check(
            "mouse geometry: above-left clamps to the first cell",
            clampedNegative.cell == cell(0, 0)
                && clampedNegative.x == 0
                && clampedNegative.y == 0
        )
        let clampedPositive = geometry.location(
            for: CGPoint(x: 500, y: -500),
            viewIsFlipped: false
        )
        check(
            "mouse geometry: below-right clamps to the last cell",
            clampedPositive.cell == cell(79, 23)
        )

        let flipped = geometry.location(
            for: CGPoint(x: 3.5, y: 5),
            viewIsFlipped: true
        )
        check(
            "mouse geometry: flipped views measure rows from the top",
            flipped.cell == cell(3, 2) && flipped.y == 5
        )
    }

    private static func trackingChecks(_ check: (String, Bool) -> Void) {
        // Reporting off: every pointer gesture stays local.
        let none = Fixture(.none)
        none.controller.handlePointer(action: .press, button: .left, mods: [], location: location(2, 3), clickCount: 2)
        none.controller.handlePointer(action: .motion, button: .left, mods: [], location: location(4, 5))
        none.controller.handlePointer(action: .release, button: .left, mods: [], location: location(4, 5))
        none.controller.handlePointer(action: .press, button: .right, mods: [], location: location(1, 1))
        check(
            "mouse none: left drag is a selection",
            none.selection.began == [SelectionStart(cell: cell(2, 3), clickCount: 2)]
                && none.selection.extended == [cell(4, 5)]
                && none.selection.ended == [cell(4, 5)]
        )
        check("mouse none: nothing reaches the program", none.mouse.events.isEmpty)

        // X10 reports button presses only.
        let x10 = Fixture(.x10)
        x10.controller.handlePointer(action: .press, button: .left, mods: [], location: location(1, 1))
        x10.controller.handlePointer(action: .motion, button: .left, mods: [], location: location(2, 2))
        x10.controller.handlePointer(action: .release, button: .left, mods: [], location: location(2, 2))
        check(
            "mouse x10: only a press reaches the program",
            x10.mouse.events == [
                TerminalMouseEvent(action: .press, button: .left, x: 1.5, y: 3)
            ]
        )
        check("mouse x10: no local selection", x10.selection.began.isEmpty)

        // Normal mode adds releases.
        let normal = Fixture(.normal)
        normal.controller.handlePointer(action: .press, button: .left, mods: [], location: location(1, 1))
        normal.controller.handlePointer(action: .motion, button: .left, mods: [], location: location(2, 2))
        normal.controller.handlePointer(action: .release, button: .left, mods: [], location: location(1, 1))
        check(
            "mouse normal: press and release reach the program",
            normal.mouse.events.map(\.action) == [.press, .release]
        )

        // Button-event mode adds drags.
        let button = Fixture(.button)
        button.controller.handlePointer(action: .press, button: .left, mods: [], location: location(1, 1))
        button.controller.handlePointer(action: .motion, button: .right, mods: [], location: location(3, 2))
        button.controller.handlePointer(action: .release, button: .left, mods: [], location: location(3, 2))
        button.controller.handlePointer(action: .motion, button: .left, mods: [], location: location(4, 4))
        check(
            "mouse button: drag follows the held button and bare motion stays local",
            button.mouse.events.map(\.action) == [.press, .motion, .release]
                && button.mouse.events[1].button == .left
                && button.mouse.events[1].x == 3.5
        )

        // Any-event mode adds bare motion.
        let any = Fixture(.any)
        any.controller.handlePointer(action: .motion, button: .none, mods: [], location: location(2, 2))
        any.controller.handlePointer(action: .press, button: .right, mods: [], location: location(2, 2))
        any.controller.handlePointer(action: .motion, button: .none, mods: [], location: location(5, 6))
        any.controller.handlePointer(action: .release, button: .right, mods: [], location: location(5, 6))
        check(
            "mouse any: bare motion and held-button motion reach the program",
            any.mouse.events.map(\.action) == [.motion, .press, .motion, .release]
                && any.mouse.events[0].button == .none
                && any.mouse.events[2].button == .right
        )
    }

    private static func shiftChecks(_ check: (String, Bool) -> Void) {
        for tracking in [TerminalMouseTracking.x10, .normal, .button, .any] {
            let shifted = Fixture(tracking)
            shifted.controller.handlePointer(
                action: .press,
                button: .left,
                mods: [.shift],
                location: location(0, 0),
                clickCount: 1
            )
            shifted.controller.handlePointer(
                action: .motion,
                button: .left,
                mods: [.shift],
                location: location(6, 7)
            )
            shifted.controller.handlePointer(
                action: .release,
                button: .left,
                mods: [.shift],
                location: location(6, 7)
            )
            check(
                "mouse shift: bypasses \(tracking.rawValue) reporting",
                shifted.mouse.events.isEmpty
                    && shifted.selection.began == [SelectionStart(cell: cell(0, 0), clickCount: 1)]
                    && shifted.selection.extended == [cell(6, 7)]
                    && shifted.selection.ended == [cell(6, 7)]
            )
        }

        let disabled = Fixture(.normal)
        disabled.controller.shiftBypassesToSelection = false
        disabled.controller.handlePointer(
            action: .press,
            button: .left,
            mods: [.shift],
            location: location(1, 1)
        )
        check(
            "mouse shift: bypass can be disabled",
            disabled.mouse.events.count == 1 && disabled.selection.began.isEmpty
        )
    }

    private static func wheelChecks(_ check: (String, Bool) -> Void) {
        let local = Fixture(.none)
        local.controller.handleScroll(deltaLines: 3.5, location: location(0, 0))
        local.controller.handleScroll(deltaLines: -1.25, location: location(0, 0))
        check(
            "mouse wheel: scrollback keeps exact fractional deltas",
            local.scroll.deltas == [3.5, -1.25]
        )

        let program = Fixture(.normal)
        program.controller.handleScroll(deltaLines: 2.2, location: location(4, 4))
        check(
            "mouse wheel: whole lines become wheel presses",
            program.mouse.events.count == 2
                && program.mouse.events.allSatisfy { $0.action == .press && $0.button == .four }
        )
        program.controller.handleScroll(deltaLines: -2.5, location: location(4, 4))
        let downs = program.mouse.events.filter { $0.button == .five }
        check(
            "mouse wheel: the fractional remainder carries into the next direction",
            downs.count == 2
                && program.scroll.deltas.isEmpty
        )

        let cancelled = Fixture(.normal)
        cancelled.controller.handleScroll(deltaLines: 0.5, location: location(0, 0))
        cancelled.controller.handleScroll(deltaLines: -0.25, location: location(0, 0))
        cancelled.controller.handleScroll(deltaLines: -0.25, location: location(0, 0))
        check(
            "mouse wheel: opposite fractional deltas cancel",
            cancelled.mouse.events.isEmpty
        )

        let shift = Fixture(.normal)
        shift.controller.handleScroll(
            deltaLines: 1.5,
            location: location(0, 0),
            mods: [.shift]
        )
        check(
            "mouse wheel: shift bypasses program reporting",
            shift.mouse.events.isEmpty && shift.scroll.deltas == [1.5]
        )
    }

    private static func alternateScreenChecks(_ check: (String, Bool) -> Void) {
        let alt = Fixture(.none)
        alt.controller.alternateScreen = true
        alt.controller.handleScroll(deltaLines: 2.4, location: location(0, 0))
        alt.controller.handleScroll(deltaLines: -1.4, location: location(0, 0))
        check(
            "mouse alternate: wheel becomes cursor keys, not scrollback",
            alt.keys.events == [
                TerminalInputEvent.key(TerminalKeyEvent(action: .press, key: 78)),
                TerminalInputEvent.key(TerminalKeyEvent(action: .press, key: 78)),
                TerminalInputEvent.key(TerminalKeyEvent(action: .press, key: 75)),
            ]
                && alt.scroll.deltas.isEmpty
        )

        let reported = Fixture(.normal)
        reported.controller.alternateScreen = true
        reported.controller.handleScroll(deltaLines: 1, location: location(0, 0))
        check(
            "mouse alternate: program reporting wins over cursor keys",
            reported.keys.events.isEmpty
                && reported.mouse.events.map(\.button) == [.four]
        )

        let shifted = Fixture(.normal)
        shifted.controller.alternateScreen = true
        shifted.controller.handleScroll(
            deltaLines: 1,
            location: location(0, 0),
            mods: [.shift]
        )
        check(
            "mouse alternate: shift bypasses to cursor keys",
            shifted.mouse.events.isEmpty
                && shifted.keys.events == [
                    TerminalInputEvent.key(TerminalKeyEvent(action: .press, key: 78))
                ]
        )
    }

    private static func momentumChecks(_ check: (String, Bool) -> Void) {
        let quarter = Fixture(.normal)
        for _ in 0..<4 {
            quarter.controller.handleScroll(deltaLines: 0.25, location: location(0, 0))
        }
        check(
            "mouse momentum: fractional deltas accumulate without loss",
            quarter.mouse.events.count == 1
                && quarter.mouse.events[0].button == .four
        )
        quarter.controller.handleScroll(deltaLines: 0.75, location: location(0, 0))
        check(
            "mouse momentum: a sub-line step waits for the next one",
            quarter.mouse.events.count == 1
        )
        quarter.controller.handleScroll(deltaLines: 0.25, location: location(0, 0))
        check(
            "mouse momentum: the stored remainder still moves",
            quarter.mouse.events.count == 2
        )

        let local = Fixture(.none)
        var total = 0.0
        for _ in 0..<30 {
            let delta = 0.1
            total += delta
            local.controller.handleScroll(deltaLines: delta, location: location(0, 0))
        }
        let sent = local.scroll.deltas.reduce(0, +)
        check(
            "mouse momentum: scrollback receives every fractional step",
            abs(sent - total) < 1e-12 && local.scroll.deltas.count == 30
        )
    }

    private static func pasteChecks(_ check: (String, Bool) -> Void) {
        let local = Fixture(.none)
        local.controller.handlePointer(action: .press, button: .middle, mods: [], location: location(3, 3))
        local.controller.handlePointer(action: .motion, button: .middle, mods: [], location: location(4, 4))
        local.controller.handlePointer(action: .release, button: .middle, mods: [], location: location(4, 4))
        check(
            "mouse paste: reporting off pastes once per middle click",
            local.paste.count == 1
                && local.mouse.events.isEmpty
                && local.selection.began.isEmpty
        )
        local.controller.handlePointer(action: .press, button: .right, mods: [], location: location(3, 3))
        local.controller.handlePointer(action: .press, button: .left, mods: [], location: location(3, 3))
        local.controller.handlePointer(action: .release, button: .left, mods: [], location: location(3, 3))
        check(
            "mouse paste: only the middle button pastes",
            local.paste.count == 1 && local.selection.began.count == 1
        )

        for tracking in [TerminalMouseTracking.x10, .normal, .button, .any] {
            let reported = Fixture(tracking)
            reported.controller.handlePointer(action: .press, button: .middle, mods: [], location: location(1, 1))
            reported.controller.handlePointer(action: .release, button: .middle, mods: [], location: location(1, 1))
            reported.controller.handlePointer(action: .press, button: .middle, mods: [.shift], location: location(1, 1))
            check(
                "mouse paste: \(tracking.rawValue) reporting sends the middle button to the program",
                reported.paste.count == 0
                    && reported.mouse.events.first == TerminalMouseEvent(action: .press, button: .middle, x: 1.5, y: 3)
                    && reported.mouse.events.filter { $0.action == .press }.count == 2
            )
        }
    }

    private static func hostChecks(_ check: (String, Bool) -> Void) {
        let fixture = Fixture(.none)
        let view = TerminalInputView(frame: bounds)
        view.mouseGeometryProvider = { geometry }
        view.selectionSink = fixture.selection
        view.mouseSink = fixture.mouse
        view.scrollSink = fixture.scroll
        view.mouseTracking = .none

        let down = mouseEvent(.leftMouseDown, at: CGPoint(x: 2.5, y: 43), clickCount: 2)
        view.mouseDown(with: down)
        let up = mouseEvent(.leftMouseUp, at: CGPoint(x: 4.5, y: 39), clickCount: 2)
        view.mouseUp(with: up)
        check(
            "mouse host: pointer events reach the controllers",
            fixture.selection.began == [SelectionStart(cell: cell(2, 2), clickCount: 2)]
                && fixture.selection.ended == [cell(4, 4)]
        )

        let reporting = Fixture(.normal)
        let reportingView = TerminalInputView(frame: bounds)
        reportingView.mouseGeometryProvider = { geometry }
        reportingView.mouseSink = reporting.mouse
        reportingView.mouseTracking = .normal
        reportingView.mouseDown(with: mouseEvent(.leftMouseDown, at: CGPoint(x: 1.5, y: 45)))
        reportingView.mouseUp(with: mouseEvent(.leftMouseUp, at: CGPoint(x: 1.5, y: 45)))
        check(
            "mouse host: reporting forwards press and release",
            reporting.mouse.events.map(\.action) == [.press, .release]
        )

        let any = Fixture(.any)
        let anyView = TerminalInputView(frame: bounds)
        anyView.mouseGeometryProvider = { geometry }
        anyView.mouseSink = any.mouse
        anyView.mouseTracking = .any
        anyView.mouseMoved(with: mouseEvent(.mouseMoved, at: CGPoint(x: 5.5, y: 41)))
        check(
            "mouse host: any-event mode forwards bare motion",
            any.mouse.events == [
                TerminalMouseEvent(action: .motion, button: .none, x: 5.5, y: 7)
            ]
        )

        let pasting = PasteRecordingView(frame: bounds)
        pasting.mouseGeometryProvider = { geometry }
        pasting.mouseTracking = .none
        pasting.otherMouseDown(with: middleEvent(.otherMouseDown))
        pasting.otherMouseUp(with: middleEvent(.otherMouseUp))
        check(
            "mouse host: a middle click sends Edit > Paste up the responder chain",
            pasting.pastes == 1
        )

        let program = Fixture(.normal)
        let programView = PasteRecordingView(frame: bounds)
        programView.mouseGeometryProvider = { geometry }
        programView.mouseSink = program.mouse
        programView.mouseTracking = .normal
        programView.otherMouseDown(with: middleEvent(.otherMouseDown))
        programView.otherMouseUp(with: middleEvent(.otherMouseUp))
        check(
            "mouse host: with reporting on the middle click reaches only the program",
            programView.pastes == 0
                && program.mouse.events.map(\.action) == [.press, .release]
                && program.mouse.events.allSatisfy { $0.button == .middle }
        )
    }

    /// AppKit's mouse-event factory cannot set a button number, so build the
    /// middle button through Core Graphics, as real hardware reports it.
    private static func middleEvent(_ type: CGEventType) -> NSEvent {
        guard let source = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: .zero,
            mouseButton: .center
        ), let event = NSEvent(cgEvent: source) else {
            fatalError("could not build a synthetic middle-button event")
        }
        return event
    }

    private static func mouseEvent(
        _ type: NSEvent.EventType,
        at point: CGPoint,
        clickCount: Int = 1
    ) -> NSEvent {
        guard let event = NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        ) else {
            fatalError("could not build a synthetic mouse event")
        }
        return event
    }
}

private struct SelectionStart: Equatable {
    var cell: TerminalMouseCell
    var clickCount: Int
}

@MainActor
private final class RecordingMouseSink: TerminalMouseSink {
    var events: [TerminalMouseEvent] = []

    func sendMouse(_ event: TerminalMouseEvent) {
        events.append(event)
    }
}

@MainActor
private final class RecordingSelectionSink: TerminalMouseSelectionSink {
    var began: [SelectionStart] = []
    var extended: [TerminalMouseCell] = []
    var ended: [TerminalMouseCell] = []

    func beginSelection(at cell: TerminalMouseCell, clickCount: Int) {
        began.append(SelectionStart(cell: cell, clickCount: clickCount))
    }

    func extendSelection(to cell: TerminalMouseCell) {
        extended.append(cell)
    }

    func endSelection(at cell: TerminalMouseCell) {
        ended.append(cell)
    }
}

@MainActor
private final class RecordingScrollSink: TerminalMouseScrollSink {
    var deltas: [Double] = []

    func scrollTerminal(byLines lines: Double) {
        deltas.append(lines)
    }
}

@MainActor
private final class RecordingKeySink: TerminalInputSink {
    var events: [TerminalInputEvent] = []

    func send(_ event: TerminalInputEvent) {
        events.append(event)
    }
}

@MainActor
private final class RecordingPasteSink: TerminalMousePasteSink {
    var count = 0

    func pasteFromMiddleClick() {
        count += 1
    }
}

/// Stands in for the app's pane, which handles Edit > Paste itself.
@MainActor
private final class PasteRecordingView: TerminalInputView {
    var pastes = 0

    @objc func paste(_ sender: Any?) {
        pastes += 1
    }
}

@MainActor
private struct Fixture {
    let controller = TerminalMouseController()
    let mouse = RecordingMouseSink()
    let selection = RecordingSelectionSink()
    let scroll = RecordingScrollSink()
    let keys = RecordingKeySink()
    let paste = RecordingPasteSink()

    init(_ tracking: TerminalMouseTracking) {
        controller.tracking = tracking
        controller.mouseSink = mouse
        controller.selectionSink = selection
        controller.scrollSink = scroll
        controller.keySink = keys
        controller.pasteSink = paste
    }
}
