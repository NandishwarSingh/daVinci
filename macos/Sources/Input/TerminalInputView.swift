import AppKit

/// Reference NSView that forwards key and pointer events to the input and
/// mouse controllers. It can host a drawing view, such as P7.1's
/// `TerminalView`, or a view that already draws can embed the controllers
/// instead.
open class TerminalInputView: NSView, TerminalMousePasteSink {
    public let input: TerminalInputController
    public let mouse = TerminalMouseController()

    /// Returns the current cell grid and pixel surface for pointer conversion.
    /// The drawing view supplies it from its measured metrics; the host uses
    /// its own bounds when reporting the y-up point.
    public var mouseGeometryProvider: (() -> TerminalMouseGeometry?)?

    /// Fills the host and draws beneath the input handling. The host stays
    /// first responder so preedit, key and pointer events arrive even though
    /// the drawing view is a subview.
    public var contentView: NSView? {
        didSet {
            guard oldValue !== contentView else { return }
            oldValue?.removeFromSuperview()
            installContentView()
        }
    }

    private var mouseTrackingArea: NSTrackingArea?

    public init(
        frame: NSRect = .zero,
        sink: (any TerminalInputSink)? = nil,
        optionAsAlt: OptionAsAlt = .none,
        contentView: NSView? = nil
    ) {
        input = TerminalInputController(sink: sink, optionAsAlt: optionAsAlt)
        super.init(frame: frame)
        input.attach(to: self)
        mouse.keySink = input
        mouse.pasteSink = self
        // Swift does not fire a property observer for an assignment inside the
        // declaring initializer, so install the content view explicitly.
        self.contentView = contentView
        installContentView()
    }

    private func installContentView() {
        guard let contentView else { return }
        contentView.frame = bounds
        contentView.autoresizingMask = [.width, .height]
        addSubview(contentView)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        nil
    }

    public override var acceptsFirstResponder: Bool { true }

    open override func becomeFirstResponder() -> Bool {
        input.activateInputContext()
        return true
    }

    open override func resignFirstResponder() -> Bool {
        input.deactivateInputContext()
        return true
    }

    open override func layout() {
        super.layout()
        contentView?.frame = bounds
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let mouseTrackingArea {
            removeTrackingArea(mouseTrackingArea)
        }
        // Bare motion reaches the controller only in any-event mode, but the
        // tracking area must be present before the mode can change.
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        mouseTrackingArea = area
    }

    public override func keyDown(with event: NSEvent) {
        // A key that produces input also hides the pointer until the mouse
        // moves, so it does not sit over the text while the user types. Bare
        // modifier presses arrive in `flagsChanged` and leave it alone.
        if hidesPointerWhileTyping,
           !TerminalPhysicalKeyMap.isModifierVirtualKey(event.keyCode) {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        input.handleKeyDown(event)
    }

    /// The menu bar owns command chords. Decline an event that matches a menu
    /// item so AppKit performs that item instead of sending the key to the
    /// program.
    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.menuHasKeyEquivalent(for: event, in: NSApp.mainMenu) {
            return false
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Matches the way AppKit selects a key equivalent: the four modifiers
    /// must agree and the character compares case-insensitively, because the
    /// Shift key is carried by the modifier mask.
    private static func menuHasKeyEquivalent(for event: NSEvent, in menu: NSMenu?) -> Bool {
        guard event.type == .keyDown, let menu else { return false }
        return menu.items.contains { item in
            if let submenu = item.submenu,
               menuHasKeyEquivalent(for: event, in: submenu) {
                return true
            }
            guard !item.keyEquivalent.isEmpty else { return false }
            let modifiers = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .intersection([.command, .control, .option, .shift])
            let expected = item.keyEquivalentModifierMask
                .intersection([.command, .control, .option, .shift])
            guard modifiers == expected else { return false }
            let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""
            return item.keyEquivalent.lowercased() == characters
        }
    }

    public override func keyUp(with event: NSEvent) {
        input.handleKeyUp(event)
    }

    public override func flagsChanged(with event: NSEvent) {
        input.handleFlagsChanged(event)
    }

    // MARK: - Pointer events

    open override func mouseDown(with event: NSEvent) {
        // A click belongs to the terminal even when the host forgot to take
        // focus on show, so the next keystroke reaches this view.
        window?.makeFirstResponder(self)
        handle(.press, button: .left, event: event)
    }

    public override func mouseUp(with event: NSEvent) {
        handle(.release, button: .left, event: event)
    }

    public override func mouseDragged(with event: NSEvent) {
        handle(.motion, button: .left, event: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        handle(.press, button: .right, event: event)
    }

    public override func rightMouseUp(with event: NSEvent) {
        handle(.release, button: .right, event: event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        handle(.motion, button: .right, event: event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        guard let button = Self.button(for: event) else { return }
        handle(.press, button: button, event: event)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard let button = Self.button(for: event) else { return }
        handle(.release, button: button, event: event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard let button = Self.button(for: event) else { return }
        handle(.motion, button: button, event: event)
    }

    public override func mouseMoved(with event: NSEvent) {
        guard let location = mouseLocation(for: event) else { return }
        mouse.handlePointer(
            action: .motion,
            button: .none,
            mods: Self.modifiers(for: event),
            location: location
        )
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let geometry = mouseGeometryProvider?(),
              let location = mouseLocation(for: event)
        else {
            super.scrollWheel(with: event)
            return
        }
        // Trackpad deltas are points; a wheel notch is already in lines. The
        // controller keeps the fraction so momentum never loses motion.
        let deltaLines = event.hasPreciseScrollingDeltas
            ? Double(event.scrollingDeltaY) / Double(geometry.cellHeight)
            : Double(event.scrollingDeltaY)
        mouse.handleScroll(
            deltaLines: deltaLines,
            location: location,
            mods: Self.modifiers(for: event)
        )
    }

    // MARK: - Shorthand

    public var sink: (any TerminalInputSink)? {
        get { input.sink }
        set { input.sink = newValue }
    }

    public var optionAsAlt: OptionAsAlt {
        get { input.optionAsAlt }
        set { input.optionAsAlt = newValue }
    }

    public var caretRectProvider: (() -> NSRect)? {
        get { input.caretRectProvider }
        set { input.caretRectProvider = newValue }
    }

    public var mouseSink: (any TerminalMouseSink)? {
        get { mouse.mouseSink }
        set { mouse.mouseSink = newValue }
    }

    public var selectionSink: (any TerminalMouseSelectionSink)? {
        get { mouse.selectionSink }
        set { mouse.selectionSink = newValue }
    }

    public var scrollSink: (any TerminalMouseScrollSink)? {
        get { mouse.scrollSink }
        set { mouse.scrollSink = newValue }
    }

    public var pasteSink: (any TerminalMousePasteSink)? {
        get { mouse.pasteSink }
        set { mouse.pasteSink = newValue }
    }

    public var mouseTracking: TerminalMouseTracking {
        get { mouse.tracking }
        set { mouse.tracking = newValue }
    }

    /// `terminal.mouse.hideWhileTyping`: hide the pointer until the mouse moves.
    public var hidesPointerWhileTyping = true

    public var alternateScreen: Bool {
        get { mouse.alternateScreen }
        set { mouse.alternateScreen = newValue }
    }

    // MARK: - Helpers

    private func handle(
        _ action: TerminalMouseAction,
        button: TerminalMouseButton,
        event: NSEvent
    ) {
        guard let location = mouseLocation(for: event) else { return }
        mouse.handlePointer(
            action: action,
            button: button,
            mods: Self.modifiers(for: event),
            location: location,
            clickCount: event.clickCount
        )
    }

    private func mouseLocation(for event: NSEvent) -> TerminalMouseLocation? {
        guard let geometry = mouseGeometryProvider?() else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        return geometry.location(for: point, viewIsFlipped: isFlipped)
    }

    /// AppKit button 0 is left, 1 right and 2 middle. The wire values start at
    /// left = 1, so every macOS button adds one.
    private static func button(for event: NSEvent) -> TerminalMouseButton? {
        let number = event.buttonNumber
        guard number >= 0, number < Int(TerminalMouseButton.eleven.rawValue) else { return nil }
        return TerminalMouseButton(rawValue: UInt8(number + 1))
    }

    /// Sends Edit > Paste up the responder chain from this view, so a pane
    /// pastes through the same chunked path as the menu item.
    public func pasteFromMiddleClick() {
        _ = tryToPerform(#selector(NSText.paste(_:)), with: self)
    }

    private static func modifiers(for event: NSEvent) -> TerminalModifiers {
        let flags = event.modifierFlags
        var mods: TerminalModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.capsLock) { mods.insert(.capsLock) }
        return mods
    }
}
