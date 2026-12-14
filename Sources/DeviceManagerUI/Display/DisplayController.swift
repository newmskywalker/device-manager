import AppKit
import CoreVideo
import DeviceManagerCore
import Observation
import QuartzCore
import SwiftUI

enum InputEvent: Sendable {
    case touches([TouchContact], TouchPhase)
    case scroll(dx: Double, dy: Double, x: Double, y: Double)
    case key(DeviceManagerCore.KeyPress)
}

/// Streams one device's screen into a layer and forwards input to it in order.
@Observable
final class DisplayController {
    enum Status: Equatable {
        case idle
        case connecting
        case streaming
        case failed(String)
    }

    let deviceID: DeviceID
    private let store: DeviceStore
    private(set) var frameSize: CGSize = .zero
    /// The latest frame's rotation (see `DisplayFrame.quarterTurns`).
    private(set) var quarterTurns: Int?
    /// The shown screen's outline, when the platform reports one (see `DisplayFrame.shape`).
    private(set) var shape: ScreenShape?
    private(set) var status: Status = .idle

    @ObservationIgnored private(set) var latestFrame: DisplayFrame?
    @ObservationIgnored weak var layer: CALayer?
    @ObservationIgnored var recorder: ScreenRecorder?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var inputTask: Task<Void, Never>?
    @ObservationIgnored private var inputContinuation: AsyncStream<InputEvent>.Continuation?

    init(deviceID: DeviceID, store: DeviceStore) {
        self.deviceID = deviceID
        self.store = store
    }

    var isActive: Bool { streamTask != nil }

    func start() {
        guard streamTask == nil else { return }
        status = .connecting
        streamTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let session = try await store.session(for: deviceID)
                    guard let display = session.capability((any DisplayStreaming).self) else {
                        status = .failed("This device can't show its screen.")
                        return
                    }
                    for try await frame in display.displayFrames() {
                        attempt = 0
                        apply(frame)
                    }
                    if Task.isCancelled { return }
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                    attempt += 1
                    if attempt >= 3 { status = .failed(error.localizedDescription) }
                }
                try? await Task.sleep(for: .seconds(min(Double(attempt), 3) + 0.5))
            }
        }
        startInput()
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
        inputContinuation?.finish()
        inputContinuation = nil
        inputTask?.cancel()
        inputTask = nil
        status = .idle
    }

    func retry() {
        stop()
        start()
    }

    private func apply(_ frame: DisplayFrame) {
        latestFrame = frame
        let size = frame.size
        // A different screen of the same device (a foldable opening or closing): grow the frame into its new shape
        // rather than jumping. Turns have their own animation.
        if frameSize != .zero, size != frameSize, frame.quarterTurns == quarterTurns, frame.shape != shape {
            withAnimation(HubAnimation.fold) {
                frameSize = size
                shape = frame.shape
            }
        } else {
            if size != frameSize { frameSize = size }
            if frame.shape != shape { shape = frame.shape }
        }
        if frame.quarterTurns != quarterTurns { quarterTurns = frame.quarterTurns }
        if status != .streaming { status = .streaming }
        if let layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            switch frame.content {
            case .image(let image): layer.contents = image
            case .pixelBuffer(let buffer):
                let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
                // Some platforms (iOS simulators) redraw the same surface in place: tell the layer it changed.
                let changed = NSSelectorFromString("setContentsChanged")
                if let surface, let current = layer.contents as AnyObject?, current === surface,
                   layer.responds(to: changed) {
                    layer.perform(changed)
                } else {
                    layer.contents = surface
                }
            }
            CATransaction.commit()
        }
        recorder?.append(frame)
    }

    // MARK: Input

    func send(_ event: InputEvent) { inputContinuation?.yield(event) }

    private func startInput() {
        let (stream, continuation) = AsyncStream<InputEvent>.makeStream()
        inputContinuation = continuation
        let store = store
        let deviceID = deviceID
        inputTask = Task.detached {
            guard let session = try? await store.session(for: deviceID) else { return }
            let touch = session.capability((any TouchInput).self)
            let scroll = session.capability((any ScrollInput).self)
            let keys = session.capability((any KeyInput).self)
            for await event in stream {
                do {
                    switch event {
                    case .touches(let contacts, let phase): try await touch?.sendTouches(contacts, phase: phase)
                    case .scroll(let dx, let dy, let x, let y): try await scroll?.sendScroll(dx: dx, dy: dy, x: x, y: y)
                    case .key(let key): try await keys?.sendKey(key)
                    }
                } catch {
                    // Input errors are transient (device rotating, rebooting); drop the event.
                }
            }
        }
    }
}
