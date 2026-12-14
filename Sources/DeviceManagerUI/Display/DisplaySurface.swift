import AppKit
import DeviceManagerCore
import SwiftUI

/// The live screen: a layer showing frames, translating mouse, trackpad and keyboard input into device input.
struct DisplaySurface: NSViewRepresentable {
    let controller: DisplayController
    let model: HubModel
    /// Corner radius as a fraction of the screen's shorter side, so it tracks the size during zoom animations.
    var cornerFraction: CGFloat

    func makeNSView(context: Context) -> DisplayNSView {
        let view = DisplayNSView()
        view.controller = controller
        view.model = model
        controller.layer = view.layer
        if let image = controller.latestFrame?.makeCGImage() { view.layer?.contents = image }
        return view
    }

    func updateNSView(_ view: DisplayNSView, context: Context) {
        view.controller = controller
        view.model = model
        view.cornerFraction = cornerFraction
        controller.layer = view.layer
    }
}

final class DisplayNSView: NSView {
    weak var controller: DisplayController?
    weak var model: HubModel?

    var cornerFraction: CGFloat = 0 {
        didSet { if cornerFraction != oldValue { needsLayout = true } }
    }
    private var activeTouch = false
    private var escapeDownAt: Date?
    private var keyMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        // The view keeps the frame's aspect ratio, so at rest this is the same as stretching; while a foldable's
        // frame changes shape it fills the frame without distorting the picture.
        layer?.contentsGravity = .resizeAspectFill
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .trilinear
    }

    override func layout() {
        super.layout()
        // Runs on every frame of an animated resize; set without an implicit Core Animation transition.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = min(bounds.width, bounds.height) * cornerFraction
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard window != nil else { return }
        // Keyboard capture: send ⌘-shortcuts to the device instead of the app's menus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, let model, model.keyboardCapture, event.window === self.window,
                  self.window?.firstResponder === self else { return event }
            if event.modifierFlags.contains(.command) {
                self.forwardKey(event, isDown: event.type == .keyDown)
                return nil
            }
            return event
        }
    }

    override func removeFromSuperview() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        super.removeFromSuperview()
    }

    // MARK: Touch

    private func normalized(_ event: NSEvent) -> (Double, Double) {
        let point = convert(event.locationInWindow, from: nil)
        let x = min(max(point.x / max(bounds.width, 1), 0), 1)
        let y = min(max(point.y / max(bounds.height, 1), 0), 1)
        return (x, y)
    }

    private func contacts(for event: NSEvent) -> [TouchContact] {
        let (x, y) = normalized(event)
        var contacts = [TouchContact(id: 0, x: x, y: y)]
        let flags = event.modifierFlags
        if flags.contains(.option) && flags.contains(.shift) {
            // Two-finger pan: a second finger at a fixed offset.
            contacts.append(TouchContact(id: 1, x: min(x + 0.1, 1), y: y))
        } else if flags.contains(.option) {
            // Pinch: a second finger mirrored around the center.
            contacts.append(TouchContact(id: 1, x: 1 - x, y: 1 - y))
        }
        return contacts
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        activeTouch = true
        controller?.send(.touches(contacts(for: event), .began))
    }

    override func mouseDragged(with event: NSEvent) {
        guard activeTouch else { return }
        controller?.send(.touches(contacts(for: event), .moved))
    }

    override func mouseUp(with event: NSEvent) {
        guard activeTouch else { return }
        activeTouch = false
        controller?.send(.touches(contacts(for: event), .ended))
    }

    override func scrollWheel(with event: NSEvent) {
        let (x, y) = normalized(event)
        let scale: Double = event.hasPreciseScrollingDeltas ? 1 : 10
        controller?.send(.scroll(dx: event.scrollingDeltaX * scale, dy: event.scrollingDeltaY * scale, x: x, y: y))
    }

    // MARK: Keys

    private func forwardKey(_ event: NSEvent, isDown: Bool) {
        var modifiers: KeyModifiers = []
        let flags = event.modifierFlags
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.capsLock) { modifiers.insert(.capsLock) }
        let characters = event.type == .flagsChanged ? "" : (event.charactersIgnoringModifiers ?? "")
        controller?.send(.key(KeyPress(macKeyCode: event.keyCode, characters: characters,
                                       modifiers: modifiers, isDown: isDown)))
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, model?.keyboardCapture == true, !event.isARepeat { escapeDownAt = .now }
        forwardKey(event, isDown: true)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 53, let started = escapeDownAt {
            escapeDownAt = nil
            // Hold Escape to leave keyboard capture.
            if Date.now.timeIntervalSince(started) > 0.8 { model?.keyboardCapture = false }
        }
        forwardKey(event, isDown: false)
    }

    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags? = switch event.keyCode {
        case 56, 60: .shift
        case 59, 62: .control
        case 58, 61: .option
        case 55, 54: .command
        default: nil
        }
        guard let flag else { return }
        forwardKey(event, isDown: event.modifierFlags.contains(flag))
    }
}
